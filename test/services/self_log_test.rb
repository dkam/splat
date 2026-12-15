require "test_helper"

class SelfLogTest < ActiveSupport::TestCase
  def sent_logs
    Sentry.get_current_client.transport.envelopes.flat_map(&:items)
      .select { |item| item.type == "log" }.flat_map { |item| item.payload[:items] }
  end

  test "a line is sent to Sentry before the call returns, with its attributes" do
    with_sentry_tracing do
      SelfLog.info("[x] 100% done", step: "spans", rows: 12, nothing: nil)

      log = sent_logs.sole
      assert_equal ["info", "[x] 100% done"], log.values_at(:level, :body)
      assert_equal 12, log[:attributes][:rows][:value]
      assert_equal "spans", log[:attributes][:step][:value]
      refute_includes log[:attributes], :nothing
    end
  end

  test "without Sentry it's a container log line and nothing else" do
    refute Sentry.initialized?
    assert_nothing_raised { SelfLog.warn("[x] slow", rows: 1) }
  end

  test "a failure to send never reaches the caller" do
    with_sentry_tracing do
      with_stub(Sentry, :logger, -> { raise "no logger" }) do
        assert_nothing_raised { SelfLog.info("[x] done") }
      end
    end
  end
end
