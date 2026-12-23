# frozen_string_literal: true

module Logs
  # Shortens long text from the middle, keeping both ends. What a log line is
  # about is at its start, and a SQL statement's sqlcommenter comment (the
  # controller, the job, the traceparent) is at its end.
  module Shorten
    # Longest message ingest stores, in characters. Postgres logs a slow query
    # with its whole statement, so one IN list of 30,000 ids is a 470 KB line,
    # stored twice (the body column and the payload) and indexed for search. On
    # Booko's instance 0.05% of log lines were past this, and they held three
    # quarters of all message text.
    MAX_BODY_CHARS = 16_384

    # Kept free for the note, so that the result is never longer than `max` and
    # shortening it again to the same length changes nothing.
    NOTE_CHARS = 48

    module_function

    def middle(text, max)
      return text if text.nil? || text.length <= max

      tail = max / 4
      head = max - tail - NOTE_CHARS
      "#{text[0, head]} … [#{text.length - head - tail} characters left out] … #{text[-tail, tail]}"
    end

    # `middle` on every string inside a JSON value: an OTLP body is an object
    # around its text, and can be a nested one.
    def strings(value, max)
      case value
      when String then middle(value, max)
      when Hash then value.transform_values { strings(it, max) }
      when Array then value.map { strings(it, max) }
      else value
      end
    end
  end
end
