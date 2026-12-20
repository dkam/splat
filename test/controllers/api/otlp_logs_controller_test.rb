# frozen_string_literal: true

require "test_helper"

class Api::OtlpLogsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @project = Project.create!(name: "OTLP Project", slug: "otlp-project", public_key: "otlp-key-123")
    @payload = {
      "resourceLogs" => [
        {"resource" => {"attributes" => []},
         "scopeLogs" => [{"logRecords" => [{"severityNumber" => 9, "body" => {"stringValue" => "hi"}}]}]}
      ]
    }
  end

  def with_tuber_stub
    calls = []
    with_stub(Ingest::Tuber, :put, ->(*args, **kw) { calls << [args, kw] }) { yield calls }
  end

  test "queues OTLP logs with a valid public key" do
    Setting.instance.update!(store_logs: true) # logs default off; opt in for this test
    with_tuber_stub do |calls|
      post "/v1/logs", params: @payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
      assert_response :success

      logs_puts = calls.select { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
      assert_equal 1, logs_puts.size
      assert_equal "otlp", logs_puts.first[0][1][:format]
      assert_equal @project.id, logs_puts.first[0][1][:project_id]
    end
  end

  # json 3 rejects a repeated key unless told otherwise; collectors aren't ours
  # to fix, so the batch is queued as it was on json 2.
  test "queues a batch with a repeated key" do
    Setting.instance.update!(store_logs: true)
    body = @payload.to_json.sub('"severityNumber":9', '"severityNumber":5,"severityNumber":9')
    with_tuber_stub do |calls|
      post "/v1/logs", params: body,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
      assert_response :success

      logs_puts = calls.select { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
      assert_equal 1, logs_puts.size
    end
  end

  # sentry-rails reads request.params after every traced action, and Rails
  # can't parse a gzipped body as JSON, so the logs were queued and the
  # collector told 400. Production traces /v1/logs at 100%; pg01's collector
  # gzips.
  test "answers 200 to gzipped JSON while Sentry traces the request" do
    Setting.instance.update!(store_logs: true)
    with_sentry_tracing(Api::OtlpLogsController) do
      with_tuber_stub do |calls|
        post "/v1/logs", params: compress("gzip", @payload.to_json),
          headers: {"Content-Type" => "application/json", "Content-Encoding" => "gzip", "Authorization" => "Bearer #{@project.public_key}"}

        assert_response :success
        assert_equal 1, calls.count { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
      end
    end
  end

  test "rejects an unknown public key" do
    with_tuber_stub do |calls|
      post "/v1/logs", params: @payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer nope"}
      assert_response :unauthorized
      assert_empty calls
    end
  end

  test "rejects protobuf content type" do
    with_tuber_stub do |calls|
      post "/v1/logs", params: "binary",
        headers: {"Content-Type" => "application/x-protobuf", "Authorization" => "Bearer #{@project.public_key}"}
      assert_response :unsupported_media_type
      assert_empty calls
    end
  end

  test "splits an oversized batch into multiple queue jobs" do
    Setting.instance.update!(store_logs: true)
    big_records = 3.times.map do |i|
      {"severityNumber" => 9, "body" => {"stringValue" => "r#{i}-" + "x" * 600_000}}
    end
    payload = {
      "resourceLogs" => [
        {"resource" => {"attributes" => []}, "scopeLogs" => [{"logRecords" => big_records}]}
      ]
    }

    with_tuber_stub do |calls|
      post "/v1/logs", params: payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
      assert_response :success
      assert_equal({}, JSON.parse(response.body)["partialSuccess"])

      logs_puts = calls.select { |args, _| args.first == Ingest::Tuber::LOGS_TUBE }
      assert_operator logs_puts.size, :>, 1, "oversized batch split into multiple puts"
      total_records = logs_puts.sum { |args, _| Logs::OtlpChunker.record_count(args[1][:payload]) }
      assert_equal 3, total_records
    end
  end

  test "reports undeliverable records as rejected instead of 500ing, and alerts the operator" do
    Setting.instance.update!(store_logs: true)
    captured = []
    raiser = ->(*, **) { raise ::Tuber::JobTooBigError.new("JOB_TOO_BIG", "put") }
    with_stub(Ingest::Tuber, :put, raiser) do
      with_stub(Sentry, :capture_message, ->(msg, **kw) { captured << [msg, kw] }) do
        post "/v1/logs", params: @payload.to_json,
          headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
        assert_response :success
        partial = JSON.parse(response.body)["partialSuccess"]
        assert_equal 1, partial["rejectedLogRecords"]
        assert_match(/size limit/, partial["errorMessage"])

        # The drop is surfaced to the operator via Sentry self-monitoring with
        # a stable fingerprint (one issue, reopens on recurrence) and the fix.
        assert_equal 1, captured.size
        msg, kw = captured.first
        assert_match(/TUBER_MAX_JOB_SIZE/, msg)
        assert_equal ["otlp_logs", "job_too_big"], kw[:fingerprint]
        assert_equal 1, kw.dig(:extra, :records_dropped)
      end
    end
  end

  test "spools the batch when tuber can't be reached" do
    Setting.instance.update!(store_logs: true)
    with_stub(Ingest::Tuber, :put, ->(*, **) { raise Errno::ECONNREFUSED }) do
      post "/v1/logs", params: @payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
    end

    assert_response :success
    assert_equal 1, Ingest::Spool.stats[:jobs]
  end

  # A collector retries a 503 but drops a batch after a 500.
  test "answers 503 when tuber can't be reached and the spool is full, so the collector tries again" do
    Setting.instance.update!(store_logs: true)
    Ingest::Spool.max_bytes = 0
    with_stub(Ingest::Tuber, :put, ->(*, **) { raise Errno::ECONNREFUSED }) do
      post "/v1/logs", params: @payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
    end

    assert_response :service_unavailable
  end

  test "answers 503 without spooling when tuber is full, so the collector tries again" do
    Rails.cache.delete(Ingest::Health::REFUSED_REPORT_KEY)
    Setting.instance.update!(store_logs: true)
    reports = []
    with_stub(Sentry, :capture_message, ->(*, **kw) { reports << kw[:fingerprint] }) do
      with_stub(Ingest::Tuber, :put, ->(*, **) { raise ::Tuber::OutOfStorageError.new("OUT_OF_STORAGE", "put") }) do
        post "/v1/logs", params: @payload.to_json,
          headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
      end
    end

    assert_response :service_unavailable
    assert_equal 0, Ingest::Spool.stats[:jobs]
    assert_equal [["ingest", "tuber_refused", "OUT_OF_STORAGE"]], reports
  end

  test "answers 413 to a batch over 100 MB once decompressed" do
    Setting.instance.update!(store_logs: true)
    with_tuber_stub do |calls|
      post "/v1/logs", params: compressed_zeros("gzip", 101.megabytes),
        headers: {"Content-Type" => "application/json", "Content-Encoding" => "gzip", "Authorization" => "Bearer #{@project.public_key}"}

      assert_response :content_too_large
      assert_empty calls
    end
  end

  test "answers 413 to a body over 20 MB as sent" do
    Setting.instance.update!(store_logs: true)
    with_tuber_stub do |calls|
      post "/v1/logs", params: @payload.to_json + (" " * 20.megabytes),
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}

      assert_response :content_too_large
      assert_empty calls
    end
  end

  test "accepts but discards when logs are disabled" do
    Setting.instance.update!(store_logs: false)
    with_tuber_stub do |calls|
      post "/v1/logs", params: @payload.to_json,
        headers: {"Content-Type" => "application/json", "Authorization" => "Bearer #{@project.public_key}"}
      assert_response :success
      assert_empty calls
    end
  ensure
    Setting.instance.update!(store_logs: true)
  end
end
