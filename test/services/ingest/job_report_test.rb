require "test_helper"

class Ingest::JobReportTest < ActiveSupport::TestCase
  Job = Struct.new(:id, :reserve_stats)

  # Runs the block with SelfLog recorded as [level, message, attributes].
  def logged
    lines = []
    record = ->(level) { ->(message, **attributes) { lines << [level, message, attributes] } }
    info, warn = record.call(:info), record.call(:warn)
    with_stub(SelfLog, :info, info) { with_stub(SelfLog, :warn, warn) { yield } }
    lines
  end

  def job(**stats) = Job.new(7, stats.empty? ? nil : ::Tuber::StatStruct.from_hash(stats.transform_keys(&:to_s)))

  BODY = {"class" => "Maintenance::RetentionJob", "schedule" => "data_retention"}

  test "says a job started and finished, and returns what it did" do
    result = nil
    lines = logged { result = Ingest::JobReport.run(job, BODY) { :done } }

    assert_equal :done, result
    assert_equal [:info, :info], lines.map(&:first)
    assert_equal "[data_retention] started", lines.first[1]
    assert_match(/\A\[data_retention\] finished in [\d.]+s\z/, lines.last[1])
    assert_equal({job: "data_retention", job_class: "Maintenance::RetentionJob", job_id: 7}, lines.last[2].slice(:job, :job_class, :job_id))
    assert_equal 0, lines.last[2][:slow_statements]
  end

  test "says when tuber has given the job out before" do
    lines = logged { Ingest::JobReport.run(job(reserves: 3, loss_streak: 2), BODY) { nil } }

    assert_equal "[data_retention] started (attempt 3, lost 2 in a row)", lines.first[1]
    assert_equal({attempt: 3, loss_streak: 2}, lines.first[2].slice(:attempt, :loss_streak))
  end

  test "a tuber too old to count losses doesn't stop the job" do
    ran = false
    logged { Ingest::JobReport.run(job(reserves: 1), BODY) { ran = true } }

    assert ran
  end

  test "each statement over the limit is reported with its SQL" do
    lines = logged do
      Ingest::JobReport.run(job, BODY, slow_statement: 0) { Project.connection.select_value("SELECT 42 AS answer") }
    end

    slow = lines.select { |level, *| level == :warn }
    assert_includes slow.map { |_, _, attributes| attributes[:sql] }, "SELECT 42 AS answer"
    assert_match(/slow statement\(s\), the longest/, lines.last[1])
  end

  test "thousands of slow statements don't log a line each" do
    lines = logged do
      Ingest::JobReport.run(job, BODY, slow_statement: 0) { 50.times { Project.connection.select_value("SELECT 1") } }
    end

    assert_equal Ingest::JobReport::MAX_STATEMENTS, lines.count { |level, *| level == :warn }
    assert_operator lines.last[2][:slow_statements], :>=, 50
  end

  test "another thread's statements aren't this job's" do
    lines = logged do
      Ingest::JobReport.run(job, BODY, slow_statement: 0) do
        Thread.new { ActiveSupport::Notifications.instrument("sql.active_record", sql: "SELECT 'theirs'") { nil } }.join
      end
    end

    assert_empty lines.select { |level, *| level == :warn }
  end

  test "a job that raises is reported, and still raises" do
    lines = logged do
      assert_raises(RuntimeError) { Ingest::JobReport.run(job, BODY) { raise "disk on fire" } }
    end

    assert_equal :warn, lines.last[0]
    assert_match(/failed after .*RuntimeError: disk on fire/, lines.last[1])
    assert_equal "RuntimeError", lines.last[2][:error_class]
  end
end
