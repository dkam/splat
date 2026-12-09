# frozen_string_literal: true

require "test_helper"

class Ingest::TuberTest < ActiveSupport::TestCase
  Stats = Struct.new(:current_jobs_ready, :current_jobs_reserved, :current_jobs_buried, :current_jobs_delayed)
  FakeTube = Struct.new(:stats)

  test "queue_depths reports per-tube ready/reserved/buried/delayed for every tube" do
    # Tuber-shaped fake: producer.tubes[name].stats.current_jobs_*
    tubes = Hash.new do |_h, name|
      ready = (name == Ingest::Tuber::EVENTS_TUBE) ? 5 : 0
      FakeTube.new(Stats.new(ready, 1, 0, 0))
    end
    fake_producer = Struct.new(:tubes).new(tubes)

    depths = with_stub(Ingest::Tuber, :producer, -> { fake_producer }) do
      Ingest::Tuber.queue_depths
    end

    assert_equal Ingest::Tuber::ALL_TUBES.size, depths.size
    assert_equal({ready: 5, reserved: 1, buried: 0, delayed: 0}, depths[Ingest::Tuber::EVENTS_TUBE])
    assert_equal 0, depths[Ingest::Tuber::TRANSACTIONS_TUBE][:ready]
    assert depths.key?(Ingest::Tuber::MAINTENANCE_TUBE)
  end

  test "queue_depths degrades to {} when tuber is unreachable" do
    depths = with_stub(Ingest::Tuber, :producer, -> { raise "connection refused" }) do
      Ingest::Tuber.queue_depths
    end

    assert_equal({}, depths)
  end

  test "put_batch puts each payload as JSON, with put's defaults, in one call to the tube" do
    sent = []
    tube = Object.new
    tube.define_singleton_method(:put_batch) do |jobs|
      sent << jobs
      jobs.map { {status: "INSERTED"} }
    end
    producer = Struct.new(:tubes).new({Ingest::Tuber::EVENTS_TUBE => tube})

    results = with_stub(Ingest::Tuber, :producer, -> { producer }) do
      Ingest::Tuber.put_batch(Ingest::Tuber::EVENTS_TUBE, [{"a" => 1}, {"b" => 2}])
    end

    defaults = {ttr: Ingest::Tuber::DEFAULT_TTR, pri: Ingest::Tuber::DEFAULT_PRI, delay: 0}
    assert_equal [[['{"a":1}', defaults], ['{"b":2}', defaults]]], sent
    assert_equal 2, results.size
  end

  # The first put_batch puts one job, then the socket drops as the gem reports
  # it: one job in, the next in doubt.
  test "put_batch resends only the jobs that didn't get in after tuber drops" do
    sent = []
    tube = Object.new
    tube.define_singleton_method(:put_batch) do |jobs|
      sent << jobs.map(&:first)
      results = jobs.map { {status: "INSERTED"} }
      raise ::Tuber::PutBatchFailure.tag(EOFError.new("end of file reached"), results.first(1), 1) if sent.size == 1
      results
    end
    producer = Struct.new(:tubes).new({Ingest::Tuber::EVENTS_TUBE => tube})

    results = with_stub(Ingest::Tuber, :producer, -> { producer }) do
      with_stub(Ingest::Tuber, :reset_producer!, -> {}) do
        Ingest::Tuber.put_batch(Ingest::Tuber::EVENTS_TUBE, [{"a" => 1}, {"b" => 2}, {"c" => 3}])
      end
    end

    assert_equal [%w[{"a":1} {"b":2} {"c":3}], %w[{"b":2} {"c":3}]], sent,
      "the job in doubt goes again with the unsent one; the one that got in doesn't"
    assert_equal 3, results.size
  end

  # Spool.replay removes the files of the jobs that got in, so it needs every
  # attempt's, not only the last.
  test "put_batch that loses tuber twice raises with every job of the call that got in" do
    tube = Object.new
    tube.define_singleton_method(:put_batch) do |_jobs|
      raise ::Tuber::PutBatchFailure.tag(EOFError.new("end of file reached"), [{status: "INSERTED"}], 1)
    end
    producer = Struct.new(:tubes).new({Ingest::Tuber::EVENTS_TUBE => tube})

    error = assert_raises(EOFError) do
      with_stub(Ingest::Tuber, :producer, -> { producer }) do
        with_stub(Ingest::Tuber, :reset_producer!, -> {}) do
          Ingest::Tuber.put_batch(Ingest::Tuber::EVENTS_TUBE, [{"a" => 1}, {"b" => 2}, {"c" => 3}])
        end
      end
    end

    assert_kind_of ::Tuber::PutBatchFailure, error
    assert_equal 2, error.inserted.size, "one from each attempt"
    assert_equal 1, error.in_doubt
  end

  test "with_producer rebuilds the connection once after tuber drops, then succeeds" do
    calls = 0
    fresh = Object.new
    producer = -> {
      calls += 1
      raise ::Tuber::NotConnected, "socket closed" if calls == 1
      fresh
    }

    result = with_stub(Ingest::Tuber, :producer, producer) do
      with_stub(Ingest::Tuber, :reset_producer!, -> {}) do
        Ingest::Tuber.with_producer { |conn| conn }
      end
    end

    assert_equal fresh, result, "should yield the rebuilt connection"
    assert_equal 2, calls, "should retry exactly once on a dead socket"
  end

  test "with_producer gives up (raises) if the rebuilt connection is also dead" do
    resets = 0
    assert_raises(::Tuber::NotConnected) do
      with_stub(Ingest::Tuber, :producer, -> { raise ::Tuber::NotConnected, "still down" }) do
        with_stub(Ingest::Tuber, :reset_producer!, -> { resets += 1 }) do
          Ingest::Tuber.with_producer { |conn| conn }
        end
      end
    end

    assert_equal 2, resets, "should reset on the initial failure and the retry, then stop"
  end
end
