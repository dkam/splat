require "test_helper"

class SentryProtocol::EnvelopeProcessorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  def setup
    @project = Project.create!(name: "Test Project", slug: "test", public_key: "test-key")
  end

  test "processes valid envelope with event" do
    envelope_body = build_envelope(
      event_id: "abc123",
      sent_at: "2025-10-18T08:00:00Z",
      items: [
        {
          type: "event",
          payload: {"message" => "Test error", "platform" => "ruby"}
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "processes envelope with event_id only in payload" do
    envelope_body = build_envelope_with_empty_headers(
      items: [
        {
          type: "event",
          payload: {
            "event_id" => "payload123",
            "message" => "Test error",
            "platform" => "ruby"
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "processes envelope with event_id only in envelope headers" do
    envelope_body = build_envelope(
      event_id: "header123",
      sent_at: "2025-10-18T08:00:00Z",
      items: [
        {
          type: "event",
          payload: {
            "message" => "Test error",
            "platform" => "ruby"
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "processes envelope with event_id in both payload and headers (prefers payload)" do
    envelope_body = build_envelope(
      event_id: "header123",
      sent_at: "2025-10-18T08:00:00Z",
      items: [
        {
          type: "event",
          payload: {
            "event_id" => "payload456",
            "message" => "Test error",
            "platform" => "ruby"
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "rejects envelope without event_id in either payload or headers" do
    envelope_body = build_envelope_with_empty_headers(
      items: [
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    # Should still process but log error - the item will be skipped
    assert processor.process
  end

  test "skips release-health sessions without queuing anything" do
    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(sessions_envelope, @project).process
    end

    assert_empty put_calls
  end

  # The regression: sessions carry no event_id, so before IGNORED_ITEM_TYPES they
  # fell through to the event_id guard and were reported as malformed. Once those
  # errors started reaching Sentry they were ~31k log records a day.
  test "does not log an error for release-health sessions" do
    logged = capture_error_logs do
      SentryProtocol::EnvelopeProcessor.new(sessions_envelope, @project).process
    end

    assert_empty logged, "expected no error logs, got: #{logged.inspect}"
  end

  # The guard still has to fire for an item type Splat does ingest.
  test "still logs an error for an event with no event_id" do
    envelope = build_envelope_with_empty_headers(
      items: [{type: "event", payload: {"message" => "Test"}}]
    )

    logged = capture_error_logs do
      SentryProtocol::EnvelopeProcessor.new(envelope, @project).process
    end

    assert_equal 1, logged.size
    assert_match(/Missing event_id/, logged.first)
  end

  test "rejects envelope with no items" do
    envelope_body = '{"event_id":"abc123","sent_at":"2025-10-18T08:00:00Z"}'

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  test "rejects envelope with empty body" do
    processor = SentryProtocol::EnvelopeProcessor.new("", @project)
    assert_not processor.process
  end

  test "rejects item without type" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {payload: {"message" => "Test"}} # Missing type
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  test "rejects item without payload" do
    envelope_body = <<~ENVELOPE
      {"event_id":"abc123","sent_at":"2025-10-18T08:00:00Z"}
      {"type":"event"}
    ENVELOPE

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  test "rejects a header that is JSON but not an object as an invalid envelope" do
    item_header = "{\"event_id\":\"abc123\"}\n[]\n{\"message\":\"Test\"}\n"
    envelope_header = "[]\n{\"type\":\"event\"}\n{\"message\":\"Test\"}\n"

    [item_header, envelope_header].each do |body|
      logged = capture_error_logs { assert_not SentryProtocol::EnvelopeProcessor.new(body, @project).process }
      assert_match(/\AInvalid envelope: .*not an object/, logged.first)
    end
  end

  test "accepts envelope with valid sent_at timestamp" do
    envelope_body = build_envelope(
      event_id: "abc123",
      sent_at: "2025-10-18T08:00:00Z",
      items: [
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "rejects envelope with invalid sent_at timestamp" do
    envelope_body = <<~ENVELOPE
      {"event_id":"abc123","sent_at":"not-a-timestamp"}
      {"type":"event"}
      {"message":"Test"}
    ENVELOPE

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  test "processes multiple items in envelope" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {type: "event", payload: {"message" => "Error 1"}},
        {type: "event", payload: {"message" => "Error 2"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips unknown item types without failing" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {type: "unknown_type", payload: {"data" => "something"}},
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "handles malformed JSON gracefully" do
    envelope_body = "not valid json at all"

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  # json 3 rejects a repeated key unless told otherwise. SDKs aren't ours to
  # fix, so the last value wins, as it did on json 2.
  test "accepts a repeated key in a header or a payload, keeping the last value" do
    payload = %({"message":"first","message":"second","level":"error"})
    body = %({"event_id":"#{EVENT_ID}","event_id":"#{EVENT_ID}"}\n) +
      %({"type":"event","length":#{payload.bytesize}}\n#{payload}\n)

    queued = queued_events(body)

    assert_equal 1, queued.size
    assert_equal "second", queued.first["message"]
  end

  test "processes transaction items" do
    envelope_body = build_envelope(
      event_id: "txn123",
      items: [
        {
          type: "transaction",
          payload: {
            "transaction" => "GET /users",
            "start_timestamp" => 1729238400.0,
            "timestamp" => 1729238401.5
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips housekeeping transactions (SolidCable, ActiveStorage)" do
    %w[SolidCable::TrimJob ActiveStorage::AnalyzeJob].each do |name|
      envelope_body = build_envelope(
        event_id: "txn-#{name}",
        items: [
          {
            type: "transaction",
            payload: {
              "transaction" => name,
              "start_timestamp" => 1729238400.0,
              "timestamp" => 1729238401.5
            }
          }
        ]
      )

      put_calls = []
      with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
        processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
        assert processor.process
      end
      assert_equal [], put_calls.select { |args, _| args.first == Ingest::Tuber::TRANSACTIONS_TUBE }
    end
  end

  test "queues a log item to the logs tube" do
    Setting.instance.update!(store_logs: true) # logs default off; opt in for this test
    envelope_body = build_envelope(
      items: [
        {
          type: "log",
          payload: {"items" => [{"level" => "info", "body" => "hello", "timestamp" => 1729238400.0}]}
        }
      ]
    )

    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(envelope_body, @project).process
    end

    logs_puts = put_calls.select { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
    assert_equal 1, logs_puts.size
    assert_equal "sentry", logs_puts.first[0][1][:format]
  end

  test "drops log items when store_logs is disabled" do
    Setting.instance.update!(store_logs: false)
    envelope_body = build_envelope(
      items: [{type: "log", payload: {"items" => [{"level" => "info", "body" => "x"}]}}]
    )

    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(envelope_body, @project).process
    end

    assert_equal [], put_calls.select { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
  ensure
    Setting.instance.update!(store_logs: true)
  end

  test "drops event items when store_events is disabled" do
    Setting.instance.update!(store_events: false)
    envelope_body = build_envelope(
      event_id: "evt-disabled",
      items: [{type: "event", payload: {"message" => "x", "platform" => "ruby"}}]
    )

    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(envelope_body, @project).process
    end

    assert_equal [], put_calls.select { |args, _| args.first == Ingest::Tuber::EVENTS_TUBE }
  ensure
    Setting.instance.update!(store_events: true)
  end

  test "queues a check_in item to the checkins tube" do
    envelope_body = build_envelope(
      event_id: "83a7c03ed0a04e1b97e2e3b18d38f244",
      items: [
        {
          type: "check_in",
          payload: {
            "check_in_id" => "83a7c03ed0a04e1b97e2e3b18d38f244",
            "monitor_slug" => "meili-flush",
            "status" => "ok",
            "monitor_config" => {"schedule" => {"type" => "interval", "value" => 1, "unit" => "minute"}}
          }
        }
      ]
    )

    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(envelope_body, @project).process
    end

    checkin_puts = put_calls.select { |args, _| args.first == Ingest::Tuber::CHECKINS_TUBE }
    assert_equal 1, checkin_puts.size
    assert_equal "meili-flush", checkin_puts.first[0][1][:payload]["monitor_slug"]
    assert_equal @project.id, checkin_puts.first[0][1][:project_id]
  end

  test "drops check_in items without a monitor_slug" do
    envelope_body = build_envelope(
      items: [{type: "check_in", payload: {"status" => "ok"}}]
    )

    put_calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { put_calls << [args, kw] }) do
      assert SentryProtocol::EnvelopeProcessor.new(envelope_body, @project).process
    end

    assert_equal [], put_calls
  end

  test "processes transaction with event_id only in payload" do
    envelope_body = build_envelope_with_empty_headers(
      items: [
        {
          type: "transaction",
          payload: {
            "event_id" => "txn456",
            "transaction" => "GET /users",
            "start_timestamp" => 1729238400.0,
            "timestamp" => 1729238401.5
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips attachment items" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {type: "attachment", payload: "binary data here"},
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips session items" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {type: "session", payload: {"session_id" => "xyz"}},
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  # Edge cases from GlitchTip

  test "handles item with explicit length field" do
    payload_dict = {
      "event_id" => "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3",
      "timestamp" => "2025-10-18T13:01:00Z",
      "platform" => "ruby",
      "message" => "Event with explicit length"
    }

    payload_json = payload_dict.to_json
    payload_length = payload_json.bytesize

    envelope_header = {"event_id" => payload_dict["event_id"]}
    item_header = {
      "type" => "event",
      "length" => payload_length
    }

    envelope_body = [
      envelope_header.to_json,
      item_header.to_json,
      payload_json
    ].join("\n")

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips attachment with binary data using length field" do
    envelope_header = {"event_id" => "abc123"}

    # Binary attachment that should be skipped
    attachment_payload = "This is some log content.\nEnd."
    attachment_header = {
      "type" => "attachment",
      "length" => attachment_payload.bytesize,
      "filename" => "debug.log",
      "content_type" => "text/plain"
    }

    # Valid event that should be processed
    event_payload = {
      "event_id" => "f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6",
      "timestamp" => "2025-10-18T13:09:01Z",
      "platform" => "ruby",
      "message" => "Processing after ignored attachment"
    }

    envelope_body = [
      envelope_header.to_json,
      attachment_header.to_json,
      attachment_payload,
      {"type" => "event", "length" => event_payload.to_json.bytesize}.to_json,
      event_payload.to_json
    ].join("\n")

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "skips log items with length field" do
    envelope_header = {"event_id" => "abc123"}

    # Log item to skip
    log_payload = {"msg" => "some log content"}.to_json
    log_header = {
      "type" => "log",
      "length" => log_payload.bytesize
    }

    # Valid event
    event_payload = {
      "event_id" => "abcdabcdabcdabcdabcdabcdabcdabcd",
      "timestamp" => "2025-10-18T13:09:01Z",
      "platform" => "ruby",
      "message" => "Logged event"
    }

    envelope_body = [
      envelope_header.to_json,
      log_header.to_json,
      log_payload,
      {"type" => "event", "length" => event_payload.to_json.bytesize}.to_json,
      event_payload.to_json
    ].join("\n")

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "processes envelope with mixed items: some with event_id, some without" do
    event_payload = {
      "event_id" => "valid123",
      "message" => "Valid event",
      "platform" => "ruby"
    }
    event_json = event_payload.to_json

    transaction_payload = {
      "event_id" => "txn456",
      "transaction" => "GET /api/test",
      "timestamp" => "2025-10-18T13:09:01Z"
    }
    transaction_json = transaction_payload.to_json

    envelope_body = [
      "{}",  # Empty headers
      '{"type":"event","length":' + event_json.bytesize.to_s + "}",
      event_json,
      '{"type":"event"}',
      '{"message":"Invalid event - no event_id","platform":"ruby"}',
      '{"type":"transaction","length":' + transaction_json.bytesize.to_s + "}",
      transaction_json
    ].join("\n")

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "handles long message without truncation" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {
          type: "event",
          payload: {
            "message" => "a" * 9000,
            "platform" => "ruby",
            "timestamp" => "2025-10-18T08:00:00Z"
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "handles envelope without sent_at field" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {type: "event", payload: {"message" => "Test"}}
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert processor.process
  end

  test "strips null bytes from payload" do
    envelope_body = build_envelope(
      event_id: "abc123",
      items: [
        {
          type: "event",
          payload: {
            "message" => "Test\u0000message",
            "tags" => {"\u0000bad_key" => "value"},
            "platform" => "ruby",
            "timestamp" => "2025-10-18T08:00:00Z"
          }
        }
      ]
    )

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    # Should process successfully - null bytes will be handled by Event model
    assert processor.process
  end

  test "handles invalid length field gracefully" do
    envelope_body = <<~ENVELOPE
      {"event_id":"abc123"}
      {"type":"event","length":"not-a-number"}
      {"message":"Test"}
    ENVELOPE

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  test "handles negative length field" do
    envelope_body = <<~ENVELOPE
      {"event_id":"abc123"}
      {"type":"event","length":-1}
      {"message":"Test"}
    ENVELOPE

    processor = SentryProtocol::EnvelopeProcessor.new(envelope_body, @project)
    assert_not processor.process
  end

  # ---- The wire format: a payload with a `length` is exactly that many bytes.
  # Tests marked (spec) use docs/reference/envelopes.md's own examples.

  test "an event survives a text attachment with a JSON-looking line in it" do
    log = "a long first line of a text log attachment\nshort\n{\"k\":1}\nend"
    body = envelope_header + event_item("hello") +
      %({"type":"attachment","length":#{log.bytesize},"filename":"app.log"}\n) + log + "\n"

    assert_equal ["hello"], queued_events(body).map { it["message"] }
  end

  test "a length-prefixed payload is read whole, newlines and all" do
    payload = JSON.pretty_generate({"message" => "pretty printed, so it spans lines", "level" => "error"})
    body = envelope_header + %({"type":"event","length":#{payload.bytesize}}\n) + payload + "\n"

    assert_equal ["pretty printed, so it spans lines"], queued_events(body).map { it["message"] }
  end

  test "an attachment with a Windows newline, then an event (spec)" do
    body = envelope_header +
      %({"type":"attachment","length":10,"content_type":"text/plain","filename":"hello.txt"}\n) +
      "\xef\xbb\xbfHello\r\n\n" +
      %({"type":"event","length":41,"content_type":"application/json","filename":"application.log"}\n) +
      %({"message":"hello world","level":"error"}\n)

    assert_equal ["hello world"], queued_events(body).map { it["message"] }
  end

  test "zero-length items are empty, not malformed (spec)" do
    body = envelope_header + event_item("hello") +
      %({"type":"attachment","length":0}\n\n{"type":"attachment","length":0}\n)

    assert_equal ["hello"], queued_events(body).map { it["message"] }
  end

  test "a payload running past its length is malformed (spec)" do
    body = envelope_header + %({"type":"event","length":10}\n{"message":"hello world"}\n)

    assert_equal [], queued_events(body)
    assert_not SentryProtocol::EnvelopeProcessor.new(body, @project).process
  end

  test "a payload cut short of its length is malformed (spec)" do
    body = envelope_header + %({"type":"event","length":100}\n{"message":"hello world"}\n)

    assert_equal [], queued_events(body)
    assert_not SentryProtocol::EnvelopeProcessor.new(body, @project).process
  end

  # Queued, it fails in the consumer on every retry until tuber buries it.
  test "an event payload that isn't JSON is dropped, not queued" do
    body = envelope_header + %({"type":"event"}\nnot json at all\n)

    assert_equal [], queued_events(body)
  end

  private

  EVENT_ID = "9ec79c33ec9942ab8353589fcb2e04dc"

  def envelope_header = %({"event_id":"#{EVENT_ID}"}\n)

  def event_item(message)
    payload = %({"message":"#{message}","level":"error"})
    %({"type":"event","length":#{payload.bytesize}}\n#{payload}\n)
  end

  # The payloads processing `body` puts on the events tube.
  def queued_events(body)
    jobs = []
    with_stub(Ingest::Tuber, :put, ->(tube, job, **) { jobs << job[:payload] if tube == Ingest::Tuber::EVENTS_TUBE }) do
      SentryProtocol::EnvelopeProcessor.new(body, @project).process
    end
    jobs
  end

  # Collect only what the block logs at error level, so a test can assert on the
  # absence of an error without depending on everything else Rails logs.
  def capture_error_logs
    logged = []
    collector = Class.new do
      def initialize(sink) = @sink = sink

      def error(message = nil) = @sink << (message || yield)

      def method_missing(*, **, &) = nil

      def respond_to_missing?(*) = true
    end.new(logged)

    original = Rails.logger
    Rails.logger = collector
    begin
      yield
    ensure
      Rails.logger = original
    end
    logged
  end

  # The real shape sentry-ruby's session flusher sends: no event_id anywhere,
  # aggregate counters bucketed by minute. Splat stores no release health, but
  # the item is perfectly well-formed and must not be logged as malformed —
  # Booko's flushers produced ~21 of those errors a minute.
  def sessions_envelope
    build_envelope_with_empty_headers(
      items: [
        {
          type: "sessions",
          payload: {
            "attrs" => {"release" => "1.2.3", "environment" => "production"},
            "aggregates" => [{"started" => "2026-08-16T13:00:00Z", "exited" => 412, "errored" => 3}]
          }
        }
      ]
    )
  end

  def build_envelope(event_id: nil, sent_at: nil, items: [])
    headers = {}
    headers["event_id"] = event_id if event_id
    headers["sent_at"] = sent_at if sent_at

    lines = [headers.to_json]

    items.each do |item|
      item_headers = {}
      item_headers["type"] = item[:type] if item[:type]
      lines << item_headers.to_json

      if item[:payload]
        lines << item[:payload].to_json
      end
    end

    lines.join("\n")
  end

  def build_envelope_with_empty_headers(items: [])
    lines = ["{}"]  # Empty headers

    items.each do |item|
      item_headers = {}
      item_headers["type"] = item[:type] if item[:type]
      lines << item_headers.to_json

      if item[:payload]
        lines << item[:payload].to_json
      end
    end

    lines.join("\n")
  end
end
