# frozen_string_literal: true

require "test_helper"

class Ingest::ForwardConsumerTest < ActiveSupport::TestCase
  # Minimal stand-in for a tuber-gem job. process_batch needs #body, and
  # finalize deletes it by #id; a bury or a release is recorded. No #delete:
  # a finished job goes in a delete-batch, never one at a time.
  class FakeJob
    attr_reader :id, :body, :finalized

    def initialize(body, id: 7)
      @id = id
      @body = body
      @finalized = nil
    end

    def bury(**) = @finalized = :bury
    def release(**) = @finalized = :release
  end

  setup do
    @project = projects(:one)
    @consumer = Ingest::ForwardConsumer.new
    @tuber = attach_fake_tuber(@consumer)
  end

  test "delivers to each DSN and deletes the job" do
    job = FakeJob.new(JSON.generate(
      project_id: @project.id,
      body: Base64.strict_encode64("raw-envelope"),
      content_type: "application/x-sentry-envelope",
      dsns: ["https://k@a.example/1", "https://k@b.example/2"]
    ))

    calls = capture_deliveries { @consumer.send(:process_batch, [job]) }

    assert_equal 2, calls.size
    assert_equal ["https://k@a.example/1", "https://k@b.example/2"], calls.map { |c| c[:dsn] }
    assert_equal "raw-envelope", calls.first[:raw_body]
    assert_equal @project.id, calls.first[:project].id
    assert_equal [job.id], @tuber.deleted_ids
    assert_nil job.finalized
  end

  test "drops (deletes) a job for a missing project without delivering" do
    job = FakeJob.new(JSON.generate(
      project_id: 999_999,
      body: Base64.strict_encode64("raw"),
      dsns: ["https://k@a.example/1"]
    ))

    calls = capture_deliveries { @consumer.send(:process_batch, [job]) }

    assert_empty calls
    assert_equal [job.id], @tuber.deleted_ids
    assert_nil job.finalized
  end

  test "deletes a malformed job rather than cycling it forever" do
    job = FakeJob.new("not json")

    capture_deliveries { @consumer.send(:process_batch, [job]) }

    assert_equal [job.id], @tuber.deleted_ids
    assert_nil job.finalized
  end

  private

  def capture_deliveries
    calls = []
    recorder = lambda do |raw_body, dsn:, project:, content_type: nil|
      calls << {raw_body: raw_body, dsn: dsn, project: project, content_type: content_type}
      true
    end
    with_stub(EnvelopeForwarder, :deliver, recorder) { yield }
    calls
  end
end
