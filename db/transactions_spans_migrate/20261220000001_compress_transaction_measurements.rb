# Transactions' measurements JSON moves into a zstd blob, the way events and
# logs store their payloads. On Booko's instance it was ~4.5 KB a row, nearly
# all of it query_analysis, and ~90% of the 80 GB transactions table; a
# trained dictionary takes it to ~370 B.
#
# The dictionaries live beside the rows they compress, as on the other two
# databases. Span trees could use them too; today they write plain zstd.
#
# Both new columns stay nullable. That keeps add_column a plain ALTER TABLE ADD
# COLUMN, which only edits the schema; a NOT NULL column without a default makes
# Rails' SQLite adapter copy the whole table instead. Old rows keep their JSON
# column and no blob, and age out with retention, so there is no backfill.
class CompressTransactionMeasurements < ActiveRecord::Migration[8.1]
  def change
    add_column :transactions, :measurements_blob, :binary
    add_column :transactions, :dict_id, :bigint

    create_table :compression_dictionaries do |t|
      t.string :segment, null: false
      t.integer :version, null: false
      t.binary :dict, null: false
      t.datetime :trained_at, null: false
      t.integer :sample_count
      t.float :baseline_ratio
      t.boolean :active, default: false, null: false

      t.timestamps
    end

    add_index :compression_dictionaries, [:segment, :version], unique: true
    add_index :compression_dictionaries, :segment, unique: true, where: "active = 1", name: "index_compression_dictionaries_on_active_segment"

    create_table :dictionary_training_runs do |t|
      t.string :segment, null: false
      t.datetime :ran_at, null: false
      t.integer :samples
      t.float :current_ratio
      t.float :candidate_ratio
      t.float :gain
      t.boolean :promoted, default: false, null: false
      t.integer :promoted_to_version
      t.text :notes
    end

    add_index :dictionary_training_runs, [:segment, :ran_at]
  end
end
