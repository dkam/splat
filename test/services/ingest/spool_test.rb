# frozen_string_literal: true

require "test_helper"

class Ingest::SpoolTest < ActiveSupport::TestCase
  test "queues a job straight to tuber when tuber is up" do
    puts = capture_tuber_puts { assert_equal :queued, Ingest::Spool.put("splat.events", {"a" => 1}) }

    assert_equal [["splat.events", {"a" => 1}]], puts
    assert_equal 0, Ingest::Spool.stats[:jobs]
  end

  test "keeps the job on disk when tuber can't be reached" do
    result = with_tuber_down { Ingest::Spool.put("splat.events", {"a" => 1}) }

    assert_equal :spooled, result
    assert_equal 1, Ingest::Spool.stats[:jobs]
    assert_operator Ingest::Spool.stats[:bytes], :>, 0
  end

  # A socket whose host vanished: the gem's keepalive gives up on it.
  test "keeps the job on disk when tuber's socket timed out" do
    result = with_stub(Ingest::Tuber, :put, ->(*, **) { raise Errno::ETIMEDOUT }) do
      Ingest::Spool.put("splat.events", {"a" => 1})
    end

    assert_equal :spooled, result
    assert_equal 1, Ingest::Spool.stats[:jobs]
  end

  test "is full once the spool reaches its cap" do
    Ingest::Spool.max_bytes = 100
    with_tuber_down do
      Ingest::Spool.put("splat.events", {"a" => "x" * 40})
      assert_raises(Ingest::Spool::Full) { Ingest::Spool.put("splat.events", {"a" => "x" * 40}) }
    end

    assert_equal 1, Ingest::Spool.stats[:jobs]
  end

  test "is full from the start with a cap of 0, which turns spooling off" do
    Ingest::Spool.max_bytes = 0

    with_tuber_down do
      assert_raises(Ingest::Spool::Full) { Ingest::Spool.put("splat.events", {"a" => 1}) }
    end
  end

  test "is full when the disk refuses the write" do
    file = Tempfile.new("not-a-directory")
    Ingest::Spool.dir = file.path

    with_tuber_down do
      assert_raises(Ingest::Spool::Full) { Ingest::Spool.put("splat.events", {"a" => 1}) }
    end
  ensure
    file&.close!
  end

  test "puts each tube's share of the spool back in one batch, oldest first" do
    with_tuber_down do
      Ingest::Spool.put("splat.events", {"n" => 1})
      Ingest::Spool.put("splat.logs", {"n" => 2})
      Ingest::Spool.put("splat.events", {"n" => 3})
    end

    batches = capture_tuber_batches { assert_equal 3, Ingest::Spool.replay }

    assert_equal [["splat.events", [{"n" => 1}, {"n" => 3}]], ["splat.logs", [{"n" => 2}]]], batches
  end

  test "reads the spool REPLAY_BATCH jobs at a time" do
    with_tuber_down { 5.times { Ingest::Spool.put("splat.events", {"n" => it}) } }

    batches = stub_const(Ingest::Spool, :REPLAY_BATCH, 2) { capture_tuber_batches { Ingest::Spool.replay } }

    assert_equal [[0, 1], [2, 3], [4]], batches.map { |_, payloads| payloads.map { it["n"] } }
  end

  test "reads the spool no more than REPLAY_BATCH_BYTES at a time, unless a job is bigger alone" do
    with_tuber_down do
      Ingest::Spool.put("splat.events", {"n" => "x" * 300})
      2.times { Ingest::Spool.put("splat.events", {"n" => it}) }
    end

    batches = stub_const(Ingest::Spool, :REPLAY_BATCH_BYTES, 100) { capture_tuber_batches { Ingest::Spool.replay } }

    assert_equal [1, 2], batches.map { |_, payloads| payloads.size }
    assert_equal 0, Ingest::Spool.stats[:jobs]
  end

  test "stops replaying when tuber goes away again, and keeps what's left" do
    with_tuber_down do
      Ingest::Spool.put("splat.events", {"n" => 1})
      2.times { Ingest::Spool.put("splat.logs", {"n" => it}) }
    end

    put_batch = ->(tube, payloads) { (tube == "splat.logs") ? raise(Errno::ECONNREFUSED) : payloads }
    replayed = with_stub(Ingest::Tuber, :put_batch, put_batch) { Ingest::Spool.replay }

    assert_equal 1, replayed
    assert_equal 2, Ingest::Spool.stats[:jobs]
  end

  # Tuber would refuse it every time; kept, it would stop the replay for good.
  test "drops a spooled job tuber refuses as too big, and carries on" do
    with_tuber_down do
      Ingest::Spool.put("splat.events", {"n" => "big"})
      Ingest::Spool.put("splat.events", {"n" => "small"})
    end

    queued = []
    refused, batch_refused = too_big, too_big(inserted: [])
    put = ->(tube, payload, **) { (payload["n"] == "big") ? raise(refused) : queued << payload }
    # As the gem refuses a batch holding a job over max-job-size: before
    # sending any of it.
    put_batch = ->(*) { raise batch_refused }
    with_stub(Ingest::Tuber, :put_batch, put_batch) do
      with_stub(Ingest::Tuber, :put, put) { Ingest::Spool.replay }
    end

    assert_equal [{"n" => "small"}], queued
    assert_equal 0, Ingest::Spool.stats[:jobs]
  end

  test "doesn't put again the jobs tuber took before refusing one as too big" do
    with_tuber_down { %w[first big last].each { Ingest::Spool.put("splat.events", {"n" => it}) } }

    queued = []
    refused, batch_refused = too_big, too_big(inserted: [{status: "INSERTED", id: "1"}])
    put = ->(tube, payload, **) { (payload["n"] == "big") ? raise(refused) : queued << payload }
    # A tuber that doesn't report its max-job-size refuses the job itself.
    put_batch = ->(tube, payloads) {
      queued << payloads.first
      raise batch_refused
    }
    with_stub(Ingest::Tuber, :put_batch, put_batch) do
      with_stub(Ingest::Tuber, :put, put) { assert_equal 2, Ingest::Spool.replay }
    end

    assert_equal [{"n" => "first"}, {"n" => "last"}], queued
    assert_equal 0, Ingest::Spool.stats[:jobs]
  end

  test "keeps the jobs a full tuber refused, and removes the ones it took" do
    with_tuber_down { 3.times { Ingest::Spool.put("splat.events", {"n" => it}) } }

    full = ::Tuber::OutOfStorageError.new("OUT_OF_STORAGE", "put-batch")
    ::Tuber::PutBatchFailure.tag(full, [{status: "INSERTED", id: "1"}], 0)
    with_stub(Ingest::Tuber, :put_batch, ->(*) { raise full }) do
      assert_raises(::Tuber::OutOfStorageError) { Ingest::Spool.replay }
    end

    assert_equal 2, Ingest::Spool.stats[:jobs]
  end

  test "removes the jobs tuber took before the socket dropped, and keeps the rest, in doubt or unsent" do
    with_tuber_down { 3.times { Ingest::Spool.put("splat.events", {"n" => it}) } }

    dropped = ::Tuber::PutBatchFailure.tag(EOFError.new("end of file reached"), [{status: "INSERTED", id: "1"}], 1)
    with_stub(Ingest::Tuber, :put_batch, ->(*) { raise dropped }) { Ingest::Spool.replay }

    assert_equal 2, Ingest::Spool.stats[:jobs]
  end

  test "drops a spooled file that isn't a job, and carries on" do
    with_tuber_down { Ingest::Spool.put("splat.events", {"n" => 1}) }
    File.binwrite(Ingest::Spool.dir.join("00000000T000000000000-bad.job"), "not json")

    batches = capture_tuber_batches { assert_equal 1, Ingest::Spool.replay }

    assert_equal [["splat.events", [{"n" => 1}]]], batches
    assert_equal 0, Ingest::Spool.stats[:jobs]
  end

  test "the replayer replays the spool until stopped" do
    with_tuber_down { Ingest::Spool.put("splat.events", {"n" => 1}) }
    replayer = Ingest::SpoolReplayer.new(interval: 0.01)

    batches = capture_tuber_batches do
      thread = Thread.new { replayer.run }
      sleep 0.01 until Ingest::Spool.stats[:jobs].zero?
      replayer.stop!
      assert thread.join(2), "the replayer didn't stop"
    end

    assert_equal [["splat.events", [{"n" => 1}]]], batches
  end

  private

  def with_tuber_down(&)
    with_stub(Ingest::Tuber, :put, ->(*, **) { raise Errno::ECONNREFUSED }, &)
  end

  def capture_tuber_puts
    calls = []
    with_stub(Ingest::Tuber, :put, ->(tube, payload, **) { calls << [tube, payload] }) { yield }
    calls
  end

  def capture_tuber_batches
    calls = []
    with_stub(Ingest::Tuber, :put_batch, ->(tube, payloads) { calls << [tube, payloads] }) { yield }
    calls
  end

  def too_big(inserted: nil)
    error = ::Tuber::JobTooBigError.new("JOB_TOO_BIG", "put")
    inserted ? ::Tuber::PutBatchFailure.tag(error, inserted, 0) : error
  end
end
