# frozen_string_literal: true

module Ingest
  # Common loop + shutdown plumbing for any tuber consumer. Subclasses
  # implement #process_batch(jobs); the base handles reserve_batch, the timeout
  # case, and the stop flag. A subclass that settles its jobs once the batch
  # is done hands them to #finalize, which deletes them in one delete-batch.
  class TubeConsumer
    DEFAULT_BATCH_SIZE = 100
    RETRY_DELAY = 5

    # When the tubes are empty, long-poll the batch reserve for this many
    # seconds (the server parks the waiter) rather than hot-looping. The
    # timeout bounds the park so the loop still wakes periodically to honour the
    # @stop flag for graceful shutdown — so it's also how long an idle consumer
    # takes to stop. Keep it well under Docker's 10s grace after TERM: at 30s,
    # every deploy ended with idle consumers killed rather than stopped. An
    # empty reserve every 5s per consumer is nothing to tuber.
    RESERVE_TIMEOUT = 5

    # Bury rather than release once a job has been re-tried this many times,
    # so a poison-pill body doesn't cycle on the tube forever.
    MAX_RETRIES = 5

    # How often to touch the jobs a batch is still working on. A job's TTR is
    # the server's "is this worker still alive?" timer: hold a job longer than
    # its TTR without touching and tuber assumes the worker died, and makes the
    # job ready for someone else — while this worker is still busy with it.
    #
    # Not theoretical. Maintenance::StorageStatsJob's deep pass walks every page
    # of every DB (~40 minutes on a 114 GB instance) against the 120s
    # Tuber::DEFAULT_TTR. It was requeued ~20x per run, then re-reserved the
    # moment it finished (its own delete had already become a no-op NotFound),
    # and re-run forever — starving splat.maintenance, which is where
    # Maintenance::RetentionJob lives. A database that never purges because its
    # stats job is too slow to measure it.
    #
    # Must stay comfortably under the shortest TTR any producer uses
    # (Tuber::DEFAULT_TTR is 120s). Touching early is free; touching late isn't.
    TOUCH_INTERVAL = 30

    # A heartbeat this many intervals after the last is reported: something kept
    # every other thread in the process from running.
    LATE_BEATS = 2

    # Seconds to wait between attempts to (re)connect to tuber. The worker
    # retries for as long as it takes — on boot it waits for tuber to come up,
    # and after a tuber restart it reconnects and re-watches its tube — so a
    # worker started before tuber (or one whose tuber gets bounced) recovers on
    # its own instead of dying. A worker with no live tuber has nothing to do
    # but wait, so there's no point crashing out; @stop still breaks the wait
    # promptly for a clean shutdown.
    CONNECT_RETRY_INTERVAL = 2

    # Body keys worth naming in a bury report (see #job_identity). Ids and
    # slugs only — never a payload, which is the thing that's too big to log.
    IDENTITY_KEYS = %w[class project_id event_id transaction_id check_in_id monitor_slug].freeze

    attr_reader :tube, :batch_size

    def initialize(tube:, batch_size: DEFAULT_BATCH_SIZE)
      @tube = tube
      @batch_size = batch_size
      @stop = false
    end

    def stop!
      @stop = true
    end

    def run
      # Wait for tuber before entering the loop — a worker may boot before
      # tuber is up (or with tuber briefly gone). connect! opens the connection
      # and WATCHes on the same thread that reserves: tuber-gem connections are
      # per-thread, so a watch! issued on another thread wouldn't apply to the
      # socket this thread reserves on, and the worker would silently reserve
      # from `default` (empty) and never drain its tube.
      return unless connect_with_retry

      start_cache_boost

      until @stop
        begin
          process_one_batch
        rescue *Tuber::CONNECTION_ERRORS => e
          # Tuber went away mid-loop (a restart outlasting the gem's own
          # in-command retries, or a delete it won't repeat). Rebuild the connection — this re-WATCHes the
          # tube — and carry on; in-flight jobs are re-reserved after their TTR.
          log_exception("[#{self.class.name}] tuber connection lost, reconnecting", e)
          break unless reconnect
        rescue => e
          log_exception("[#{self.class.name}] loop error (continuing)", e)
          sleep 1
        end
      end
    ensure
      close_client
    end

    def process_one_batch
      jobs = reserve_batch
      @cache_boost&.reserved(jobs.size)

      unless jobs.empty?
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        keeping_alive { process_batch(jobs) }
        ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
        Rails.logger.info "[#{self.class.name}] processed #{jobs.size} in #{ms}ms"
        @cache_boost&.processed(jobs.size, ms)
      end

      @cache_boost&.report_if_due
    end

    # Run the block with a heartbeat that keeps this consumer's reservations,
    # so a batch slower than its TTR keeps the jobs it's still working on (see
    # TOUCH_INTERVAL).
    #
    # Each beat is one touch-all (tuber 0.12+), which touches every job this
    # connection holds: the batch, less the jobs already settled. It was a
    # touch per job, a hundred for a full batch, and a job already deleted
    # answered each one with an error.
    #
    # The heartbeat shares this consumer's connection deliberately: a
    # reservation belongs to the connection that made it, and touch-all
    # touches that connection's. The gem serialises commands on its mutex, and
    # nothing reserves while a batch is in flight, so the touch only ever
    # contends with this batch's own deletes.
    def keeping_alive
      # A queue rather than a flag + sleep: pop(timeout:) waits the full
      # interval but wakes the instant the batch finishes, so `ensure` never
      # blocks waiting for a nap to end.
      finished = Queue.new
      # Read here, not in the thread: a batch that opens with a long statement
      # holds the thread up before its first line.
      started = monotonic
      heartbeat = Thread.new { beat_until(finished, started) }
      yield
    ensure
      finished&.push(true)
      # join, not kill: killing mid-touch would abandon a half-written command
      # on the shared socket and desync the protocol for every later reserve.
      heartbeat&.join(TOUCH_INTERVAL)
    end

    # Overridable so tests can drive the heartbeat without waiting on the wall
    # clock. A subclass can't just redefine TOUCH_INTERVAL — Ruby resolves
    # constants lexically, so the reference above would still find this class's.
    def touch_interval = TOUCH_INTERVAL

    private

    # Touches the jobs every touch_interval until something is pushed on
    # +finished+. A beat can come very late, since the sqlite3 gem holds the GVL
    # for a whole statement: the heartbeat doesn't run until it's over, and past
    # the jobs' TTR tuber has taken them back. That showed nowhere but in
    # tuber's own stats, so a late beat is reported.
    def beat_until(finished, last)
      loop do
        done = finished.pop(timeout: touch_interval)
        # Timed from touch to touch, as tuber sees it. A statement can start
        # while this one waits for its reply, and that wait counts too.
        beat = monotonic
        quiet = beat - last
        held = touch_held unless done
        report_late_beat(quiet, held) if quiet > touch_interval * LATE_BEATS
        break if done

        last = beat
      end
    end

    # +held+ is how many jobs tuber says this consumer still has, nil if it
    # wasn't asked (the batch is over) or couldn't answer.
    def report_late_beat(quiet, held)
      SelfLog.warn("[#{self.class.name}] no heartbeat for #{quiet.round}s on #{@tube}: " \
        "something held the process, most likely long SQLite statements" \
        "#{". Tuber says it holds no jobs now" if held == 0}",
        consumer: self.class.name, tube: @tube, quiet_s: quiet.round(1), jobs_held: held)
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Returns how many jobs tuber says this consumer still holds, nil if it
    # couldn't be asked.
    def touch_held
      @client.jobs.touch_all
    rescue
      # A dropped connection: the run loop reconnects once the batch is done,
      # and its jobs go back to the tube after their TTR, as they would have.
      # process_batch owns what happens to the jobs; a failed touch is only
      # ever a lost cause, never a new problem.
      nil
    end

    # The database this consumer writes, whose page cache it grows during a
    # backlog (see CacheBoost). nil leaves every cache at its configured size.
    def cache_record = nil

    # Must run on the consumer's own thread. Lease, don't borrow: unleased, each
    # query checks out whichever pooled connection is free and hands it back, so
    # a cache size set on one would wander off to another thread, and this
    # consumer's writes would land on connections that never got it.
    def start_cache_boost
      return unless cache_record

      @cache_boost = CacheBoost.new(name: self.class.name,
        connection: cache_record.connection_pool.lease_connection)
    rescue => e
      log_exception("[#{self.class.name}] cache boost unavailable", e)
      @cache_boost = nil
    end

    # Try to connect and WATCH the tube, retrying every CONNECT_RETRY_INTERVAL
    # until it succeeds or @stop is set. Returns true once watching, false if
    # asked to shut down before tuber ever became reachable.
    def connect_with_retry
      attempt = 0
      until @stop
        begin
          @client = new_client
          @client.tubes.watch!(@tube)
          Rails.logger.info "[#{self.class.name}] watching #{@tube}"
          after_connect
          return true
        rescue => e
          attempt += 1
          Rails.logger.warn(
            "[#{self.class.name}] waiting for tuber (attempt #{attempt}): #{e.class}: #{e.message}"
          )
          interruptible_sleep(CONNECT_RETRY_INTERVAL)
        end
      end
      false
    end

    # Overridable. The client's session keeps its jobs over a dropped connection
    # or a tuber restart.
    def new_client = Tuber.consumer_client

    # Override. Runs after every (re)connect, so after every tuber restart.
    # Must not raise: the consumer is already watching its tube.
    def after_connect = nil

    def reconnect
      close_client
      connect_with_retry
    end

    def close_client
      @client&.close
    rescue
      # A dead socket can raise on close; we only care that it's released.
    ensure
      @client = nil
    end

    # Sleep in one-second slices so a SIGTERM (which sets @stop) breaks the wait
    # promptly instead of blocking a full interval.
    def interruptible_sleep(seconds)
      remaining = seconds
      while remaining > 0 && !@stop
        sleep 1
        remaining -= 1
      end
    end

    def reserve_batch
      # One blocking call: long-poll up to RESERVE_TIMEOUT for the first job,
      # then drain every sibling that's ready up to @batch_size. When the tube
      # stays empty the server parks the waiter and returns an empty
      # RESERVED_BATCH (not TIMED_OUT), so we get [] back and the loop wakes
      # to honour @stop.
      @client.tubes.reserve_batch(@batch_size, RESERVE_TIMEOUT)
    end

    # Override.
    def process_batch(jobs)
      raise NotImplementedError
    end

    # Helpers shared by all subclasses.

    # Runs a `{ "class": ..., "args": [...] }` body. One that names its
    # config/schedule.yml entry is recorded as run first, so the settings page
    # and /_health can tell whether anything is running the schedule — tuber or
    # bin/scheduler, it's the same body either way.
    def dispatch(body)
      ScheduleRun.record!(body["schedule"]) if body["schedule"]
      body["class"].constantize.new.perform(*(body["args"] || []))
    end

    # Settles a processed batch, given [job, :ok] or [job, :retry, error] for
    # each: one delete-batch for the jobs that are done, then a release or a
    # bury for each one to retry.
    def finalize(outcomes)
      done, failed = outcomes.partition { |_job, outcome| outcome == :ok }
      delete_all(done.map(&:first))
      failed.each { |job, outcome, error| safe_finalize(job, outcome, error) }
    end

    # One delete-batch (tuber 0.2.4+) where a delete per job cost a round trip
    # each, a hundred for a full batch; the gem splits a call longer than the
    # server's max-delete-batch. A job that's already gone, its TTR run out
    # while the batch worked, comes back counted as not found rather than
    # raised, and is left alone as before. A dropped connection
    # raises to the run loop, which reconnects; the jobs not deleted come
    # back after their TTR, as they did when a single delete failed.
    def delete_all(jobs)
      @client.connection.delete_batch(jobs.map(&:id)) unless jobs.empty?
    end

    def safe_finalize(job, outcome, error = nil)
      case outcome
      when :ok then job.delete
      when :retry then bury_or_release(job, error)
      end
    rescue ::Tuber::NotFoundError
      # Already gone server-side — nothing to do.
    end

    # +error+ is what the job failed with. Tuber (0.31+) keeps its class as the
    # bury's reason; the gem buries without one on an older tuber.
    def bury_or_release(job, error = nil)
      releases = begin
        # From tuber 0.20 a job comes with its stats (the gem asks with
        # reserve-meta), so this needs no stats-job. From an older tuber
        # reserve_stats is nil, and it asks.
        (job.reserve_stats || job.stats).releases.to_i
      rescue
        0
      end
      if releases >= MAX_RETRIES
        job.bury(reason: error)
        report_bury(job, releases, error)
      else
        job.release(delay: RETRY_DELAY)
      end
    end

    # A bury is data loss with a receipt nobody reads: the sender already got
    # its 200, nothing will redeliver, the body sits on the tube until someone
    # kicks it — and on the maintenance tube it keeps holding its idempotency
    # key, so the *next* run of that job is suppressed too (see
    # Ingest::Scheduler). The old one-line log said only that it happened, with
    # nothing to find the body by, so report it the way the ingest path already
    # reports an undeliverable payload: one fingerprint-stable Issue per tube,
    # plus the ids that let you go and peek at what was dropped.
    #
    # Reported after the bury, and rescued, so a reporting failure can never
    # cost us the bury itself or take down the consumer loop.
    def report_bury(job, releases, error = nil)
      ident = job_identity(job)
      Rails.logger.error(
        "[#{self.class.name}] buried job after #{releases} retries " \
        "tube=#{@tube} job_id=#{job.id} bytes=#{job.body.bytesize}#{" error=#{error.class}" if error}" +
        ident.map { |k, v| " #{k}=#{v}" }.join
      )

      Sentry.capture_message(
        "Ingest job buried after #{releases} retries on #{@tube}",
        level: :error,
        fingerprint: ["ingest", "job_buried", @tube],
        extra: {tube: @tube, consumer: self.class.name, releases: releases,
                job_id: job.id, job_bytes: job.body.bytesize, error_class: error&.class&.name}.compact.merge(ident)
      )
    rescue => e
      Rails.logger.error "[#{self.class.name}] failed to report buried job: #{e.class}: #{e.message}"
    end

    # What the buried body can be found by. Every producer puts a JSON object,
    # and between them these keys cover every tube, so one generic probe beats
    # threading an identity down through seven consumers.
    def job_identity(job)
      body = JSON.parse(job.body)
      body.is_a?(Hash) ? body.slice(*IDENTITY_KEYS).compact.symbolize_keys : {}
    rescue
      # Unparsable is itself worth knowing — that's a poison pill, not a lock.
      {body: "unparsable"}
    end

    def log_exception(prefix, e)
      Rails.logger.error "#{prefix}: #{e.class}: #{e.message}"
      Rails.logger.error e.backtrace.first(10).join("\n")
    end

    def project_for(id)
      @project_cache ||= {}
      @project_cache[id] ||= Project.find_by(id: id)
    end
  end
end
