require "test_helper"

class Ingest::LogConsumerTest < ActiveSupport::TestCase
  setup do
    @project = projects(:one)
    @consumer = Ingest::LogConsumer.new
  end

  test "build_row encodes payload and promotes columns" do
    rec = {
      timestamp: Time.current, level: Log.levels["error"], severity_number: 17,
      body: "kaboom", logger_name: "rails", trace_id: "t1", span_id: "s1",
      environment: "production", release: "9.9.9", server_name: "web-2",
      source: "sentry", attrs_text: "user_id 4242", payload: {"body" => "kaboom"}
    }

    row = @consumer.send(:build_row, @project, rec)

    assert_equal @project.id, row[:project_id]
    assert_equal "error", Log.levels.key(row[:level])
    assert_equal "kaboom", row[:body]
    assert_equal "t1", row[:trace_id]
    assert_equal "sentry", row[:source]
    assert_equal "user_id 4242", row[:attrs_text]
    refute_nil row[:log_id]
    refute_nil row[:payload_blob]
    assert_equal({"body" => "kaboom"}, Compression::Codec.decode_json(row[:payload_blob], db: :logs, dict_id: row[:dict_id]))
  end

  test "parse dispatches by format" do
    sentry = @consumer.send(:parse, "sentry", {"items" => [{"level" => "info", "body" => "x"}]})
    assert_equal 1, sentry.size
    assert_equal "sentry", sentry.first[:source]
  end

  test "inserting parsed records persists rows, searchable by body and attributes" do
    payload = {"items" => [
      {"timestamp" => Time.now.to_f, "level" => "info", "body" => "one", "trace_id" => "trace-x",
       "attributes" => {"order_status" => {"value" => "backordered", "type" => "string"}}},
      {"timestamp" => Time.now.to_f, "level" => "error", "body" => "two", "trace_id" => "trace-x"}
    ]}
    records = @consumer.send(:parse, "sentry", payload)
    rows = records.map { |r| @consumer.send(:build_row, @project, r) }

    assert_difference -> { Logs::Reader.count { Log.where(trace_id: "trace-x") } }, 2 do
      Logs::Writer.insert!(rows)
    end
    assert_equal ["one"], Logs::Reader.list(limit: 5) { Log.search_text("order_status:backordered") }.map(&:body)
    assert_equal ["two"], Logs::Reader.list(limit: 5) { Log.search_text("two") }.map(&:body)
  end

  # Run one job through the consumer and hand back the rows it stored.
  def consume(format, payload)
    job = Struct.new(:id, :body).new(1, JSON.generate("project_id" => @project.id, "format" => format, "payload" => payload))
    outcomes = nil
    with_stub(@consumer, :finalize, ->(o) { outcomes = o }) { @consumer.send(:process_batch, [job]) }
    assert_equal [:ok], outcomes.map { it[1] }
    Logs::Reader.list(limit: 10) { Log.where(project_id: @project.id) }
  end

  def otlp(body)
    {"resourceLogs" => [{"resource" => {"attributes" => [{"key" => "service.name", "value" => {"stringValue" => "postgresql"}}]},
                         "scopeLogs" => [{"logRecords" => [{"timeUnixNano" => (Time.now.to_f * 1e9).to_i.to_s, "severityNumber" => 9,
                                                            "body" => body}]}]}]}
  end

  # A slow query logged with 30,000 ids in its IN list (Booko, December 2026).
  test "a very long message is stored without its middle, in the column and the payload" do
    trace = "0af7651916cd43dd8448eb211c80319c"
    sql = %(duration: 1520.608 ms  statement: SELECT "products".* FROM "products" WHERE "products"."gtin" IN (#{Array.new(30_000) { |i| "'#{9_780_000_000_000 + i}'" }.join(", ")}) ) +
      "/*application='Booko',traceparent='00-#{trace}-b7ad6b7169203331-01'*/"

    log = consume("otlp", otlp("stringValue" => sql)).sole

    assert_operator log.body.length, :<=, Logs::Shorten::MAX_BODY_CHARS
    assert log.body.start_with?("duration: 1520.608 ms  statement: SELECT"), "keeps the start"
    assert log.body.end_with?("traceparent='00-#{trace}-b7ad6b7169203331-01'*/"), "keeps the comment at the end"
    assert_match(/characters left out/, log.body)
    assert_equal log.body, log.payload.dig("body", "stringValue")
    assert_equal trace, log.trace_id
  end

  test "the traceparent is found even in the part of a message that's cut" do
    trace = "0af7651916cd43dd8448eb211c80319c"
    body = ("a " * 20_000) + "/*traceparent='00-#{trace}-b7ad6b7169203331-01'*/" + (" b" * 20_000)

    log = consume("otlp", otlp("stringValue" => body)).sole

    assert_no_match(/traceparent/, log.body)
    assert_equal trace, log.trace_id
  end

  test "a long Sentry message is cut too, and its attributes are kept" do
    log = consume("sentry", {"items" => [{"timestamp" => Time.now.to_f, "level" => "info", "body" => "z" * 40_000,
                                          "attributes" => {"order_status" => {"value" => "backordered", "type" => "string"}}}]}).sole

    assert_operator log.body.length, :<=, Logs::Shorten::MAX_BODY_CHARS
    assert_equal log.body, log.payload["body"]
    assert_equal "backordered", log.payload_attributes["order_status"]
  end

  test "a message at the limit is stored whole" do
    body = "w" * Logs::Shorten::MAX_BODY_CHARS

    assert_equal body, consume("otlp", otlp("stringValue" => body)).sole.body
  end

  test "harvest_facets records distinct environment/source/service/release from the batch" do
    Facet.where(project_id: @project.id).delete_all
    Facet.reset_throttle!
    rows = [
      {environment: "production", source: "sentry", service: "booko", release: "1.12.0"},
      {environment: "staging", source: "otlp", service: "booko", release: "1.11.1"}
    ]

    @consumer.send(:harvest_facets, @project, rows)

    assert_equal %w[production staging], Facet.values_for(@project.id, :log, :environment)
    assert_equal %w[otlp sentry], Facet.values_for(@project.id, :log, :source)
    assert_equal %w[booko], Facet.values_for(@project.id, :log, :service)
    assert_equal %w[1.11.1 1.12.0], Facet.values_for(@project.id, :log, :release)
  end

  test "harvest_facets skips a blank release without dropping the other facets" do
    # Sentry SDKs only send release when the app sets one, so a nil here is
    # normal traffic rather than a broken payload.
    Facet.where(project_id: @project.id).delete_all
    Facet.reset_throttle!

    @consumer.send(:harvest_facets, @project, [{environment: "production", source: "sentry", service: "booko", release: nil}])

    assert_empty Facet.values_for(@project.id, :log, :release)
    assert_equal %w[production], Facet.values_for(@project.id, :log, :environment)
  end
end
