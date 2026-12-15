# frozen_string_literal: true

require "test_helper"

class Ingest::BuriedSchedulesTest < ActiveSupport::TestCase
  BURIED_AT = Time.utc(2026, 12, 16, 18, 30)
  Held = Struct.new(:id, :state)
  Job = Struct.new(:stats)
  JobStats = Struct.new(:bury_reason, :buried_at)
  ScheduleStats = Struct.new(:buried_streak)

  # A tuber connection, as far as BuriedSchedules asks it: what each idp: key
  # names, the job it names, and how many fires in a row each entry has lost.
  # With +old+ it's one from before stats-idp (0.23).
  class FakeTuber
    def initialize(held: {}, jobs: {}, streaks: {}, old: false)
      @held, @jobs, @streaks, @old = held, jobs, streaks, old
    end

    def tubes = self

    def jobs = self

    def schedules = self

    def [](_tube) = self

    def stats_idp(key)
      raise ::Tuber::UnknownCommandError.new("UNKNOWN_COMMAND", "stats-idp") if @old
      @held[key]
    end

    def find(id) = @jobs[id]

    def stats(_owner, name) = ScheduleStats.new(@streaks.fetch(name, 0))
  end

  setup { Ingest::BuriedSchedules.reset! }
  teardown { Ingest::BuriedSchedules.reset! }

  def on(tuber, &)
    with_stub(Ingest::Tuber, :with_producer, ->(&work) { work.call(tuber) }, &)
  end

  def buried(reason: "timeout", skipped: 0, id: 42)
    FakeTuber.new(held: {"data_retention" => Held.new(id, "buried")},
      jobs: {id => Job.new(JobStats.new(reason, BURIED_AT))}, streaks: {"data_retention" => skipped})
  end

  def reports
    sent = []
    with_stub(Sentry, :capture_message, ->(message, **opts) { sent << [message, opts] }) { yield }
    sent
  end

  test "finds an entry whose key a buried job holds, before it has lost a run" do
    stuck = on(buried) { Ingest::BuriedSchedules.find }

    assert_equal ["data_retention"], stuck.map { |s| s.entry.name }
    assert_equal [42, "timeout", BURIED_AT, 0], stuck.first.to_h.values_at(:job_id, :reason, :buried_at, :skipped)
  end

  test "a job that's queued, running or just done isn't stuck" do
    %w[ready reserved delayed deleted].each do |state|
      tuber = FakeTuber.new(held: {"data_retention" => Held.new(42, state)})
      assert_empty on(tuber) { Ingest::BuriedSchedules.find }, state
    end
  end

  test "a buried job kicked or deleted before it's looked up isn't stuck" do
    tuber = FakeTuber.new(held: {"data_retention" => Held.new(42, "buried")}, jobs: {})

    assert_empty on(tuber) { Ingest::BuriedSchedules.find }
  end

  test "on a tuber without stats-idp an entry is stuck once it has lost a run" do
    assert_empty on(FakeTuber.new(old: true)) { Ingest::BuriedSchedules.find }

    stuck = on(FakeTuber.new(old: true, streaks: {"wal_checkpoint" => 2})) { Ingest::BuriedSchedules.find }
    assert_equal [["wal_checkpoint", nil, 2]], stuck.map { |s| [s.entry.name, s.job_id, s.skipped] }
  end

  test "not being able to ask tuber isn't the same as nothing being stuck" do
    with_stub(Ingest::Tuber, :with_producer, -> { raise Errno::ECONNREFUSED }) do
      assert_nil Ingest::BuriedSchedules.find
    end
  end

  test "reports a stuck entry with the reason and what to kick" do
    (message, opts), *others = reports { on(buried) { Ingest::BuriedSchedules.report } }

    assert_empty others
    assert_match(/\AScheduled job data_retention is not running: .*splat\.maintenance \(lost too often: its worker went quiet/, message)
    assert_equal ["scheduler", "suppressed_by_buried", "data_retention"], opts[:fingerprint]
    assert_equal :error, opts[:level]
    assert_equal({entry: "data_retention", tube: "splat.maintenance", buried_job_id: 42, reason: "timeout",
                  buried_at: "2026-12-16T18:30:00Z", runs_skipped: 0}, opts[:extra])
  end

  test "reports once while nothing changes, then again for each run lost" do
    sweeps = [0, 0, 0, 1, 1, 2]
    sent = reports { sweeps.each { |n| on(buried(skipped: n)) { Ingest::BuriedSchedules.report } } }

    assert_equal [0, 1, 2], sent.map { |_, opts| opts[:extra][:runs_skipped] }
  end

  test "an outage of tuber doesn't make it report again, but a second bury does" do
    sent = reports do
      on(buried) { Ingest::BuriedSchedules.report }
      with_stub(Ingest::Tuber, :with_producer, -> { raise Errno::ECONNREFUSED }) { Ingest::BuriedSchedules.report }
      on(buried) { Ingest::BuriedSchedules.report }
      on(FakeTuber.new) { Ingest::BuriedSchedules.report }
      on(buried) { Ingest::BuriedSchedules.report }
    end

    assert_equal 2, sent.size
  end

  test "a failing report doesn't reach the sweep it runs in" do
    with_stub(Sentry, :capture_message, ->(*, **) { raise "no" }) do
      assert_nothing_raised { on(buried) { Monitors::EvaluateJob.new.perform } }
    end
  end

  test "the monitor sweep reports" do
    assert_equal 1, reports { on(buried) { Monitors::EvaluateJob.new.perform } }.size
  end

  test "an error's class reads as a failure, and no reason says nothing" do
    stuck = on(buried(reason: "SQLite3::BusyException")) { Ingest::BuriedSchedules.find }.first
    assert_equal "failed with SQLite3::BusyException", stuck.why
    assert_nil stuck.with(reason: nil).why
  end
end
