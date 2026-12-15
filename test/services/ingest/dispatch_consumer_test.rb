require "test_helper"

class Ingest::DispatchConsumerTest < ActiveSupport::TestCase
  setup do
    @consumer = Ingest::DispatchConsumer.new(tube: Ingest::Tuber::MAINTENANCE_TUBE)
    @performed = performed = []
    Object.const_set(:DispatchConsumerTestJob, Class.new { define_method(:perform) { |*args| performed << args } })
  end

  teardown { Object.send(:remove_const, :DispatchConsumerTestJob) }

  def job_with(body)
    Struct.new(:body, :deleted) { def delete = self.deleted = true }.new(body.to_json)
  end

  test "records the run of a scheduled entry before running it" do
    job = job_with("class" => "DispatchConsumerTestJob", "args" => ["deep"], "schedule" => "storage_stats_deep")

    freeze_time do
      @consumer.send(:process_batch, [job])
      assert_equal Time.current, ScheduleRun.find_by!(name: "storage_stats_deep").last_run_at
    end
    assert_equal [["deep"]], @performed
    assert job.deleted
  end

  # With a session, a killed worker's job would wait out its TTR, 6 hours for
  # data_retention, with the rest of the tube behind its con: key.
  test "it connects without a session, on every connect" do
    options = []
    client = Object.new
    client.define_singleton_method(:tubes) { Struct.new(:tube) { def watch!(name) = self.tube = name }.new }
    client.define_singleton_method(:close) {}

    with_stub(::Tuber, :new, ->(_address, **opts) { options << opts and client }) do
      assert @consumer.send(:connect_with_retry)
      assert @consumer.send(:reconnect)
    end

    assert_equal [{session: false}] * 2, options
  end

  test "the other consumers keep the gem's default, a session" do
    options = []
    with_stub(::Tuber, :new, ->(_address, **opts) { options << opts }) do
      Ingest::TransactionConsumer.new.send(:new_client)
    end

    assert_equal [{session: nil}], options
  end

  test "a body without a schedule name is run but not recorded" do
    # What a job queued by hand looks like (see "Running it now" in the README).
    @consumer.send(:process_batch, [job_with("class" => "DispatchConsumerTestJob", "args" => [])])

    assert_equal [[]], @performed
    assert_equal 0, ScheduleRun.count
  end

  test "a run that can't be recorded still runs" do
    with_stub(ScheduleRun, :upsert, ->(*, **) { raise ActiveRecord::StatementInvalid, "database is locked" }) do
      @consumer.send(:process_batch, [job_with("class" => "DispatchConsumerTestJob", "args" => [], "schedule" => "data_retention")])
    end

    assert_equal [[]], @performed
  end
end
