require "test_helper"

class SpanTreeTest < ActiveSupport::TestCase
  TREE = {"trace_id" => "tr-1", "spans" => [
    {"span_id" => "s1", "parent_span_id" => nil, "op" => "http.server", "status" => "ok",
     "description" => "GET /", "ts" => "2026-06-25T10:00:00.000Z", "end_ts" => "2026-06-25T10:00:00.120Z",
     "depth" => 0, "sequence" => 0, "tags" => {}, "data" => {}}
  ]}.freeze

  setup do
    @project = projects(:one)
    Compression::DictStore.reset!
  end

  teardown { Compression::DictStore.reset! }

  def create_tree(transaction_id)
    SpanTree.create_from_tree!(
      project_id: @project.id, transaction_id: transaction_id, timestamp: Time.current,
      tree: TREE, span_count: 1, spans_truncated: false
    )
  end

  test "create_from_tree! round-trips the tree through plain zstd before there's a dictionary" do
    st = create_tree("txn-st")

    assert_nil st.dict_id
    assert st.payload_blob.bytesize.positive?
    assert_equal TREE, SpanTree.find(st.id).tree, "blob decodes back to the exact tree"
  end

  test "create_from_tree! writes with the active dictionary, and older trees still read" do
    plain = create_tree("txn-plain")
    # Any text works as a dictionary; this one is the tree itself.
    dict = Compression::TransactionsSpansDict.create!(segment: "span_trees", version: 1, dict: TREE.to_json,
      trained_at: Time.current, active: true)
    Compression::DictStore.reset!

    st = create_tree("txn-dict")

    assert_equal dict.id, st.dict_id
    assert_operator st.payload_blob.bytesize, :<, plain.payload_blob.bytesize
    assert_equal TREE, SpanTree.find(st.id).tree
    assert_equal TREE, SpanTree.find(plain.id).tree
  end

  test "a transactions dictionary isn't used for span trees" do
    Compression::TransactionsSpansDict.create!(segment: "transactions", version: 1, dict: "x" * 100,
      trained_at: Time.current, active: true)
    Compression::DictStore.reset!

    assert_nil create_tree("txn-other").dict_id
  end
end
