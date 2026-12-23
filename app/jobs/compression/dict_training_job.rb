require "fileutils"
require "open3"
require "tmpdir"

module Compression
  # Trains a candidate zstd dictionary for one segment and promotes it if it
  # beats the current active dict by more than GAIN_THRESHOLD.
  #
  # A segment's first component names the compressed table; the qualifier picks
  # the specialisation:
  #   "events"                    → events                (table-wide)
  #   "events:platform:python"    → events WHERE platform=python
  #   "events:project:42"         → events WHERE project_id=42
  #   "logs:platform:sentry"      → logs   WHERE source=sentry
  #   "transactions"              → transactions' measurements_blob
  #   "span_trees"                → span_trees' payload_blob
  # REGISTRY maps the table to the DB it lives on plus the dict model scoped to
  # that DB — dict bytes and dict_id stay in the same file as the data. Logs
  # are the exception since ADR 0005: the rows are in day files and their
  # dictionaries in the logs catalog that every day file shares.
  #
  # Promotion threshold is intentionally conservative — we want fewer,
  # better versions, not version churn.
  #
  # Memory: samples are decoded one row at a time and streamed straight to the
  # tmpdir — never the whole set in RAM. Decoded payloads are far larger than
  # their stored blobs (a production event is ~3.5 KB stored, ~80 KB decoded,
  # ~23× — full Sentry payloads with stack traces and breadcrumbs), so holding
  # 10k of them at once was ~750 MB and OOM-killed the 512 MB ingest worker.
  # We cap the training corpus by *bytes* (TRAIN_MAX_BYTES), which both bounds
  # the worker and `zstd --train`'s own footprint, and auto-tunes across
  # segments (a few fat events, or many small logs — same ceiling). A 112 KB
  # dict needs only ~20 MB of training data; more adds little, especially on
  # large payloads where zstd's own window already captures the redundancy.
  class DictTrainingJob
    SAMPLES = 10_000               # max rows to pull into the random pool
    TRAIN_MAX_BYTES = 24 * 1024 * 1024  # decoded-byte budget for the training set
    EVAL_RATIO = 5                 # while training fills, every Nth sample → eval (≈20%)
    # Target eval-set size. The training set is capped by *memory* (zstd --train
    # loads it whole), but eval samples are read back one file at a time, so a
    # big eval set costs disk + a little time, not RAM. Decoupling the two and
    # growing eval well past the training cut-off is what makes the gain/ratio
    # scores steady: ratio-estimate noise scales ~1/√N, so ~1500 eval samples is
    # roughly 4× steadier than the ~75 we got when eval stopped with training.
    EVAL_TARGET = 1500
    # `zstd --train` reads only the first 128 KB of each sample (ZDICT's
    # per-sample window — facebook/zstd#3111) and warns on "very large"
    # samples. Truncating training samples to that window is therefore free —
    # identical training input — and stops a fat payload's unread tail from
    # eating the TRAIN_MAX_BYTES budget, so it buys more *distinct* samples.
    # Eval samples are left whole: they measure real end-to-end compression.
    ZSTD_SAMPLE_WINDOW = 131_072
    LOOKBACK_DAYS = 7
    # Most rows one issue may put in the sample per day. Sampling is otherwise
    # proportional to rows, so a bug that fires thousands of times in an
    # afternoon fills both the training and eval sets and gets a dictionary
    # promoted for traffic that has already stopped (Booko, 29 Sept 2026: 5,062
    # Shop::FORBIDDEN events in two hours → events v21 at +26%). The cap is per
    # *day*, not per issue, so an issue that is loud every day keeps its weight
    # — on an instance where one issue is most of the traffic, it should be.
    ISSUE_DAY_CAP = 200
    DICT_MAX_BYTES = 112_640      # zstd default
    GAIN_THRESHOLD = 0.10          # 10% — bottom of the user-stated range
    RANDOM_ID_BATCH = 500          # ids per IN list for the :random_ids sampler

    # table => { db:, record:, dict:, platform_column:, issue_column:,
    # blob_column:, sampler: }.
    # platform_column is the SQL column a "table:platform:X" qualifier filters
    # on (events segment by SDK platform; logs segment by source; transactions
    # and span trees have none). issue_column, where the table has one, is what ISSUE_DAY_CAP
    # counts rows by — logs have no issue, so their sample stays proportional.
    # blob_column defaults to payload_blob. sampler :random_ids is for a table
    # too big to sort at random (see #sample_by_random_ids).
    REGISTRY = {
      "events" => {db: :issues_events, record: "IssuesEventsRecord", dict: "Compression::IssuesEventsDict", platform_column: "platform", issue_column: "issue_id"},
      "logs" => {db: :logs, record: "LogsRecord", dict: "Compression::LogsDict", platform_column: "source"},
      "transactions" => {db: :transactions_spans, record: "TransactionsSpansRecord", dict: "Compression::TransactionsSpansDict",
                         blob_column: "measurements_blob", sampler: :random_ids},
      "span_trees" => {db: :transactions_spans, record: "TransactionsSpansRecord", dict: "Compression::TransactionsSpansDict",
                       sampler: :random_ids}
    }.freeze

    def perform(segment)
      table = segment.to_s.split(":").first
      entry = REGISTRY[table] or
        raise ArgumentError, "DictTrainingJob: no registry entry for segment #{segment.inspect}"
      db = entry[:db]
      Rails.logger.info "[DictTrainingJob] training #{segment}"

      Dir.mktmpdir("zstd-train-") do |dir|
        train_dir = File.join(dir, "train")
        eval_dir = File.join(dir, "eval")
        Dir.mkdir(train_dir)
        Dir.mkdir(eval_dir)

        counts = stream_samples(db: db, table: table, segment: segment,
          train_dir: train_dir, eval_dir: eval_dir)
        if counts[:train] < 100
          log_run(db: db, segment: segment, samples: counts[:train], notes: "skipped: too few samples")
          result = {segment: segment, samples: counts[:train], eval_samples: counts[:eval],
                    promoted_version: nil, notes: "too few samples"}
          Rails.logger.info "[DictTrainingJob] #{segment}: #{counts[:train]} train samples — skipped (need ≥100)"
          next result
        end

        candidate_bytes = train_candidate(train_dir)

        eval_files = Dir[File.join(eval_dir, "*")]
        eval_total = eval_files.sum { |f| File.size(f) }
        current = active_dict_bytes(db, segment)
        current_size = current ? compressed_size(eval_files, current) : nil
        candidate_size = compressed_size(eval_files, candidate_bytes)
        current_ratio = current ? current_size.to_f / eval_total : nil
        candidate_ratio = candidate_size.to_f / eval_total
        gain = current.nil? ? 1.0 : (current_size - candidate_size).to_f / current_size

        promoted_version = nil
        if gain > GAIN_THRESHOLD
          promoted_version = promote!(db: db, segment: segment, bytes: candidate_bytes,
            baseline_ratio: candidate_ratio, sample_count: counts[:train])
        end

        log_run(
          db: db, segment: segment,
          samples: counts[:train],
          current_ratio: current_ratio,
          candidate_ratio: candidate_ratio,
          gain: gain,
          promoted: !promoted_version.nil?,
          promoted_to_version: promoted_version
        )

        result = {segment: segment, samples: counts[:train], eval_samples: counts[:eval],
                  current_ratio: current_ratio, candidate_ratio: candidate_ratio,
                  gain: gain, promoted_version: promoted_version}
        Rails.logger.info summarize(result)
        next result
      end
    end

    private

    # One-line human summary of a completed run, e.g.
    #   events: 305 train / 1503 eval → 3.85% of original (26.0×), +20.9% vs current, promoted v4
    #   logs:  8000 train / 1500 eval → 4.10% of original (24.4×), +2.1% vs current, kept current (<10%)
    def summarize(r)
      ratio_pct = (r[:candidate_ratio] * 100).round(2)
      fold = (1.0 / r[:candidate_ratio]).round(1)
      delta =
        if r[:current_ratio].nil?
          "first dict"
        else
          "#{(r[:gain] * 100).round(1)}% vs current"
        end
      outcome =
        if r[:promoted_version]
          "promoted v#{r[:promoted_version]}"
        else
          "kept current (<#{(GAIN_THRESHOLD * 100).round}%)"
        end
      "[DictTrainingJob] #{r[:segment]}: #{r[:samples]} train / #{r[:eval_samples]} eval → " \
        "#{ratio_pct}% of original (#{fold}×), #{delta}, #{outcome}"
    end

    # Pull a random pool of rows, decode each one at a time, and write it
    # straight to the train or eval dir — peak memory is one decoded payload
    # plus the (compressed) result set, never the whole decoded corpus.
    #
    # Two independent stop conditions, because the two sets have different cost
    # ceilings. Training is bounded by *memory* (TRAIN_MAX_BYTES — zstd --train
    # loads it whole), so while it's filling we peel off every EVAL_RATIO-th
    # sample for eval. Once training is full we keep going, pouring the rest of
    # the pool into eval until it reaches EVAL_TARGET — eval costs only disk +
    # one-at-a-time reads, so a large eval set is cheap and makes the scores
    # steady. Returns {train:, eval:} counts.
    def stream_samples(db:, table:, segment:, train_dir:, eval_dir:)
      since = LOOKBACK_DAYS.days.ago

      qualifier_sql, qualifier_bind = segment_qualifier(table, segment)
      binds = [since]
      binds << qualifier_bind if qualifier_bind

      rows = sample(table, qualifier_sql, binds, since)

      train_n = 0
      eval_n = 0
      train_bytes = 0
      rows.each do |(blob, dict_id)|
        payload = Compression::Codec.decode(blob, db: db, dict_id: dict_id)
        next if payload.nil?

        train_full = train_bytes >= TRAIN_MAX_BYTES
        # Once training is full, everything goes to eval; until then, peel off
        # every EVAL_RATIO-th row for eval and send the rest to training.
        if train_full || ((train_n + eval_n) % EVAL_RATIO).zero?
          File.binwrite(File.join(eval_dir, "s-#{eval_n}.json"), payload)
          eval_n += 1
        else
          sample = payload.byteslice(0, ZSTD_SAMPLE_WINDOW)
          File.binwrite(File.join(train_dir, "s-#{train_n}.json"), sample)
          train_n += 1
          train_bytes += sample.bytesize
        end
        break if train_full && eval_n >= EVAL_TARGET
      end
      {train: train_n, eval: eval_n}
    end

    # [blob, dict_id] rows for stream_samples. Logs are a file per day
    # of ingest (ADR 0005), so they're an even share of SAMPLES from each day
    # file in the lookback window, shuffled together. The legacy logs database
    # isn't sampled: it stopped taking logs at the cutover.
    def sample(table, qualifier_sql, binds, since)
      entry = REGISTRY.fetch(table)
      record = entry[:record]
      if entry[:sampler] == :random_ids
        return sample_by_random_ids(table, record.constantize.connection, qualifier_sql, binds, since)
      end
      unless record == "LogsRecord"
        return record.constantize.connection.exec_query(sample_sql(table, qualifier_sql), "DictTrainingJob sample", binds).rows
      end

      shards = Logs::DayFiles.shards.reject { it.legacy? || it.day < since.utc.to_date }
      return [] if shards.empty?

      share = (SAMPLES.to_f / shards.size).ceil
      shards.flat_map { |shard|
        shard.with do
          LogsRecord.with_connection { |conn| conn.exec_query(sample_sql(table, qualifier_sql, limit: share), "DictTrainingJob sample", binds).rows }
        end
      }.shuffle
    end

    # Up to SAMPLES random rows from the lookback window, in random order. Where
    # the table has an issue_column, each (issue, day) first keeps at most
    # ISSUE_DAY_CAP rows. That window function numbers ids, not payloads, so
    # the partition sort stays small however many rows a flood left behind.
    def sample_sql(table, qualifier_sql, limit: SAMPLES)
      issue_column = REGISTRY.fetch(table)[:issue_column]
      blob = blob_column(table)
      candidates = "FROM #{table} WHERE timestamp >= ? AND #{blob} IS NOT NULL #{qualifier_sql}"

      unless issue_column
        return "SELECT #{blob}, dict_id #{candidates} ORDER BY RANDOM() LIMIT #{limit.to_i}"
      end

      <<~SQL.squish
        SELECT #{blob}, dict_id
          FROM #{table}
         WHERE id IN (
           SELECT id FROM (
             SELECT id, ROW_NUMBER() OVER (
                      PARTITION BY #{issue_column}, date(timestamp) ORDER BY RANDOM()) AS n
               #{candidates}
           )
            WHERE n <= #{ISSUE_DAY_CAP.to_i}
            ORDER BY RANDOM()
            LIMIT #{SAMPLES.to_i}
         )
         ORDER BY RANDOM()
      SQL
    end

    # Transactions (and their span trees) run to millions of rows a week, and ORDER BY RANDOM() reads
    # and sorts every one of them to keep SAMPLES. Their ids are nearly gap-free
    # (retention deletes from the old end), so draw SAMPLES random ids between
    # the window's first row and the newest and fetch those instead: index
    # seeks, however big the table. A draw that lands on a row without a blob
    # (written before compression) or outside the segment is simply a miss.
    # Shuffled, because training fills from the front of the list and stops at
    # TRAIN_MAX_BYTES: in id order it would only learn the oldest rows.
    def sample_by_random_ids(table, conn, qualifier_sql, binds, since)
      lo = conn.exec_query("SELECT id FROM #{table} WHERE timestamp >= ? ORDER BY timestamp LIMIT 1",
        "DictTrainingJob window start", [since]).rows.dig(0, 0)
      hi = conn.select_value("SELECT MAX(id) FROM #{table}")
      return [] if lo.nil? || hi.nil? || hi < lo

      span = hi - lo + 1
      ids =
        if span <= SAMPLES
          (lo..hi).to_a
        else
          drawn = Set.new
          drawn << lo + Random.rand(span) while drawn.size < SAMPLES
          drawn.to_a
        end

      # NOT INDEXED keeps SQLite on the rowid lookups: given a project
      # qualifier it otherwise reads the project's every row through the
      # project_id index. No timestamp condition, for the same reason (every id
      # is at or past the window's first row). binds is [since, *qualifier].
      blob = blob_column(table)
      ids.sort.each_slice(RANDOM_ID_BATCH).flat_map { |slice|
        conn.exec_query(<<~SQL.squish, "DictTrainingJob sample", binds.drop(1)).rows
          SELECT #{blob}, dict_id FROM #{table} NOT INDEXED
           WHERE id IN (#{slice.map { Integer(it) }.join(",")})
             AND #{blob} IS NOT NULL #{qualifier_sql}
        SQL
      }.shuffle
    end

    def blob_column(table) = REGISTRY.fetch(table).fetch(:blob_column, "payload_blob")

    # Translate a segment qualifier into a SQL fragment + bind. The "platform"
    # kind filters on the table's segmentation column (events → platform,
    # logs → source); the column name comes from REGISTRY, not user input.
    #   "events"                  → ["", nil]
    #   "events:platform:python"  → ["AND platform = ?", "python"]
    #   "events:project:42"       → ["AND project_id = ?", 42]
    #   "logs:platform:sentry"    → ["AND source = ?", "sentry"]
    def segment_qualifier(table, segment)
      return ["", nil] if segment.to_s == table
      _, kind, *value_parts = segment.to_s.split(":")
      value = value_parts.join(":")
      case kind
      when "platform"
        column = REGISTRY.fetch(table)[:platform_column] or
          raise ArgumentError, "DictTrainingJob: #{table} has no platform segments (#{segment.inspect})"
        ["AND #{column} = ?", value]
      when "project" then ["AND project_id = ?", Integer(value)]
      else
        raise ArgumentError, "DictTrainingJob: unknown segment qualifier #{kind.inspect} in #{segment.inspect}"
      end
    end

    def train_candidate(train_dir)
      out_path = File.join(train_dir, "candidate.dict")
      files = Dir[File.join(train_dir, "s-*.json")]
      cmd = ["zstd", "--train", "--maxdict=#{DICT_MAX_BYTES}", "-o", out_path, *files]
      out, status = Open3.capture2e(*cmd)
      raise "zstd --train failed: #{out}" unless status.success?
      File.binread(out_path)
    end

    def active_dict_bytes(db, segment)
      id = Compression::DictStore.active_id(db, segment)
      return nil unless id
      Compression::DictStore.fetch(db, id).bytes
    end

    # Compress each eval sample on its own, reading from disk one at a time so
    # the eval corpus never sits in memory all at once.
    def compressed_size(eval_files, dict_bytes)
      eval_files.sum { |f| Zstd.compress(File.binread(f), level: Compression::Codec::LEVEL, dict: dict_bytes).bytesize }
    rescue ArgumentError
      # nil dict_bytes — fall back to plain zstd.
      eval_files.sum { |f| Zstd.compress(File.binread(f), level: Compression::Codec::LEVEL).bytesize }
    end

    def promote!(db:, segment:, bytes:, baseline_ratio:, sample_count:)
      klass = dict_model_for(segment)
      klass.transaction do
        klass.where(segment: segment, active: true).update_all(active: false)
        next_version = (klass.where(segment: segment).maximum(:version) || 0) + 1
        klass.create!(
          segment: segment,
          version: next_version,
          dict: bytes,
          trained_at: Time.current,
          sample_count: sample_count,
          baseline_ratio: baseline_ratio,
          active: true
        )
        Compression::DictStore.invalidate_active(db, segment)
        next_version
      end
    end

    def dict_model_for(segment)
      table = segment.to_s.split(":").first
      REGISTRY.fetch(table)[:dict].constantize
    end

    def log_run(db:, segment:, samples:, current_ratio: nil, candidate_ratio: nil, gain: nil,
      promoted: false, promoted_to_version: nil, notes: nil)
      dict_model_for(segment).connection.exec_insert(
        <<~SQL,
          INSERT INTO dictionary_training_runs
            (segment, ran_at, samples, current_ratio, candidate_ratio, gain, promoted, promoted_to_version, notes)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL
        "DictTrainingJob log",
        [segment, Time.current, samples, current_ratio, candidate_ratio, gain,
          promoted ? 1 : 0, promoted_to_version, notes]
      )
    end
  end
end
