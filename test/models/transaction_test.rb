require "test_helper"

class TransactionTest < ActiveSupport::TestCase
  def setup
    @project = Project.create!(name: "Test Project", slug: "test", public_key: "test-key")
  end

  test "create_from_sentry_payload! creates transaction with basic data" do
    payload = {
      "transaction" => "GET /api/users",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.250Z",
      "contexts" => {
        "trace" => {
          "op" => "http.server"
        }
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-id-1", payload, @project)

    assert_equal "txn-id-1", transaction.transaction_id
    assert_equal @project, transaction.project
    assert_equal "GET /api/users", transaction.transaction_name
    assert_equal "http.server", transaction.op
    assert_equal 250, transaction.duration # 250ms
  end

  # @sentry/node, sentry-go, sentry-java and sentry-dotnet send breadcrumbs as
  # a bare list rather than {"values": [...]} (script/sdk_envelopes).
  test "create_from_sentry_payload! takes breadcrumbs sent as a bare list" do
    payload = {
      "transaction" => "GET /api/users",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.250Z",
      "breadcrumbs" => [{"category" => "query", "message" => "SELECT 1", "timestamp" => "2025-10-18T08:00:00.100Z"}]
    }

    transaction = Transaction.create_from_sentry_payload!("txn-bare-breadcrumbs", payload, @project)

    assert_equal 250, transaction.duration
  end

  test "create_from_sentry_payload! promotes trace_id from the trace context" do
    payload = {
      "transaction" => "GET /x",
      "start_timestamp" => 1_700_000_000.0,
      "timestamp" => 1_700_000_000.1,
      "contexts" => {"trace" => {"op" => "http.server", "trace_id" => "promote-me"}}
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace", payload, @project)

    assert_equal "promote-me", transaction.trace_id
  end

  test "create_from_sentry_payload! includes HTTP context" do
    payload = {
      "transaction" => "UsersController#show",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.5,
      "request" => {
        "method" => "GET",
        "url" => "https://example.com/users/123"
      },
      "contexts" => {
        "response" => {
          "status_code" => 200
        },
        "trace" => {
          "op" => "http.server"
        }
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-http", payload, @project)

    assert_equal "GET", transaction.http_method
    assert_equal "200", transaction.http_status
    assert_equal "https://example.com/users/123", transaction.http_url
  end

  test "create_from_sentry_payload! includes measurements" do
    payload = {
      "transaction" => "ProductsController#index",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:01.500Z",
      "measurements" => {
        "db" => {"value" => 800},
        "view" => {"value" => 200},
        "custom_metric" => {"value" => 42}
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-measurements", payload, @project)

    assert_equal 1500, transaction.duration
    assert_equal 800, transaction.db_time
    assert_equal 200, transaction.view_time
    # db/view are promoted to the db_time/view_time columns and excluded from
    # the JSON; other client-sent measurements pass through untouched.
    assert_equal({"custom_metric" => {"value" => 42}}, transaction.measurements)
  end

  def timed_spans
    at = 1_760_774_400.0
    [
      {"op" => "db.sql.active_record", "start_timestamp" => at, "timestamp" => at + 0.030},
      {"op" => "template.render_template.action_view", "start_timestamp" => at + 0.040, "timestamp" => at + 0.100}
    ]
  end

  # A measurement of the client's own used to switch the span fallback off
  # altogether, so its db and view times came out blank with the spans right there.
  test "span timings still fill in when the client sends a measurement of its own" do
    payload = {
      "transaction" => "ProductsController#index",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.150Z",
      "measurements" => {"custom_metric" => {"value" => 42}},
      "spans" => timed_spans
    }

    transaction = Transaction.create_from_sentry_payload!("txn-custom-measurement", payload, @project)

    assert_equal 30, transaction.db_time
    assert_equal 60, transaction.view_time
    assert_equal({"custom_metric" => {"value" => 42}}, transaction.measurements.slice("custom_metric"))
  end

  test "a client's own db measurement wins, and the spans fill in the rest" do
    payload = {
      "transaction" => "ProductsController#index",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.150Z",
      "measurements" => {"db" => {"value" => 45}},
      "spans" => timed_spans
    }

    transaction = Transaction.create_from_sentry_payload!("txn-client-db", payload, @project)

    assert_equal 45, transaction.db_time
    assert_equal 60, transaction.view_time
  end

  test "create_from_sentry_payload! stores only query_patterns in the JSON and derives the rest" do
    breadcrumbs = 5.times.map { |i|
      {"category" => "sql.active_record",
       "data" => {"sql" => %(SELECT "users".* FROM "users" WHERE "users"."id" = #{i} LIMIT 1)}}
    } + [
      {"category" => "sql.active_record",
       "data" => {"sql" => %(SELECT "posts".* FROM "posts" WHERE "posts"."user_id" = 1)}}
    ]
    payload = {
      "transaction" => "UsersController#index",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.5,
      "breadcrumbs" => {"values" => breadcrumbs}
    }

    transaction = Transaction.create_from_sentry_payload!("txn-slim-qa", payload, @project)

    # Promoted columns carry the scalars.
    assert_equal 6, transaction[:query_count]
    assert transaction.has_n_plus_one

    # The JSON holds only the per-pattern map, one example per pattern.
    assert_equal %w[query_patterns], transaction.query_analysis.keys
    transaction.query_patterns.each_value do |data|
      assert_equal 1, data["examples"].size
    end

    # Readers derive the dropped keys from the pattern counts.
    assert_equal 2, transaction.unique_query_patterns
    assert_equal 1, transaction.potential_n_plus_one_queries.size
    assert transaction.has_n_plus_one_queries?
  end

  # ---- Compressed measurements ----

  def query_payload(name = "UsersController#index")
    breadcrumbs = 5.times.map { |i|
      {"category" => "sql.active_record",
       "data" => {"sql" => %(SELECT "users".* FROM "users" WHERE "users"."id" = #{i} LIMIT 1)}}
    }
    {"transaction" => name, "start_timestamp" => 1729238400.0, "timestamp" => 1729238400.5,
     "measurements" => {"custom_metric" => {"value" => 42}},
     "breadcrumbs" => {"values" => breadcrumbs}}
  end

  test "measurements are written as a zstd blob, not to the JSON column" do
    transaction = Transaction.create_from_sentry_payload!("txn-blob", query_payload, @project)
    row = Transaction.find(transaction.id)

    refute_nil row.measurements_blob
    assert_nil row[:measurements], "the plain JSON column stays empty"
    assert_nil row.dict_id, "no dictionary trained yet: plain zstd"
    assert_equal 42, row.measurement("custom_metric")
    assert_equal 5, row.query_patterns.values.first["count"]
    assert_equal %(SELECT "users".* FROM "users" WHERE "users"."id" = 0 LIMIT 1),
      row.query_patterns.values.first["examples"].first
  end

  test "a row written before compression reads its plain JSON column" do
    transaction = Transaction.create_from_sentry_payload!("txn-legacy-json", query_payload, @project)
    transaction.update_columns(measurements_blob: nil, dict_id: nil,
      measurements: {"query_analysis" => {"query_patterns" => {"SELECT ?" => {"count" => 7}}}})

    legacy = Transaction.find(transaction.id)
    assert_equal 7, legacy.query_patterns.dig("SELECT ?", "count")
    assert_equal 1, legacy.unique_query_patterns
  end

  test "a row with neither blob nor JSON reads as empty measurements" do
    transaction = Transaction.create_from_sentry_payload!("txn-no-measurements", query_payload, @project)
    transaction.update_columns(measurements_blob: nil, dict_id: nil, measurements: nil)

    row = Transaction.find(transaction.id)
    assert_equal({}, row.measurements)
    assert_equal({}, row.query_patterns)
    assert_nil row.measurement("custom_metric")
  end

  test "rewriting a legacy row's measurements moves them into the blob" do
    transaction = Transaction.create_from_sentry_payload!("txn-legacy-move", query_payload, @project)
    transaction.update_columns(measurements_blob: nil, measurements: {"custom_metric" => {"value" => 1}})

    legacy = Transaction.find(transaction.id)
    legacy.update!(measurements: legacy.measurements.merge("other" => {"value" => 2}))

    row = Transaction.find(transaction.id)
    refute_nil row.measurements_blob
    assert_nil row[:measurements], "the old JSON is cleared, not left beside the blob"
    assert_equal 1, row.measurement("custom_metric")
    assert_equal 2, row.measurement("other")
  end

  test "measurements use the active transactions dictionary" do
    # zstd accepts a raw-content dictionary, enough to exercise the dict path
    # without shelling out to `zstd --train`.
    dict = Compression::TransactionsSpansDict.create!(segment: "transactions", version: 1,
      dict: %({"query_analysis":{"query_patterns":{"SELECT "users".* FROM "users"}}}) * 20,
      trained_at: Time.current, active: true)
    Compression::DictStore.reset!

    transaction = Transaction.create_from_sentry_payload!("txn-dict", query_payload, @project)
    row = Transaction.find(transaction.id)

    assert_equal dict.id, row.dict_id
    assert_equal 42, row.measurement("custom_metric")
    assert_equal 5, row.query_patterns.values.first["count"]
  ensure
    Compression::DictStore.reset!
  end

  test "readers use stored keys on pre-slim fat-JSON rows" do
    # A row written before the measurements slim: promoted columns are set (as
    # ingest always did) AND the JSON still carries the redundant keys.
    legacy = @project.transactions.create!(
      transaction_id: "legacy-qa-1",
      transaction_name: "Old#action",
      timestamp: Time.current,
      duration: 100,
      query_count: 9,
      has_n_plus_one: true,
      measurements: {
        "query_analysis" => {
          "total_queries" => 9,
          "unique_patterns" => 4,
          "potential_n_plus_one" => ["SELECT ?"],
          "query_patterns" => {"SELECT ?" => {"count" => 2, "examples" => ["SELECT 1", "SELECT 2"]}}
        }
      }
    )

    assert_equal 9, legacy.query_count
    # Stored keys win over derivation, even where they disagree with what
    # deriving from query_patterns would say (unique_patterns claims 4, count 2
    # is under the N+1 threshold) — pre-slim verdicts stay as written.
    assert_equal 4, legacy.unique_query_patterns
    assert_equal ["SELECT ?"], legacy.potential_n_plus_one_queries
    assert legacy.has_n_plus_one_queries?
    assert_equal ["SELECT 1", "SELECT 2"], legacy.query_patterns.dig("SELECT ?", "examples")
  end

  test "create_from_sentry_payload! includes environment and release" do
    payload = {
      "transaction" => "ApiController#endpoint",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.100Z",
      "environment" => "production",
      "release" => "v2.3.4",
      "server_name" => "web-2"
    }

    transaction = Transaction.create_from_sentry_payload!("txn-env", payload, @project)

    assert_equal "production", transaction.environment
    assert_equal "v2.3.4", transaction.release
    assert_equal "web-2", transaction.server_name
  end

  test "create_from_sentry_payload! includes tags" do
    payload = {
      "transaction" => "WorkerJob#perform",
      "start_timestamp" => "2025-10-18T08:00:00.000Z",
      "timestamp" => "2025-10-18T08:00:00.500Z",
      "tags" => {
        "locale" => "en",
        "region" => "us-west-2",
        "feature_flag" => "new_ui"
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-tags", payload, @project)

    assert_equal({"locale" => "en", "region" => "us-west-2", "feature_flag" => "new_ui"}, transaction.tags)
    assert_equal "en", transaction.tag("locale")
    assert_equal "us-west-2", transaction.tag("region")
  end

  test "slow? returns true for transactions over 1 second" do
    slow_txn = @project.transactions.create!(
      transaction_id: "slow-1",
      transaction_name: "SlowController#index",
      timestamp: Time.current,
      duration: 2500
    )

    fast_txn = @project.transactions.create!(
      transaction_id: "fast-1",
      transaction_name: "FastController#index",
      timestamp: Time.current,
      duration: 200
    )

    assert slow_txn.slow?
    assert_not fast_txn.slow?
  end

  test "http_success? and http_error? detect status codes" do
    success = @project.transactions.create!(
      transaction_id: "success-1",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 100,
      http_status: "200"
    )

    error = @project.transactions.create!(
      transaction_id: "error-1",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 100,
      http_status: "500"
    )

    client_error = @project.transactions.create!(
      transaction_id: "error-2",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 100,
      http_status: "404"
    )

    assert success.http_success?
    assert_not success.http_error?

    assert error.http_error?
    assert_not error.http_success?

    assert client_error.http_error?
    assert_not client_error.http_success?
  end

  test "db_overhead_percentage calculates correctly" do
    txn = @project.transactions.create!(
      transaction_id: "overhead-1",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 1000,
      db_time: 600
    )

    assert_equal 60.0, txn.db_overhead_percentage
  end

  test "view_overhead_percentage calculates correctly" do
    txn = @project.transactions.create!(
      transaction_id: "overhead-2",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 1000,
      view_time: 250
    )

    assert_equal 25.0, txn.view_overhead_percentage
  end

  test "other_time calculates remaining time correctly" do
    txn = @project.transactions.create!(
      transaction_id: "other-1",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 1000,
      db_time: 600,
      view_time: 200
    )

    assert_equal 200, txn.other_time # 1000 - 600 - 200
  end

  test "controller_action, controller, and action parse transaction name" do
    rails_txn = @project.transactions.create!(
      transaction_id: "rails-1",
      transaction_name: "UsersController#show",
      timestamp: Time.current,
      duration: 100
    )

    non_rails_txn = @project.transactions.create!(
      transaction_id: "other-1",
      transaction_name: "GET /api/users",
      timestamp: Time.current,
      duration: 100
    )

    assert_equal "UsersController#show", rails_txn.controller_action
    assert_equal "UsersController", rails_txn.controller
    assert_equal "show", rails_txn.action

    assert_nil non_rails_txn.controller_action
    assert_nil non_rails_txn.controller
    assert_nil non_rails_txn.action
  end

  test "measurement returns specific measurement value" do
    txn = @project.transactions.create!(
      transaction_id: "measure-1",
      transaction_name: "Test",
      timestamp: Time.current,
      duration: 100,
      measurements: {
        "custom_timer" => {"value" => 42.5},
        "memory_used" => {"value" => 1024}
      }
    )

    assert_equal 42.5, txn.measurement("custom_timer")
    assert_equal 1024, txn.measurement("memory_used")
    assert_nil txn.measurement("nonexistent")
  end

  test "time-based scopes filter correctly" do
    old_transaction = @project.transactions.create!(
      transaction_id: "old-1",
      transaction_name: "Test",
      timestamp: 2.days.ago,
      duration: 100
    )

    recent_transaction = @project.transactions.create!(
      transaction_id: "recent-1",
      transaction_name: "Test",
      timestamp: 30.minutes.ago,
      duration: 100
    )

    assert_includes Transaction.last_hour, recent_transaction
    assert_not_includes Transaction.last_hour, old_transaction

    assert_includes Transaction.last_24_hours, recent_transaction
    assert_not_includes Transaction.last_24_hours, old_transaction

    assert_includes Transaction.last_7_days, recent_transaction
    assert_includes Transaction.last_7_days, old_transaction
  end

  test "scopes filter by attributes correctly" do
    get_transaction = @project.transactions.create!(
      transaction_id: "get-1",
      transaction_name: "UsersController#index",
      timestamp: Time.current,
      duration: 100,
      http_method: "GET",
      http_status: "200",
      environment: "production",
      server_name: "web-1"
    )

    post_transaction = @project.transactions.create!(
      transaction_id: "post-1",
      transaction_name: "UsersController#create",
      timestamp: Time.current,
      duration: 200,
      http_method: "POST",
      http_status: "201",
      environment: "staging"
    )

    assert_includes Transaction.by_name("UsersController#index"), get_transaction
    assert_not_includes Transaction.by_name("UsersController#index"), post_transaction

    assert_includes Transaction.by_http_method("GET"), get_transaction
    assert_not_includes Transaction.by_http_method("GET"), post_transaction

    assert_includes Transaction.by_http_status("200"), get_transaction
    assert_not_includes Transaction.by_http_status("200"), post_transaction

    assert_includes Transaction.by_environment("production"), get_transaction
    assert_not_includes Transaction.by_environment("production"), post_transaction

    assert_includes Transaction.by_server("web-1"), get_transaction
    assert_not_includes Transaction.by_server("web-1"), post_transaction
  end

  test "related_events finds the errors thrown during this request" do
    trace = "aa11bb22cc33dd44ee55ff6600778899"
    txn = @project.transactions.create!(
      transaction_id: "txn-with-error", transaction_name: "BooksController#show",
      timestamp: Time.current, duration: 240, trace_id: trace
    )
    event = Event.create_from_sentry_payload!(
      "evt-in-txn",
      {"message" => "boom", "timestamp" => "2026-07-17T08:00:00Z",
       "contexts" => {"trace" => {"trace_id" => trace}}},
      @project
    )

    assert_equal [event], txn.related_events.to_a
  end

  test "related_events lists a trace's errors newest first, up to the limit" do
    trace = "0011223344556677889900aabbccddee"
    txn = @project.transactions.create!(
      transaction_id: "txn-many-errors", transaction_name: "BooksController#show",
      timestamp: Time.current, duration: 240, trace_id: trace
    )
    events = %w[08:00:00 08:00:02 08:00:01].map do |at|
      Event.create_from_sentry_payload!(
        SecureRandom.uuid,
        {"message" => "boom at #{at}", "timestamp" => "2026-07-17T#{at}Z",
         "contexts" => {"trace" => {"trace_id" => trace}}},
        @project
      )
    end

    assert_equal [events[1], events[2]], txn.related_events(limit: 2).to_a
  end

  test "related_events is empty when the transaction has no trace_id" do
    txn = @project.transactions.create!(
      transaction_id: "txn-no-trace", transaction_name: "Test",
      timestamp: Time.current, duration: 100
    )

    assert_empty txn.related_events
  end

  test "related_events does not match another project's identical trace_id" do
    trace = "1234567890abcdef1234567890abcdef"
    other = Project.create!(name: "Other", slug: "other-proj", public_key: "other-key")
    txn = @project.transactions.create!(
      transaction_id: "txn-scoped", transaction_name: "Test",
      timestamp: Time.current, duration: 100, trace_id: trace
    )
    Event.create_from_sentry_payload!(
      "evt-other-project",
      {"message" => "boom", "timestamp" => "2026-07-17T08:00:00Z",
       "contexts" => {"trace" => {"trace_id" => trace}}},
      other
    )

    assert_empty txn.related_events
  end

  test "slow returns only transactions over the threshold" do
    slow_txn = @project.transactions.create!(
      transaction_id: "slow-scope",
      transaction_name: "Slow",
      timestamp: Time.current,
      duration: 1500
    )

    fast_txn = @project.transactions.create!(
      transaction_id: "fast-scope",
      transaction_name: "Fast",
      timestamp: Time.current,
      duration: 500
    )

    slow_transactions = Transaction.slow(time_range: 1.hour.ago..Time.current, threshold_ms: 1000)

    assert_includes slow_transactions, slow_txn
    assert_not_includes slow_transactions, fast_txn
  end

  # ---- contexts.trace.data ----
  #
  # Where every SDK but Rails puts span attributes. sentry-go's
  # Span.SetData(k, v) lands here and nowhere else; the same is true of
  # Python, Node and Rust. Payload below is a real one, from Silo.

  test "create_from_sentry_payload! keeps contexts.trace.data as span_data" do
    payload = {
      "transaction" => "PUT /entries/*",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.25,
      "contexts" => {
        "trace" => {
          "op" => "http.server",
          "trace_id" => "33516906fc968944c509a1154ea29c1d",
          "span_id" => "2bd89dd71100c94f",
          "status" => "ok",
          "data" => {
            "http.request.method" => "POST",
            "http.response.status_code" => 200,
            "http.request_content_length" => 10,
            "http.response_content_length" => 4
          }
        }
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data", payload, @project)

    # Method and status are promoted to their columns — this is what the Silo
    # middleware existed to do by hand.
    assert_equal "POST", transaction.http_method
    assert_equal "200", transaction.http_status

    # Everything not promoted survives instead of being dropped at ingest.
    assert_equal({
      "http.request_content_length" => 10,
      "http.response_content_length" => 4
    }, transaction.span_data)
  end

  test "an explicit request/response context beats contexts.trace.data" do
    payload = {
      "transaction" => "GET /files",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.25,
      "request" => {"method" => "GET", "url" => "https://example.com/files"},
      "contexts" => {
        "response" => {"status_code" => 500},
        "trace" => {"op" => "http.server", "data" => {"http.request.method" => "POST", "http.response.status_code" => 200}}
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-loses", payload, @project)

    assert_equal "GET", transaction.http_method
    assert_equal "500", transaction.http_status
    assert_equal "https://example.com/files", transaction.http_url
    # Promoted keys are not also kept as span data.
    assert_empty transaction.span_data
  end

  test "legacy http.method / http.status_code spellings promote too" do
    payload = {
      "transaction" => "GET /old",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.1,
      "contexts" => {
        "trace" => {"op" => "http.server", "data" => {"http.method" => "DELETE", "http.status_code" => 404, "http.url" => "https://example.com/old"}}
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-legacy", payload, @project)

    assert_equal "DELETE", transaction.http_method
    assert_equal "404", transaction.http_status
    assert_equal "https://example.com/old", transaction.http_url
  end

  test "span_data rides in measurements without disturbing client measurements" do
    payload = {
      "transaction" => "GET /mixed",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.1,
      "measurements" => {"custom_metric" => {"value" => 42}},
      "contexts" => {"trace" => {"data" => {"queue.depth" => 3}}}
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-mixed", payload, @project)

    assert_equal({"value" => 42}, transaction.measurements["custom_metric"])
    assert_equal({"queue.depth" => 3}, transaction.span_data)
    # span_data is namespaced, not smeared across the measurement keys.
    assert_equal 42, transaction.measurement("custom_metric")
    assert_nil transaction.measurement("queue.depth")
  end

  test "span_data is empty, not nil, when the client sends none" do
    payload = {
      "transaction" => "GET /bare",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.1
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-none", payload, @project)

    assert_empty transaction.span_data
    assert_empty transaction.measurements
  end

  test "span_data is bounded — compression doesn't cap what measurements carry" do
    payload = {
      "transaction" => "GET /fat",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.1,
      "contexts" => {
        "trace" => {
          "data" => 200.times.to_h { |i| ["key.#{i}", i] }.merge(
            "body" => "x" * 5_000,
            "nested" => {"deep" => "y" * 5_000}
          )
        }
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-fat", payload, @project)

    assert_equal Transaction::SPAN_DATA_MAX_KEYS, transaction.span_data.size
    transaction.span_data.each_value do |value|
      text = value.is_a?(String) ? value : value.to_json
      assert_operator text.length, :<=, Transaction::SPAN_DATA_MAX_VALUE_LENGTH + 1
    end
  end

  test "a long span_data value is truncated but a structured one under the cap keeps its shape" do
    payload = {
      "transaction" => "GET /shapes",
      "start_timestamp" => 1729238400.0,
      "timestamp" => 1729238400.1,
      "contexts" => {
        "trace" => {"data" => {"long" => "z" * 5_000, "small" => {"a" => 1}, "count" => 7}}
      }
    }

    transaction = Transaction.create_from_sentry_payload!("txn-trace-data-shapes", payload, @project)

    assert_equal Transaction::SPAN_DATA_MAX_VALUE_LENGTH + 1, transaction.span_data["long"].length
    assert transaction.span_data["long"].end_with?("…")
    assert_equal({"a" => 1}, transaction.span_data["small"])
    assert_equal 7, transaction.span_data["count"]
  end
end
