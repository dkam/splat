require "test_helper"

class Ingest::TransactionConsumerTest < ActiveSupport::TestCase
  setup do
    @project = projects(:one)
    @consumer = Ingest::TransactionConsumer.new
    @tuber = attach_fake_tuber(@consumer)
  end

  # Stub tuber job: process_batch reads .body, and finalize deletes it by .id.
  def job_for(transaction_id:, spans:, environment: nil, name: "ProductsController#show", op: "http.server")
    payload = {
      "transaction" => name,
      "start_timestamp" => 1_700_000_000.0,
      "timestamp" => 1_700_000_000.5,
      "contexts" => {"trace" => {"op" => op, "trace_id" => "trace-abc", "span_id" => "root"}},
      "spans" => spans
    }
    payload["environment"] = environment if environment
    body = {"project_id" => @project.id, "transaction_id" => transaction_id, "payload" => payload}.to_json
    @job_ids = (@job_ids || 0) + 1
    Struct.new(:id, :body).new(@job_ids, body)
  end

  def sample_spans(n = 3)
    (1..n).map do |i|
      {
        "span_id" => "s#{i}", "parent_span_id" => "root", "op" => "db.sql.active_record",
        "description" => "SELECT * FROM products WHERE id = #{i}",
        "start_timestamp" => 1_700_000_000.1, "timestamp" => 1_700_000_000.2
      }
    end
  end

  test "first delivery writes one span_tree blob and no legacy span rows" do
    job = job_for(transaction_id: "txn-1", spans: sample_spans(3))

    assert_difference -> { SpanTree.count }, 1 do
      assert_no_difference -> { Span.count } do
        @consumer.send(:process_batch, [job])
      end
    end

    tree = SpanTree.find_by(project_id: @project.id, transaction_id: "txn-1")
    assert_equal 4, tree.span_count, "root span + 3 children"
    refute tree.spans_truncated
    assert_equal "trace-abc", tree.tree["trace_id"]
  end

  test "redelivery of the same transaction does not write a second span_tree" do
    spans = sample_spans(2)
    @consumer.send(:process_batch, [job_for(transaction_id: "txn-dup", spans: spans)])

    assert_no_difference -> { SpanTree.count } do
      @consumer.send(:process_batch, [job_for(transaction_id: "txn-dup", spans: spans)])
    end
  end

  # sentry-python, sentry-go and sentry-dotnet send span times as ISO 8601
  # strings, which sorted as the year they start with.
  test "spans sent with string timestamps are kept in the order they started" do
    later = {"span_id" => "later", "parent_span_id" => "root", "op" => "db.sql.query", "description" => "SELECT 2",
             "start_timestamp" => "2023-11-14T22:13:20.300Z", "timestamp" => "2023-11-14T22:13:20.400Z"}
    earlier = later.merge("span_id" => "earlier", "description" => "SELECT 1",
      "start_timestamp" => "2023-11-14T22:13:20.100Z", "timestamp" => "2023-11-14T22:13:20.200Z")

    @consumer.send(:process_batch, [job_for(transaction_id: "txn-iso", spans: [later, earlier])])

    tree = SpanTree.find_by!(project_id: @project.id, transaction_id: "txn-iso").tree
    assert_equal ["root", "earlier", "later"], tree["spans"].map { it["span_id"] }
  end

  test "spans beyond the cap are truncated and flagged" do
    job = job_for(transaction_id: "txn-cap", spans: sample_spans(Transaction::SPAN_CAP + 5))
    @consumer.send(:process_batch, [job])

    tree = SpanTree.find_by(transaction_id: "txn-cap")
    assert_equal Transaction::SPAN_CAP + 1, tree.span_count, "root + capped children"
    assert tree.spans_truncated
  end

  test "round-trips through Span.for_transaction as Span::Node" do
    @consumer.send(:process_batch, [job_for(transaction_id: "txn-rt", spans: sample_spans(2))])

    nodes = Span.for_transaction("txn-rt", project_id: @project.id)
    assert nodes.all? { |n| n.is_a?(Span::Node) }
    assert_equal "http.server", nodes.first.op, "root span first"
    assert(nodes.any? { |n| n.op == "db.sql.active_record" })
    assert_equal "trace-abc", nodes.first.trace_id
  end

  test "processing a new transaction records its environment facet" do
    Facet.where(project_id: @project.id).delete_all
    Facet.reset_throttle!

    @consumer.send(:process_batch, [job_for(transaction_id: "txn-env", spans: [], environment: "production")])

    assert_equal %w[production], Facet.values_for(@project.id, :transaction, :environment)
  end

  test "processing a job records its name as a job, and a request records nothing" do
    Facet.where(project_id: @project.id).delete_all
    Facet.reset_throttle!

    @consumer.send(:process_batch, [
      job_for(transaction_id: "txn-job", spans: [], name: "CoverDownloadJob", op: "queue.process"),
      job_for(transaction_id: "txn-web", spans: [])
    ])

    lookup = TransactionKind.lookup(@project.id)
    assert_equal %w[CoverDownloadJob], lookup.job_names
    assert_equal "web", lookup.kind_of("ProductsController#show")
  end

  test "build_span_tree hoists trace_id and uses ts/end_ts keys" do
    rows = @consumer.send(:build_span_rows,
      Transaction.new(project_id: @project.id, transaction_id: "x", timestamp: Time.current),
      {"contexts" => {"trace" => {"trace_id" => "tr", "span_id" => "root"}},
       "spans" => sample_spans(1)})
    tree = @consumer.send(:build_span_tree, rows)

    assert_equal "tr", tree["trace_id"]
    span = tree["spans"].first
    assert span.key?("ts"), "on-disk key is ts (decoded by Span::Node.from_tree)"
    assert span.key?("end_ts")
    refute span.key?("timestamp")
  end
end
