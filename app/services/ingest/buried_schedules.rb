# frozen_string_literal: true

module Ingest
  # The config/schedule.yml entries that have stopped because a run of theirs is
  # buried. A buried job keeps its idp: key, so tuber drops every later run of
  # that entry until somebody kicks or deletes it, and the tube looks idle
  # meanwhile. Splat buries a job that failed too often, and tuber (0.24+) one
  # it lost too often: a worker killed partway, or quiet for longer than the
  # job's TTR. Nothing of Splat's is running when tuber does it, so it has to be
  # looked for.
  #
  # .find is what /_health and the settings page read. .report is the alert,
  # once a minute from Monitors::EvaluateJob.
  module BuriedSchedules
    # +reason+ is why it was buried: the class of the error it failed with, or
    # tuber's own "timeout" or "disconnect". nil on a tuber before 0.31, which
    # doesn't keep one. +skipped+ is how many runs in a row have been dropped.
    # +job_id+ and +buried_at+ are nil on a tuber before 0.23 (see .from_streak).
    Stuck = Data.define(:entry, :job_id, :reason, :buried_at, :skipped) do
      def why
        case reason
        when nil then nil
        when "timeout" then "lost too often: its worker went quiet for longer than its TTR"
        when "disconnect" then "lost too often: its worker was killed or cut off"
        else "failed with #{reason}"
        end
      end
    end

    class << self
      # @return [Array<Stuck>, nil] in config/schedule.yml order; nil if tuber
      #   couldn't be asked, which isn't the same as nothing being stuck
      def find
        Tuber.with_producer do |conn|
          Schedule.entries.select(&:idp).filter_map { |entry| stuck(conn, entry) }
        end
      rescue => e
        Rails.logger.warn "[BuriedSchedules] couldn't ask tuber: #{e.class}: #{e.message}"
        nil
      end

      # Reports each stuck entry to Splat's own Splat (SENTRY_DSN) when it's
      # first seen, and again for every run it then loses: the issue's count is
      # the runs lost, and one resolved while the job is still buried reopens.
      # What's been reported is kept in memory, so a restarted worker says it
      # once more.
      #
      # Never raises: the check-in sweep it runs after matters more.
      def report
        stuck = find or return

        before = @reported || {}
        @reported = stuck.to_h { |s| [s.entry.name, [s.job_id, s.skipped]] }
        stuck.each { |s| alert(s) unless before[s.entry.name] == @reported[s.entry.name] }
      rescue => e
        Rails.logger.error "[BuriedSchedules] couldn't report: #{e.class}: #{e.message}"
      end

      # For tests: forget what's been reported.
      def reset! = @reported = nil

      private

      def stuck(conn, entry)
        held = conn.tubes[entry.tube].stats_idp(entry.idp)
        return unless held&.state == "buried"

        job = conn.jobs.find(held.id) or return
        stats = job.stats
        Stuck.new(entry:, job_id: held.id, reason: stats.bury_reason.presence,
          buried_at: stats.buried_at, skipped: skipped(conn, entry))
      rescue ::Tuber::UnknownCommandError
        from_streak(conn, entry)
      rescue ::Tuber::NotFoundError
        nil # kicked or deleted since stats_idp answered
      end

      # Tuber before 0.23 can't say what a key names, so there an entry shows as
      # stuck from the first run it loses, not from when its job was buried.
      def from_streak(conn, entry)
        count = skipped(conn, entry)
        Stuck.new(entry:, job_id: nil, reason: nil, buried_at: nil, skipped: count) if count.positive?
      end

      # 0 on a tuber before 0.16, which has no schedules; bin/scheduler reports
      # the runs it loses there itself (Scheduler#report_put).
      def skipped(conn, entry)
        conn.schedules.stats(Schedule::OWNER, entry.name)&.buried_streak.to_i
      rescue ::Tuber::UnknownCommandError
        0
      end

      # The fingerprint is Scheduler#report_put's, so whichever of the two
      # notices, it's one issue.
      def alert(stuck)
        entry = stuck.entry
        message = "Scheduled job #{entry.name} is not running: an earlier run is buried on #{entry.tube}"
        message += " (#{stuck.why})" if stuck.why

        Rails.logger.error "[BuriedSchedules] #{message}. job_id=#{stuck.job_id || "?"} " \
          "skipped=#{stuck.skipped}. Kick it to run it again, or delete it"
        Sentry.capture_message(
          message,
          level: :error,
          fingerprint: ["scheduler", "suppressed_by_buried", entry.name],
          extra: {entry: entry.name, tube: entry.tube, buried_job_id: stuck.job_id, reason: stuck.reason,
                  buried_at: stuck.buried_at&.utc&.iso8601, runs_skipped: stuck.skipped}
        )
      end
    end
  end
end
