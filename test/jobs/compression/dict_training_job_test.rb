require "test_helper"

class Compression::DictTrainingJobTest < ActiveSupport::TestCase
  def setup
    @project = Project.create!(name: "Test Project", slug: "test", public_key: "test-key")
  end

  # Build n events whose decoded payloads share enough structure for zstd to
  # learn a dictionary. `value_bytes` pads each payload so we can drive the
  # byte-budget / truncation paths without needing production-sized data.
  # `type` picks the issue (events group by exception type + top frame), and
  # `at` the event timestamp.
  def seed_events(n, value_bytes: 200, type: "RuntimeError", at: Time.current)
    n.times do |i|
      payload = {
        "message" => "boom #{i}",
        "platform" => "ruby",
        "timestamp" => at.iso8601,
        "exception" => {"values" => [{"type" => type, "value" => "x" * value_bytes,
                                      "stacktrace" => {"frames" => Array.new(15) { |j| {"filename" => "app/models/thing_#{j}.rb", "lineno" => j, "function" => "call"} }}}]}
      }
      Event.create_from_sentry_payload!("evt-#{SecureRandom.hex(8)}", payload, @project)
    end
  end

  # Run only the sampler (no zstd) and tally the exception type of every
  # sampled payload, train and eval together.
  def sampled_types
    Dir.mktmpdir do |dir|
      train_dir = File.join(dir, "train")
      eval_dir = File.join(dir, "eval")
      Dir.mkdir(train_dir)
      Dir.mkdir(eval_dir)
      Compression::DictTrainingJob.new.send(:stream_samples, db: :issues_events, table: "events",
        segment: "events", train_dir: train_dir, eval_dir: eval_dir)
      Dir[File.join(dir, "*", "*")].map { |f| JSON.parse(File.read(f)).dig("exception", "values", 0, "type") }.tally
    end
  end

  def last_run
    Compression::IssuesEventsDict.connection.exec_query(
      "SELECT * FROM dictionary_training_runs ORDER BY id DESC LIMIT 1"
    ).first
  end

  def with_const(klass, name, value)
    old = klass.const_get(name)
    klass.send(:remove_const, name)
    klass.const_set(name, value)
    yield
  ensure
    klass.send(:remove_const, name)
    klass.const_set(name, old)
  end

  test "trains and promotes a first dictionary for events" do
    seed_events(150)

    result = nil
    assert_difference -> { Compression::IssuesEventsDict.where(segment: "events", active: true).count }, 1 do
      result = Compression::DictTrainingJob.new.perform("events")
    end

    run = last_run
    assert_equal 1, run["promoted"]
    assert_operator run["samples"], :>=, 100
    assert_operator run["candidate_ratio"].to_f, :>, 0.0

    # perform returns a usable score summary (not a raw ActiveRecord::Result).
    assert_operator result[:promoted_version], :>=, 1
    assert_operator result[:candidate_ratio], :>, 0.0
    assert_operator result[:candidate_ratio], :<, 1.0
    assert_equal run["samples"], result[:samples]   # samples == training-set size
    assert_operator result[:eval_samples], :>, 0
  end

  test "skips and logs when there are too few samples" do
    seed_events(20)

    assert_no_difference -> { Compression::IssuesEventsDict.count } do
      Compression::DictTrainingJob.new.perform("events")
    end

    assert_match(/too few samples/, last_run["notes"])
  end

  test "bounds the training set by bytes rather than holding the whole corpus" do
    # Each payload decodes to >40 KB; with a tiny byte budget the training set
    # must stop well before consuming all rows, proving it streams + caps the
    # *training* corpus instead of materialising everything (the OOM that took
    # down the ingest worker). 200 KB / ~40 KB-per-sample ⇒ a handful of train
    # samples, so the logged (training) sample count stays far below 120.
    seed_events(120, value_bytes: 40_000)

    with_const(Compression::DictTrainingJob, :TRAIN_MAX_BYTES, 200_000) do
      Compression::DictTrainingJob.new.perform("events")
    end

    assert_operator last_run["samples"], :<, 60
  end

  test "eval set is decoupled from the training cap and grows to EVAL_TARGET" do
    # The wobble fix: the training set is memory-bounded (small), but eval keeps
    # filling past where training stopped — up to EVAL_TARGET — so the score is
    # measured on many more samples. stream_samples is exercised directly (no
    # zstd) to assert the split sizes precisely. Spread over several issues so
    # ISSUE_DAY_CAP doesn't thin the pool below EVAL_TARGET.
    7.times { |k| seed_events(50, type: "Spread#{k}Error") }
    job = Compression::DictTrainingJob.new

    Dir.mktmpdir do |dir|
      train_dir = File.join(dir, "train")
      eval_dir = File.join(dir, "eval")
      Dir.mkdir(train_dir)
      Dir.mkdir(eval_dir)

      counts =
        with_const(Compression::DictTrainingJob, :TRAIN_MAX_BYTES, 60_000) do
          with_const(Compression::DictTrainingJob, :EVAL_TARGET, 200) do
            job.send(:stream_samples, db: :issues_events, table: "events", segment: "events",
              train_dir: train_dir, eval_dir: eval_dir)
          end
        end

      assert_operator counts[:eval], :>=, 200            # eval reached its own target...
      assert_operator counts[:eval], :>, counts[:train]  # ...past where training stopped
      assert_operator counts[:train], :>=, 1
      assert_equal counts[:train], Dir.children(train_dir).size
      assert_equal counts[:eval], Dir.children(eval_dir).size
    end
  end

  test "an issue that floods the window is capped in the sample" do
    # A bug firing thousands of times in an afternoon must not become the whole
    # training and eval set — the dict it produces is tuned for traffic that has
    # usually stopped by the time the nightly run promotes it.
    seed_events(60, type: "FloodError")
    5.times { |k| seed_events(10, type: "Steady#{k}Error") }

    types = with_const(Compression::DictTrainingJob, :ISSUE_DAY_CAP, 20) { sampled_types }

    assert_equal 20, types["FloodError"]
    5.times { |k| assert_equal 10, types["Steady#{k}Error"] }  # under the cap: all kept
  end

  # Logs are a file per ingest day (ADR 0005): the sample is drawn from each
  # day file in the lookback window, and trains a logs dictionary in the
  # catalog the files share.
  test "trains a logs dictionary from the day files in the lookback window" do
    [Time.current, 2.days.ago, 30.days.ago].each do |at|
      60.times do |i|
        Log.create!(project_id: @project.id, log_id: log_id_at(at), timestamp: at, level: :info, source: "sentry",
          body: "Completed 200 OK in #{i}ms", payload: {"body" => "Completed 200 OK in #{i}ms (Views: 1ms | ActiveRecord: 2ms)",
                                                        "attributes" => {"sentry.environment" => {"value" => "production"}}})
      end
    end

    result = Compression::DictTrainingJob.new.perform("logs")

    assert_equal 120, result[:samples] + result[:eval_samples], "both recent day files, not the one past the lookback"
  end

  test "the issue cap is per day, so an issue loud every day keeps its weight" do
    3.times { |d| seed_events(30, type: "DailyError", at: d.days.ago) }

    types = with_const(Compression::DictTrainingJob, :ISSUE_DAY_CAP, 20) { sampled_types }

    assert_equal 60, types["DailyError"]
  end

  # ---- Transactions' measurements ----

  # n transactions whose measurements look like ingest's: a few SQL patterns,
  # each with one example carrying its literals.
  def seed_transactions(n, at: Time.current)
    tables = %w[users posts comments tags links]
    n.times.map do |i|
      patterns = tables.to_h { |t|
        [%(SELECT "#{t}".* FROM "#{t}" WHERE "#{t}"."id" = ? LIMIT ?),
          {"count" => 1 + (i % 3), "distinct_count" => 1, "total_time_ms" => 0.4 + i,
           "examples" => [%(SELECT "#{t}".* FROM "#{t}" WHERE "#{t}"."id" = #{i * 7} LIMIT 1 /*action='show'*/)]}]
      }
      @project.transactions.create!(transaction_id: "tx-#{SecureRandom.hex(8)}", transaction_name: "Things#show",
        timestamp: at, duration: 10, measurements: {"query_analysis" => {"query_patterns" => patterns}})
    end
  end

  def sample_transactions(since: Compression::DictTrainingJob::LOOKBACK_DAYS.days.ago)
    Compression::DictTrainingJob.new.send(:sample, "transactions", "", [since], since)
  end

  test "trains and promotes a first dictionary for transactions" do
    seed_transactions(150)

    result = nil
    assert_difference -> { Compression::TransactionsSpansDict.where(segment: "transactions", active: true).count }, 1 do
      result = Compression::DictTrainingJob.new.perform("transactions")
    end

    # The run is logged beside the dictionary, in the transactions database.
    run = Compression::TransactionsSpansDict.connection.exec_query(
      "SELECT * FROM dictionary_training_runs ORDER BY id DESC LIMIT 1"
    ).first
    assert_equal "transactions", run["segment"]
    assert_equal 1, run["promoted"]
    assert_operator result[:candidate_ratio], :<, 1.0

    # And the next transaction is written with it.
    Compression::DictStore.reset!
    txn = seed_transactions(1).first
    assert_equal Compression::TransactionsSpansDict.find_by(active: true).id, txn.reload.dict_id
    assert_equal 5, txn.query_patterns.size
  ensure
    Compression::DictStore.reset!
  end

  test "the transactions sample skips rows written before compression" do
    seed_transactions(30)
    Transaction.where(id: Transaction.order(:id).limit(10).select(:id)).update_all(measurements_blob: nil)

    rows = sample_transactions

    assert_equal 20, rows.size
    assert rows.all? { |(blob, _dict_id)| blob }
  end

  test "the transactions sample draws random ids from the window, not every row" do
    seed_transactions(5, at: 10.days.ago)
    recent = seed_transactions(40)

    rows = with_const(Compression::DictTrainingJob, :SAMPLES, 15) { sample_transactions }

    assert_operator rows.size, :<=, 15
    assert_operator rows.size, :>, 0
    blobs = recent.map { |t| Transaction.find(t.id).measurements_blob }
    assert rows.all? { |(blob, _)| blobs.include?(blob) }, "only rows from the lookback window"
  end

  test "the transactions sample looks rows up by id, even for a project segment" do
    # A project_id index would otherwise read the project's every row, which on
    # a big instance is most of the table. SQLite has no statistics here and
    # guesses a table's size from its b-tree, so the plan only flips on a table
    # with some bulk to it; a few thousand rows is enough.
    blob = Compression::Codec.encode(%({"query_analysis":{}}), db: :transactions_spans, dict_id: nil)
    now = Time.current
    Transaction.insert_all!(Array.new(3000) { |i|
      {project_id: @project.id, transaction_id: "bulk-#{i}", transaction_name: "Bulk#show", timestamp: now,
       duration: 1, measurements_blob: blob, created_at: now, updated_at: now}
    })
    queries = []
    callback = ->(*, payload) { queries << payload if payload[:name] == "DictTrainingJob sample" }
    since = 7.days.ago
    job = Compression::DictTrainingJob.new
    qualifier_sql, bind = job.send(:segment_qualifier, "transactions", "transactions:project:#{@project.id}")
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      job.send(:sample, "transactions", qualifier_sql, [since, bind], since)
    end

    refute_empty queries
    queries.each do |q|
      plan = Transaction.connection.exec_query("EXPLAIN QUERY PLAN #{q[:sql]}", "plan", [bind]).rows.map(&:last).join("\n")
      assert_match(/USING INTEGER PRIMARY KEY/, plan)
      refute_match(/USING (COVERING )?INDEX/, plan)
    end
  end

  # ---- Span trees ----

  test "trains and promotes a first dictionary for span trees, beside the transactions one" do
    Compression::DictStore.reset!
    other = Compression::TransactionsSpansDict.create!(segment: "transactions", version: 1, dict: "x" * 100,
      trained_at: Time.current, active: true)
    tree = ->(i) {
      {"trace_id" => SecureRandom.hex(16), "spans" => Array.new(8) { |s|
        {"span_id" => SecureRandom.hex(8), "op" => "db.sql.active_record", "sequence" => s,
         "description" => %(SELECT "things".* FROM "things" WHERE "things"."id" = ? LIMIT ?), "tags" => {}, "data" => {"n" => i}}
      }}
    }
    write = ->(i) {
      SpanTree.create_from_tree!(project_id: @project.id, transaction_id: "st-#{i}", timestamp: Time.current,
        tree: tree.call(i), span_count: 8, spans_truncated: false)
    }
    150.times(&write)

    result = Compression::DictTrainingJob.new.perform("span_trees")

    assert_equal 1, result[:promoted_version]
    dict = Compression::TransactionsSpansDict.find_by(segment: "span_trees", active: true)
    assert_predicate other.reload, :active?, "promoting one segment leaves the other's dictionary active"

    after = write.call(150)
    assert_equal dict.id, after.dict_id
    assert_equal 8, SpanTree.find(after.id).tree["spans"].size
  ensure
    Compression::DictStore.reset!
  end

  test "transactions have no platform segments" do
    error = assert_raises(ArgumentError) do
      Compression::DictTrainingJob.new.send(:segment_qualifier, "transactions", "transactions:platform:ruby")
    end
    assert_match(/no platform segments/, error.message)
  end
end
