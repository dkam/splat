# frozen_string_literal: true

require "test_helper"

class Ingest::TubeConsumerTest < ActiveSupport::TestCase
  # Tuber-shaped fake: client.tubes.watch!(name) + client.close.
  class FakeClient
    attr_reader :watched, :closed

    def initialize
      @watched = []
      @closed = false
    end

    def tubes = self
    def watch!(name) = @watched << name
    def close = (@closed = true)
  end

  # A concrete consumer that records waits instead of really sleeping, so the
  # retry loop runs instantly.
  class TestConsumer < Ingest::TubeConsumer
    attr_reader :waits

    def initialize
      super(tube: "splat.test")
      @waits = 0
    end

    def process_batch(jobs) = nil

    private

    def interruptible_sleep(_seconds) = (@waits += 1)
  end

  # Heartbeats on a millisecond interval so a "slow" batch is milliseconds
  # rather than minutes. Overrides the method, not the constant — Ruby resolves
  # TOUCH_INTERVAL lexically, so redefining it here would change nothing.
  class FastTouchConsumer < Ingest::TubeConsumer
    def initialize(&block)
      super(tube: "splat.test")
      @block = block
    end

    def process_batch(jobs) = @block.call(jobs)

    private

    def touch_interval = 0.005
  end

  test "a batch slower than its TTR keeps its reservations alive" do
    # The bug this exists to prevent: StorageStatsJob ran ~40 minutes against a
    # 120s TTR, so tuber handed its job to someone else mid-run and the worker
    # re-ran it forever, starving the tube retention lives on.
    consumer = FastTouchConsumer.new { sleep 0.05 }
    tuber = attach_fake_tuber(consumer)

    consumer.send(:keeping_alive) { sleep 0.05 }

    assert_operator tuber.touches, :>, 0, "a slow batch must touch its jobs to hold the reservation"
  end

  test "process_one_batch keeps a slow batch's jobs alive" do
    # Covers the wiring, not just keeping_alive in isolation: drop the wrapper
    # from process_one_batch and this is the test that notices.
    consumer = FastTouchConsumer.new { sleep 0.05 }
    tuber = attach_fake_tuber(consumer)
    consumer.define_singleton_method(:reserve_batch) { [Object.new] }

    consumer.send(:process_one_batch)

    assert_operator tuber.touches, :>, 0, "the real batch path must hold its reservations"
  end

  # Writes transactions_spans, so it sizes that database's cache to its backlog.
  class BoostingConsumer < Ingest::TubeConsumer
    def initialize(jobs)
      super(tube: "splat.test")
      @jobs = jobs
    end

    def process_batch(jobs) = nil

    private

    def reserve_batch = @jobs
    def cache_record = TransactionsSpansRecord
  end

  test "process_one_batch sizes the write database's cache to the reserve" do
    # Covers the wiring: the lease has to be on the thread that writes, and
    # every reserve — not just the non-empty ones — has to reach CacheBoost.
    conn = TransactionsSpansRecord.connection_pool.lease_connection
    consumer = BoostingConsumer.new(Array.new(Ingest::CacheBoost::BOOST_BATCH) { Object.new })

    consumer.send(:start_cache_boost)
    consumer.send(:process_one_batch)

    assert_equal(-Ingest::CacheBoost.boost_kb, conn.select_value("PRAGMA cache_size").to_i)
  ensure
    conn&.execute("PRAGMA cache_size = -#{Ingest::CacheBoost.normal_kb}")
  end

  test "each ingest consumer sizes the cache of the database it writes" do
    assert_equal TransactionsSpansRecord, Ingest::TransactionConsumer.new.send(:cache_record)
    assert_equal IssuesEventsRecord, Ingest::EventConsumer.new.send(:cache_record)
    # Logs are written to a day file that changes daily (ADR 0005), not to one
    # database a lease could hold on to.
    assert_nil Ingest::LogConsumer.new.send(:cache_record)
  end

  test "the heartbeat stops once the batch is done" do
    consumer = FastTouchConsumer.new { nil }
    tuber = attach_fake_tuber(consumer)

    consumer.send(:keeping_alive) { nil }
    settled = tuber.touches
    sleep 0.05

    assert_equal settled, tuber.touches, "heartbeat must not outlive the batch"
  end

  test "a failed touch neither stops the heartbeat nor reaches the batch" do
    # A dropped connection: the run loop reconnects once the batch is done.
    consumer = FastTouchConsumer.new { nil }
    tuber = attach_fake_tuber(consumer, FakeTuberClient.new(touch_error: ::Tuber::NotConnected.new("gone")))

    assert_nothing_raised do
      consumer.send(:keeping_alive) { sleep 0.05 }
    end
    assert_operator tuber.touches, :>, 1, "one failed touch must not end the heartbeat"
  end

  # Runs the block with the messages SelfLog.warn is given recorded.
  def warnings
    lines = []
    with_stub(SelfLog, :warn, ->(message, **attributes) { lines << [message, attributes] }) { yield }
    lines
  end

  # One SQLite statement, which holds the GVL as a retention pass's long ones
  # do, so no other thread runs until it's over.
  def hold_gvl(seconds)
    db = SQLite3::Database.new(":memory:")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rows = 200_000
    loop do
      from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      db.execute("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < #{rows}) SELECT count(*) FROM c")
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) - from >= seconds
      rows *= 2
      flunk "couldn't make a slow enough statement" if from - started > 30
    end
  ensure
    db&.close
  end

  test "a heartbeat a long statement held up is reported" do
    consumer = FastTouchConsumer.new { nil }
    consumer.define_singleton_method(:touch_interval) { 0.1 }
    attach_fake_tuber(consumer)

    lines = warnings do
      consumer.send(:keeping_alive) do
        hold_gvl(0.5)
        sleep 0.3 # the heartbeat gets to run again, and asks tuber what's left
      end
    end

    message, attributes = lines.find { |_, a| a[:jobs_held] == 0 }
    assert message, "expected a late heartbeat among #{lines.inspect}"
    assert_match(/no heartbeat for .* on splat\.test/, message)
    assert_match(/Tuber says it holds no jobs now/, message)
    assert_operator attributes[:quiet_s], :>=, 0.2
  end

  test "a heartbeat still held up when the batch ends is reported too" do
    consumer = FastTouchConsumer.new { nil }
    consumer.define_singleton_method(:touch_interval) { 0.1 }
    attach_fake_tuber(consumer)

    assert_not_empty(warnings { consumer.send(:keeping_alive) { hold_gvl(0.5) } })
  end

  test "time held up while a touch waits for its reply counts" do
    consumer = FastTouchConsumer.new { nil }
    consumer.define_singleton_method(:touch_interval) { 0.1 }
    tuber = attach_fake_tuber(consumer)
    tuber.define_singleton_method(:touch_all) { sleep(0.4) && 1 }

    assert_not_empty(warnings { consumer.send(:keeping_alive) { sleep 0.8 } })
  end

  test "a slow batch whose heartbeat runs isn't reported" do
    consumer = FastTouchConsumer.new { nil }
    consumer.define_singleton_method(:touch_interval) { 0.1 }
    attach_fake_tuber(consumer)

    assert_empty(warnings { consumer.send(:keeping_alive) { sleep 0.35 } })
  end

  test "keeping_alive stops the heartbeat even when the batch raises" do
    consumer = FastTouchConsumer.new { nil }
    tuber = attach_fake_tuber(consumer)

    assert_raises(RuntimeError) do
      consumer.send(:keeping_alive) { raise "boom" }
    end
    settled = tuber.touches
    sleep 0.05

    assert_equal settled, tuber.touches, "a raising batch must still stop its heartbeat"
  end

  # Tuber-shaped job for the finalize path: the release count drives the
  # release-vs-bury decision, and body/id are what a bury report has to carry.
  # With +came_with_stats+ the job is one tuber 0.20+ reserved: its stats
  # came with it, and asking for them again is a test failure. No #delete: a
  # finished job goes in a delete-batch, never one at a time.
  class FakeFinalizeJob
    Stats = Struct.new(:releases)
    attr_reader :id, :body, :buried, :bury_reason, :released_with

    def initialize(releases:, body: "{}", id: 42, came_with_stats: false)
      @releases = releases
      @body = body
      @id = id
      @came_with_stats = came_with_stats
      @buried = false
    end

    def reserve_stats = (Stats.new(@releases) if @came_with_stats)

    def stats
      raise "asked tuber for stats the job came with" if @came_with_stats
      Stats.new(@releases)
    end

    def bury(reason: nil)
      @bury_reason = reason
      @buried = true
    end

    def release(delay:) = (@released_with = delay)
  end

  test "finalize deletes the finished jobs in one delete-batch and retries the rest" do
    consumer = TestConsumer.new
    tuber = attach_fake_tuber(consumer)
    first, second = FakeFinalizeJob.new(releases: 0, id: 1), FakeFinalizeJob.new(releases: 0, id: 2)
    failed = FakeFinalizeJob.new(releases: 0, id: 3)

    consumer.send(:finalize, [[first, :ok], [failed, :retry], [second, :ok]])

    assert_equal [[1, 2]], tuber.delete_batches, "one delete-batch for every finished job"
    assert_equal Ingest::TubeConsumer::RETRY_DELAY, failed.released_with
    assert_nil first.released_with
  end

  test "finalize sends no delete-batch when nothing finished" do
    consumer = TestConsumer.new
    tuber = attach_fake_tuber(consumer)
    failed = FakeFinalizeJob.new(releases: 0)

    consumer.send(:finalize, [[failed, :retry]])

    assert_empty tuber.delete_batches
    assert_equal Ingest::TubeConsumer::RETRY_DELAY, failed.released_with
  end

  test "a job that came with its stats is buried without asking for them" do
    job = FakeFinalizeJob.new(releases: Ingest::TubeConsumer::MAX_RETRIES, came_with_stats: true)

    capture_bury_report(job)

    assert job.buried, "the release count it came with says it's out of retries"
  end

  def capture_bury_report(job, error = nil)
    reported = nil
    with_stub(Sentry, :capture_message, ->(message, **opts) { reported = [message, opts] }) do
      TestConsumer.new.send(:bury_or_release, job, error)
    end
    reported
  end

  # Tuber keeps the reason with the job, so list-jobs, the settings page and the
  # stuck-schedule alert can say what it failed with.
  test "a job is buried for the error it failed with" do
    job = FakeFinalizeJob.new(releases: Ingest::TubeConsumer::MAX_RETRIES)
    error = SQLite3::BusyException.new("database is locked")

    _message, opts = capture_bury_report(job, error)

    assert_same error, job.bury_reason
    assert_equal "SQLite3::BusyException", opts[:extra][:error_class]
  end

  test "finalize buries each job of a batch for its own error" do
    consumer = TestConsumer.new
    attach_fake_tuber(consumer)
    out = Ingest::TubeConsumer::MAX_RETRIES
    key, type = FakeFinalizeJob.new(releases: out, id: 1), FakeFinalizeJob.new(releases: out, id: 2)

    consumer.send(:finalize, [[key, :retry, KeyError.new], [type, :retry, TypeError.new]])

    assert_equal [KeyError, TypeError], [key, type].map { |job| job.bury_reason.class }
  end

  test "a job under the retry budget is released, not buried" do
    job = FakeFinalizeJob.new(releases: 2)

    assert_nil capture_bury_report(job), "a release is routine — don't alert on it"
    refute job.buried
    assert_equal Ingest::TubeConsumer::RETRY_DELAY, job.released_with
  end

  # A bury is silent data loss: the sender already got its 200, nothing
  # redelivers, and on splat.maintenance the buried job keeps holding its
  # idempotency key so the next run is suppressed too. It has to reach Sentry,
  # and it has to name the body well enough to go and find it.
  test "a job out of retries is buried and reported with something to find it by" do
    job = FakeFinalizeJob.new(
      releases: Ingest::TubeConsumer::MAX_RETRIES,
      body: {project_id: 1, transaction_id: "abc123", payload: {"huge" => "x" * 500}}.to_json
    )

    message, opts = capture_bury_report(job)

    assert job.buried, "out of retries means bury"
    assert_nil job.released_with
    assert_match "splat.test", message
    assert_equal ["ingest", "job_buried", "splat.test"], opts[:fingerprint]
    assert_equal 1, opts[:extra][:project_id]
    assert_equal "abc123", opts[:extra][:transaction_id]
    assert_equal 42, opts[:extra][:job_id]
    refute opts[:extra].key?(:payload), "ids only — the payload is the thing too big to log"
  end

  test "an unparsable body is reported as such rather than losing the report" do
    job = FakeFinalizeJob.new(releases: Ingest::TubeConsumer::MAX_RETRIES, body: "not json")

    _message, opts = capture_bury_report(job)

    assert job.buried
    assert_equal "unparsable", opts[:extra][:body]
  end

  test "a failing report never costs us the bury" do
    job = FakeFinalizeJob.new(releases: Ingest::TubeConsumer::MAX_RETRIES)

    with_stub(Sentry, :capture_message, ->(*, **) { raise "sentry is down" }) do
      assert_nothing_raised { TestConsumer.new.send(:bury_or_release, job) }
    end

    assert job.buried
  end

  # A consumer only sees @stop between reserves, so an idle one takes up to
  # RESERVE_TIMEOUT to stop. Docker kills a container 10s (its default) after
  # TERM, and Ingest::Supervisor kills a child after SHUTDOWN_TIMEOUT: at 30s,
  # every deploy ended with idle consumers killed rather than stopped.
  test "an idle consumer stops well inside Docker's default grace period" do
    assert_operator Ingest::TubeConsumer::RESERVE_TIMEOUT, :<=, 5
    assert_operator Ingest::TubeConsumer::RESERVE_TIMEOUT, :<, Ingest::Supervisor::SHUTDOWN_TIMEOUT
  end

  test "connect_with_retry waits for tuber to come up, then watches the tube" do
    attempts = 0
    client = FakeClient.new
    stub = -> {
      attempts += 1
      raise ::Tuber::NotConnected, "connection refused" if attempts < 3
      client
    }

    consumer = TestConsumer.new
    ok = with_stub(Ingest::Tuber, :consumer_client, stub) do
      consumer.send(:connect_with_retry)
    end

    assert ok, "should report success once connected"
    assert_equal ["splat.test"], client.watched, "should watch its own tube"
    assert_equal 3, attempts, "should keep retrying until tuber answers"
    assert_equal 2, consumer.waits, "should back off between the two failures"
  end

  test "connect_with_retry aborts promptly when asked to stop" do
    consumer = TestConsumer.new
    consumer.stop!

    called = false
    ok = with_stub(Ingest::Tuber, :consumer_client, -> {
      called = true
      FakeClient.new
    }) do
      consumer.send(:connect_with_retry)
    end

    refute ok, "should report it never connected"
    refute called, "should not even attempt a connection once stopping"
  end

  test "reconnect closes the dead client and re-watches on a fresh one" do
    dead = FakeClient.new
    fresh = FakeClient.new
    consumer = TestConsumer.new
    consumer.instance_variable_set(:@client, dead)

    ok = with_stub(Ingest::Tuber, :consumer_client, -> { fresh }) do
      consumer.send(:reconnect)
    end

    assert ok
    assert dead.closed, "should close the dead connection"
    assert_equal ["splat.test"], fresh.watched, "should re-watch on the new connection"
  end
end
