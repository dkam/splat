# frozen_string_literal: true

module Ingest
  # What one maintenance job did, to Splat's own Splat (SelfLog): that it
  # started, and whether tuber has had it back before; each SQL statement slow
  # enough to stop the worker's heartbeat; and how long it ran, or what stopped
  # it. These jobs run for hours at night on one worker, and the only trace used
  # to be the container log.
  class JobReport
    # A statement this long has held up at least one heartbeat.
    SLOW_STATEMENT = TubeConsumer::TOUCH_INTERVAL
    # Most statements reported for one job, so that a pass with thousands of
    # slow ones doesn't log each. The last line has how many there were.
    MAX_STATEMENTS = 20
    SQL_CHARS = 300

    # @param job [Tuber::Job]
    # @param body [Hash] its parsed body
    def self.run(job, body, **options, &work) = new(job, body, **options).run(&work)

    def initialize(job, body, slow_statement: SLOW_STATEMENT)
      @name = body["schedule"] || body["class"]
      @facts = {job: @name, job_class: body["class"], job_id: job.try(:id)}
      @stats = job.try(:reserve_stats)
      @slow_statement = slow_statement
      @thread = Thread.current
      @slow = 0
      @sql_s = 0.0
      @longest = 0.0
    end

    def run(&work)
      @started = monotonic
      say_started
      result = ActiveSupport::Notifications.subscribed(method(:statement), "sql.active_record", monotonic: true, &work)
      SelfLog.info("[#{@name}] finished in #{elapsed}s#{slow_summary}", **@facts, **totals)
      result
    rescue => e
      SelfLog.warn("[#{@name}] failed after #{elapsed}s: #{e.class}: #{e.message.to_s.truncate(SQL_CHARS)}#{slow_summary}",
        **@facts, **totals, error_class: e.class.name)
      raise
    end

    private

    # An attempt after the first, or a loss, means an earlier run of this same
    # job was cut short, or overran its TTR. Tuber buries it at 5 in a row.
    def say_started
      attempt = @stats && @stats["reserves"]
      lost = @stats && @stats["loss_streak"]
      again = " (attempt #{attempt}, lost #{lost} in a row)" if attempt.to_i > 1 || lost.to_i > 0
      SelfLog.info("[#{@name}] started#{again}", **@facts, attempt: attempt, loss_streak: lost)
    end

    # The subscription covers the whole process; this job is on one thread.
    def statement(_name, start, finish, _id, payload)
      return unless Thread.current == @thread

      seconds = finish - start
      @sql_s += seconds
      @longest = seconds if seconds > @longest
      return if seconds < @slow_statement

      @slow += 1
      return if @slow > MAX_STATEMENTS

      sql = payload[:sql].to_s.squish.truncate(SQL_CHARS)
      SelfLog.warn("[#{@name}] one statement took #{seconds.round(1)}s: #{sql}",
        **@facts, duration_s: seconds.round(1), elapsed_s: elapsed, sql: sql)
    rescue => e
      # Raised, it would come out of the job's own query.
      Rails.logger.warn "[#{self.class.name}] couldn't report a statement: #{e.class}: #{e.message}"
    end

    def slow_summary = (", #{@slow} slow statement(s), the longest #{@longest.round(1)}s" if @slow > 0)

    def totals
      {duration_s: elapsed, sql_s: @sql_s.round(1), longest_statement_s: @longest.round(1), slow_statements: @slow}
    end

    def elapsed = (monotonic - @started).round(1)

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
