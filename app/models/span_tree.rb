# frozen_string_literal: true

# One compressed JSON blob per transaction holding its whole span tree. Replaces
# the per-span `spans` rows: a transaction's ~55 spans serialize to a single blob
# that zstd-compresses ~10x (repeated keys/ops + ingest-normalized SQL collapse to
# backreferences).
#
# Written with the active "span_trees" dictionary, which takes a further 40% or so
# off plain zstd: on Booko's instance 1,750 bytes a tree became 1,010. A tree
# decodes with the dictionary its own dict_id names, and nil means plain zstd:
# every tree from before there was a dictionary, and a new instance's until
# DictDriftJob trains its first.
class SpanTree < TransactionsSpansRecord
  DB = :transactions_spans

  # tree: { "trace_id" => ..., "spans" => [ {span hash}, ... ] } — the shape
  # produced by Ingest::TransactionConsumer#build_span_tree and decoded by
  # Span::Node.from_tree.
  def self.create_from_tree!(project_id:, transaction_id:, timestamp:, tree:, span_count:, spans_truncated:)
    dict_id = Compression::DictChooser.choose(db: DB, table: table_name, project_id: project_id)
    create!(
      project_id: project_id,
      transaction_id: transaction_id,
      timestamp: timestamp,
      payload_blob: Compression::Codec.encode(tree.to_json, db: DB, dict_id: dict_id),
      dict_id: dict_id,
      span_count: span_count,
      spans_truncated: spans_truncated
    )
  end

  # Decoded tree hash (string keys), or nil if there's no blob. Memoized.
  def tree
    @tree ||= Compression::Codec.decode_json(payload_blob, db: DB, dict_id: dict_id)
  end
end
