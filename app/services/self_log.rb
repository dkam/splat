# frozen_string_literal: true

# A line about Splat's own running that's worth finding later: in the container
# log, and as a structured log in Splat's own Splat (SENTRY_DSN), where its
# attributes can be searched. A plain Rails.logger line gets there only at error
# and above (config/initializers/sentry.rb).
#
# Each is sent before the call returns, where the SDK would send it within five
# seconds, from a thread of its own. The sqlite3 gem holds the GVL for a whole
# statement, so once a maintenance job is into a long one that thread doesn't
# run either, and the last line before a job went quiet is the one that says
# where it is. Waiting for that can take a few seconds when the other Splat
# doesn't answer, so this is for a few lines a job, not one a row or a request.
#
# A failure in here never reaches the caller.
module SelfLog
  class << self
    def info(message, **attributes) = write(:info, message, attributes)

    def warn(message, **attributes) = write(:warn, message, attributes)

    private

    def write(level, message, attributes)
      Rails.logger.public_send(level, message)
      return unless defined?(Sentry) && Sentry.initialized?

      Sentry.logger.public_send(level, message, **attributes.compact)
      Sentry.get_current_client.flush
    rescue => e
      Rails.logger.warn "[SelfLog] couldn't send a log: #{e.class}: #{e.message}"
    end
  end
end
