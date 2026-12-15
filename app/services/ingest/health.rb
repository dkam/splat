# frozen_string_literal: true

module Ingest
  # Tracks whether the local ingest enqueue path is healthy, so THIS instance's
  # web UI can show an "ingestion degraded" warning when Splat can't hand a job
  # to tuber — whether the job was rejected (too big) or tuber was unreachable.
  #
  # The upstream Sentry self-report (see EnvelopeProcessor) tells *another*
  # Splat/Sentry; this tells the operator looking at *this* one. State lives in
  # Solid Cache (SQLite-backed) so a failure recorded in a web process is
  # visible to every process, and it self-expires: WINDOW after the last
  # failure the warning clears on its own.
  module Health
    KEY = "ingest_enqueue_health"
    WINDOW = 10.minutes
    REFUSED_REPORT_KEY = "ingest_refused_report"

    class << self
      # Called from the ingest path when a put fails. kind: "event" /
      # "transaction" / "log"; reason: a short human string for the header.
      def record_failure(kind:, reason:)
        prior = Rails.cache.read(KEY)
        Rails.cache.write(
          KEY,
          {
            count: (prior && prior[:count]).to_i + 1,
            kind: kind,
            reason: reason,
            at: Time.current
          },
          expires_in: WINDOW
        )
      rescue => e
        # Health tracking must never break ingestion.
        Rails.logger.warn("Ingest::Health.record_failure failed: #{e.class}: #{e.message}")
      end

      # Tuber is up but taking no jobs (Tuber::REFUSAL_ERRORS), so this one is
      # lost unless its sender tries again. Warns in the web UI, and reports
      # upstream at most once a minute, as every job is refused while it lasts.
      def tuber_refused(error, kind:, project:)
        record_failure(kind: kind, reason: "Tuber refused it: #{error.status}")
        Rails.logger.warn "[Ingest] #{kind} for project #{project.slug} refused by tuber: #{error.status}"
        return unless Rails.cache.write(REFUSED_REPORT_KEY, true, expires_in: 60, unless_exist: true)

        Sentry.capture_message(
          "Ingest refused by tuber: #{error.status}",
          level: :error,
          fingerprint: ["ingest", "tuber_refused", error.status],
          extra: {kind: kind, project: project.slug}
        )
      rescue => e
        # As above: reporting must never break ingestion.
        Rails.logger.warn("Ingest::Health.tuber_refused failed: #{e.class}: #{e.message}")
      end

      # The last failure record within WINDOW (count/kind/reason/at), or nil when
      # healthy.
      def status
        Rails.cache.read(KEY)
      rescue
        nil
      end

      def degraded?
        status.present?
      end
    end
  end
end
