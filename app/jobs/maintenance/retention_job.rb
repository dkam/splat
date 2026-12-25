module Maintenance
  # Daily delete-by-timestamp of aged events/transactions/spans across both
  # new SQLite files. Histograms are retained much longer than raw rows.
  # After each table's batch loop we run PRAGMA incremental_vacuum on the
  # affected DB to actually return pages to disk (auto_vacuum is set to
  # INCREMENTAL on these DBs, so freed pages don't get reclaimed until we ask).
  # Logs are deleted a day file at a time instead (see retire_logs).
  class RetentionJob
    BATCH_SIZE = 500
    SLEEP_BETWEEN_BATCHES = 0.05
    # Argument to `PRAGMA incremental_vacuum(N)`.
    #
    # Measured (auto_vacuum=INCREMENTAL, WAL, 4 KB pages): each call reclaims
    # exactly ONE page whatever N is — (1), (10) and (50) all reclaim one, most
    # likely because the driver steps the pragma's statement once rather than to
    # completion. So N is close to inert and the number of *calls* is what
    # reclaims space. That is why the old single-call version returned 4 KB per
    # database per day against deletes freeing several GB, and why the loop
    # below is keyed off freelist_count rather than off this number.
    VACUUM_PAGES = 1000
    # Per-database budget. The freelist survives across runs, so stopping early
    # costs nothing but time — the next run resumes where this one stopped.
    #
    # Sized from production measurement (2026-09-12): ~1,300 steps/sec at one
    # page each, ~1,000/sec once the periodic pause below is counted — about
    # 4 MB/s. One night of log retention deletes ~776k rows and frees on the
    # order of 1.8 GB, so anything under ~450s loses ground every single night
    # while appearing to work. The 120s this first shipped with bought ~640 MB
    # per database against a backlog that had reached 31.6 GB on the logs DB
    # alone. 900s clears a night's deletes and still eats into the backlog;
    # three databases bounds the job's time here at 45 minutes, overnight.
    VACUUM_MAX_SECONDS = 900

    # How many times a stalled loop may checkpoint and try again before
    # accepting that nothing further is reclaimable this run.
    #
    # A stall is usually not the end of the work — it is the WAL holding
    # references to pages that are already free (see #checkpoint). Capped
    # rather than unlimited because a TRUNCATE checkpoint waits on readers and
    # is not free; if three of them in a row buy no progress, the pages really
    # are pinned and the next run can have them.
    VACUUM_CHECKPOINT_RETRIES = 3
    # Breathe periodically so ingest and the hourly rollup can get the lock.
    # Every step would be far too often: a step costs ~0.1ms and reclaims one
    # page, so sleeping 50ms after each would cap a 120s budget at ~2400 pages
    # (~10 MB) and the backlog would never clear. Batching the pause keeps a
    # roughly 1:2 work:sleep duty cycle while reclaiming on the order of a GB
    # per run. (Each PRAGMA is its own implicit transaction, so the write lock
    # is already released between steps; this just widens the window.)
    VACUUM_STEP_PAUSE = 0.05
    VACUUM_PAUSE_EVERY = 200
    # StatementTimeout/LockWaitTimeout are both StatementInvalid subclasses, so
    # contention is identified by message rather than class.
    BUSY_MESSAGE = /database (?:table )?is locked|BusyException/i
    # How often a step that's still deleting says how far it's got.
    PROGRESS_SECONDS = 300

    def perform
      Rails.logger.info "[Maintenance::RetentionJob] starting"
      start = Time.current
      setting = Setting.instance

      events_deleted = step("events") { retire_events(setting.events_data_cutoff_date) }
      transactions_deleted, spans_deleted, span_trees_deleted = retire_transactions_and_spans(
        transactions_cutoff: setting.transactions_data_cutoff_date,
        spans_cutoff: setting.spans_data_cutoff_date
      )
      logs_deleted = step("logs") { retire_logs(setting.logs_data_cutoff_date) }
      # Both aggregate tables share the long histogram retention clock — they're
      # the historical performance record that outlives the raw transactions.
      histograms_deleted = step("histograms") { retire_histograms(setting.histograms_cutoff_date) }
      hourly_stats_deleted = step("hourly_stats") { retire_hourly_stats(setting.histograms_cutoff_date) }
      facets_deleted = step("facets") { retire_facets(setting) }
      # Lives on issues_events, so it must be deleted before that DB is vacuumed.
      issue_facets_deleted = step("issue_facets") { retire_issue_facets(setting.events_data_cutoff_date) }
      # Monitor runs sit beside the issues they raise, so they share its clock.
      check_ins_deleted = step("check_ins") { retire_check_ins(setting.events_data_cutoff_date) }

      vacuum(IssuesEventsRecord)
      vacuum(TransactionsSpansRecord)

      duration = (Time.current - start).round(2)
      SelfLog.info "[Maintenance::RetentionJob] done in #{duration}s — events:#{events_deleted}, transactions:#{transactions_deleted}, spans:#{spans_deleted}, span_trees:#{span_trees_deleted}, logs:#{logs_deleted}, histograms:#{histograms_deleted}, hourly_stats:#{hourly_stats_deleted}, facets:#{facets_deleted}, issue_facets:#{issue_facets_deleted}, check_ins:#{check_ins_deleted}"
      {
        duration: duration,
        events_deleted: events_deleted,
        transactions_deleted: transactions_deleted,
        spans_deleted: spans_deleted,
        span_trees_deleted: span_trees_deleted,
        logs_deleted: logs_deleted,
        histograms_deleted: histograms_deleted,
        hourly_stats_deleted: hourly_stats_deleted,
        facets_deleted: facets_deleted,
        issue_facets_deleted: issue_facets_deleted,
        check_ins_deleted: check_ins_deleted
      }
    end

    private

    # Runs one part of the pass and says how many rows went and how long it
    # took, so a pass that's slow or stuck can be placed: it's in the part after
    # the last one reported. #progress says more while a long one runs.
    def step(name)
      @step = name
      @step_started = @progress_at = monotonic
      rows = yield
      seconds = (monotonic - @step_started).round(1)
      SelfLog.info("[Maintenance::RetentionJob] #{name}: #{rows} deleted in #{seconds}s",
        step: name, rows: rows, duration_s: seconds)
      rows
    ensure
      @step = nil
    end

    # Called after every batch; logs once in PROGRESS_SECONDS.
    def progress(rows)
      return if @step.nil? || monotonic - @progress_at < PROGRESS_SECONDS

      @progress_at = monotonic
      seconds = (@progress_at - @step_started).round
      SelfLog.info("[Maintenance::RetentionJob] #{@step}: #{rows} deleted so far, #{seconds}s in",
        step: @step, rows: rows, duration_s: seconds)
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Drop facet values not seen within their stream's data-retention window: a
    # value absent that long points at zero surviving rows, so it should leave the
    # dropdown. facets is on the primary DB (not vacuumed here); the churn is a
    # handful of rows, so incremental_vacuum isn't worth it.
    #
    # A transaction kind classifies rollup rows, not raw ones, so it keeps the
    # rollups' clock: a job pruned with its raw rows would turn the rollups it
    # still has into web requests.
    def retire_facets(setting)
      batched_delete_all(Facet.where(stream: "log").where("last_seen_at < ?", setting.logs_data_cutoff_date)) +
        batched_delete_all(Facet.where(stream: "transaction").where("last_seen_at < ?", setting.transactions_data_cutoff_date)) +
        batched_delete_all(Facet.where(stream: TransactionKind::STREAM).where("last_seen_at < ?", setting.histograms_cutoff_date))
    end

    # Same rule as retire_facets, on the events clock: once every event carrying
    # the value has aged out, the issue can no longer be said to have been seen
    # there, so it should stop matching that filter. Separate from retire_facets
    # because this table is on issues_events and scales with issues × values,
    # rather than being the primary DB's small closed set of dropdown options.
    def retire_issue_facets(cutoff)
      batched_delete_all(IssueFacet.where("last_seen_at < ?", cutoff))
    end

    def retire_check_ins(cutoff)
      batched_delete_all(CronCheckIn.where("started_at < ?", cutoff))
    end

    # Logs go a whole day file at a time (ADR 0005), once the day it took logs
    # in has ended before the cutoff: no row deletes, so nothing to vacuum.
    # The legacy logs database goes whole too, once the newest log it took is
    # past the cutoff; until then nothing is deleted from it either.
    def retire_logs(cutoff)
      Logs::DayFiles.shards.sum do |shard|
        next 0 unless logs_retired?(shard, cutoff)

        rows = shard.with { Log.count }
        Logs::DayFiles.delete!(shard)
        Rails.logger.info "[Maintenance::RetentionJob] deleted #{shard.path} (#{rows} logs)"
        rows
      end
    end

    def logs_retired?(shard, cutoff)
      return shard.day < cutoff.utc.to_date unless shard.legacy?

      # ids follow ingest order, so the highest is the newest log taken in.
      newest = shard.with { Log.unscoped.order(id: :desc).pick(:created_at) }
      newest.nil? || newest < cutoff
    end

    def retire_events(cutoff)
      scope = Event.where("timestamp < ?", cutoff)
      affected_issue_ids = scope.distinct.pluck(:issue_id).compact
      deleted = delete_oldest_first(scope)
      recount_issues(affected_issue_ids)
      deleted
    end

    # Delete aged transactions, the span-tree blobs tied to them, and (during the
    # dual-read window) any legacy per-span rows. Spans/span_trees share the
    # shorter span retention window, so we drop those first by their own cutoff.
    #
    # The legacy `Span` pruning stays until the blob cutover's transactions have
    # fully aged out (~30 days); after that, drop the Span branches here, the
    # `spans` table, and the from_record fallback in Span.for_transaction.
    def retire_transactions_and_spans(transactions_cutoff:, spans_cutoff:)
      spans_deleted = step("spans") { delete_oldest_first(Span.where("timestamp < ?", spans_cutoff)) }
      span_trees_deleted = step("span_trees") { delete_oldest_first(SpanTree.where("timestamp < ?", spans_cutoff)) }

      # Any spans/span_trees still linked to a retiring transaction go with it,
      # regardless of span cutoff, just before their batch of transactions does.
      # Scoped to the project (transaction_id is not globally unique).
      txn_deleted = step("transactions") do
        delete_oldest_first(Transaction.where("timestamp < ?", transactions_cutoff)) do |batch|
          batch.pluck(:project_id, :transaction_id).group_by(&:first).each do |project_id, pairs|
            linked = {project_id: project_id, transaction_id: pairs.map(&:last)}
            spans_deleted += Span.where(linked).delete_all
            span_trees_deleted += SpanTree.where(linked).delete_all
          end
        end
      end
      [txn_deleted, spans_deleted, span_trees_deleted]
    end

    def retire_histograms(cutoff)
      batched_delete_all(TransactionHistogramAR.where("hour_bucket < ?", cutoff))
    end

    def retire_hourly_stats(cutoff)
      batched_delete_all(TransactionHourlyStatAR.where("hour_bucket < ?", cutoff))
    end

    # Step incremental_vacuum until the freelist is drained, the budget runs
    # out, or another writer wants the lock.
    #
    # This used to be a single `incremental_vacuum(1000)` call per database per
    # run — 4 MB against daily deletes that free several GB, so the freelist
    # only ever grew and the files never shrank. (That is what the Booko notes
    # saw as a retention problem; retention was fine.) Looping is the fix, but
    # it has to stay polite: Analytics::HistogramRollupJob fires hourly against
    # this same DB and gets buried if it can't get in, so yield on the first
    # sign of contention rather than grinding.
    def vacuum(base, pages: VACUUM_PAGES, max_seconds: VACUUM_MAX_SECONDS, pause: VACUUM_STEP_PAUSE)
      conn = base.connection
      started = monotonic

      # Checkpoint first, or there is close to nothing to reclaim: the deletes
      # above have just written a large WAL, and a free page the WAL still
      # references can't be truncated out of the main DB file.
      checkpoint(conn, base)

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + max_seconds
      before = freelist_count(conn)
      steps = 0
      stalls = 0

      remaining = before
      while remaining > 0
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        conn.execute("PRAGMA incremental_vacuum(#{pages})")
        steps += 1

        progressed = freelist_count(conn)

        # A step that reclaims nothing is not the same as no work left. In WAL
        # mode the freelist can stop falling purely because the WAL references
        # those pages, and the fix for that is another checkpoint — not
        # stopping. Production 2026-09-12: this loop halted after 1,696 steps
        # with 7,849,972 pages (31.6 GB) still free, and LogsFtsOptimizeJob
        # reclaimed 131,141 of them from the same file three minutes later,
        # having done nothing but wait for WalCheckpointJob to TRUNCATE.
        #
        # Bail out without spinning the budget only once a bounded number of
        # checkpoints in a row have bought nothing; the freelist persists, so
        # whatever is left is the next run's.
        if progressed >= remaining
          break if stalls >= VACUUM_CHECKPOINT_RETRIES

          stalls += 1
          checkpoint(conn, base)
          remaining = freelist_count(conn)
          next
        end

        remaining = progressed
        sleep pause if pause > 0 && (steps % VACUUM_PAUSE_EVERY).zero?
      end

      after = freelist_count(conn)
      # Say which stopping rule fired — "still 5M pages free" reads very
      # differently depending on whether we ran out of time or SQLite simply
      # wouldn't give the pages back yet.
      stopped =
        if after.zero? then "drained"
        elsif Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline then "hit #{max_seconds}s budget"
        else "no further pages reclaimable after #{stalls} checkpoint(s) — WAL still references them"
        end
      seconds = (monotonic - started).round(1)
      SelfLog.info(
        "[Maintenance::RetentionJob] vacuum #{base}: freelist #{before} -> #{after} " \
        "in #{steps} step(s), #{seconds}s — #{stopped}#{", resuming next run" unless after.zero?}",
        step: "vacuum #{base}", freelist_before: before, freelist_after: after, duration_s: seconds
      )
      {freelist_before: before, freelist_after: after, steps: steps, stalls: stalls}
    rescue ActiveRecord::StatementInvalid => e
      # Contention is expected and fine — the freelist persists, so whatever is
      # left just gets picked up next run. Anything else (no such pragma, a
      # non-SQLite adapter) is equally not worth aborting the whole retention
      # pass for, but say which happened.
      reason = e.message.match?(BUSY_MESSAGE) ? "database locked" : e.message
      SelfLog.warn "[Maintenance::RetentionJob] incremental_vacuum stopped on #{base}: #{reason}"
      nil
    end

    # TRUNCATE, not PASSIVE. PASSIVE is exactly what SQLite already does by
    # itself at COMMIT, and it is what already lost the race on this instance —
    # Maintenance::WalCheckpointJob documents the 2026-08-17 runaway in detail.
    # It copies frames only until it meets an active reader, then gives up; on
    # a continuously-ingesting logs DB that means it frequently does nothing,
    # and every free page whose frames are still in the WAL stays pinned.
    #
    # A busy result is a normal outcome, not a failure: a reader held on, the
    # WAL is unchanged, and the vacuum proceeds anyway — there may well be
    # reclaimable pages regardless. Whatever is left waits for the next run.
    def checkpoint(conn, base)
      conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
      true
    rescue ActiveRecord::StatementInvalid => e
      SelfLog.warn "[Maintenance::RetentionJob] checkpoint failed on #{base}: #{e.message}"
      false
    end

    def freelist_count(conn)
      conn.select_value("PRAGMA freelist_count").to_i
    end

    # For the big tables, whose scope is a cutoff on their indexed timestamp.
    # Yields each batch before deleting it.
    #
    # Not in_batches: it pages in id order, so SQLite walks the table by id and
    # tests each row's timestamp. That's quick while there are aged rows to
    # find, but the last batch comes up short, and SQLite reads the rest of the
    # table to know it. On Booko's instance that was 7,500 of a night's 8,800
    # seconds, in three statements, each freezing the process while it ran.
    # In timestamp order the index has the aged rows first and ends at the
    # cutoff, and since each batch is deleted the next one starts at the front.
    def delete_oldest_first(scope)
      total = 0
      loop do
        ids = scope.order(:timestamp).limit(BATCH_SIZE).ids
        break if ids.empty?

        batch = scope.klass.where(id: ids)
        yield batch if block_given?
        total += batch.delete_all
        progress(total)
        sleep SLEEP_BETWEEN_BATCHES
      end
      total
    end

    # For the small tables, and the rollups, whose hour_bucket has no index of
    # its own: one walk by id beats a scan and a sort for every batch.
    def batched_delete_all(scope)
      total = 0
      scope.in_batches(of: BATCH_SIZE) do |batch|
        total += batch.delete_all
        progress(total)
        sleep SLEEP_BETWEEN_BATCHES
      end
      total
    end

    def recount_issues(issue_ids)
      return if issue_ids.empty?
      issue_ids.each_slice(BATCH_SIZE) do |batch|
        Issue.where(id: batch).update_all(
          "count = (SELECT COUNT(*) FROM events WHERE events.issue_id = issues.id)"
        )
        sleep SLEEP_BETWEEN_BATCHES
      end
    end

    # The aggregate tables have no Ruby model — define thin ones inline so
    # we can use scope chaining + in_batches.
    class TransactionHistogramAR < TransactionsSpansRecord
      self.table_name = "transaction_histograms"
    end

    class TransactionHourlyStatAR < TransactionsSpansRecord
      self.table_name = "transaction_hourly_stats"
    end
  end
end
