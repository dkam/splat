module Compression
  # Concern that gives a model a JSON attribute transparently backed by a
  # compressed blob column (`payload_blob BLOB` by default) + `dict_id BIGINT
  # NULL`.
  #
  # Usage:
  #   class Event < IssuesEventsRecord
  #     include Compression::CompressedJson
  #     compressed_json :payload,
  #       db: :issues_events,
  #       table: "events",
  #       platform: :platform   # method that returns the segment key, or nil
  #   end
  #
  #   class Transaction < TransactionsSpansRecord
  #     include Compression::CompressedJson
  #     compressed_json :measurements,
  #       db: :transactions_spans, table: "transactions",
  #       blob: :measurements_blob,
  #       fallback: :measurements   # the plain JSON column rows used to carry
  #   end
  #
  # `fallback` names a column read when a row has no blob: rows written before
  # the attribute was compressed keep their plain value there until retention
  # takes them. Writes always go to the blob and clear it.
  #
  # Reader is lazy: the blob is only decompressed on first access.
  # Writer stashes the value in memory; the encode happens in a before_save,
  # so there's exactly one INSERT and no follow-up UPDATE.
  #
  # The reader and writer are defined in a module the model includes, so a
  # model can wrap them and call super (Transaction turns nil into {}).
  module CompressedJson
    extend ActiveSupport::Concern

    included do
      class_attribute :_compressed_json_config, instance_accessor: false
      before_save :_encode_compressed_json
    end

    # Drop the memoized value so a reloaded record reads its blob back from the
    # row rather than serving what was assigned before the save. Without this,
    # `record.reload.payload` returns the in-memory object — which round-trips
    # through JSON differently than it reads (symbol keys become strings, Time
    # becomes String), so a reloaded record disagrees with a freshly-found one.
    def reload(*)
      @_compressed_json_decoded = nil
      @_compressed_json_pending = nil
      super
    end

    class_methods do
      def compressed_json(name, db:, table:, platform: nil, blob: :payload_blob, fallback: nil)
        self._compressed_json_config = {
          name: name, db: db, table: table, platform: platform, blob: blob, fallback: fallback
        }

        accessors = Module.new do
          define_method(name) do
            @_compressed_json_decoded ||= {}
            return @_compressed_json_decoded[name] if @_compressed_json_decoded.key?(name)
            stored = self[blob]
            @_compressed_json_decoded[name] =
              if stored
                Compression::Codec.decode_json(stored, db: db, dict_id: dict_id)
              elsif fallback
                self[fallback]
              end
          end

          define_method("#{name}=") do |value|
            @_compressed_json_decoded ||= {}
            @_compressed_json_decoded[name] = value
            @_compressed_json_pending ||= {}
            @_compressed_json_pending[name] = true
          end
        end
        include accessors
      end
    end

    private

    def _encode_compressed_json
      cfg = self.class._compressed_json_config
      return unless cfg
      pending = @_compressed_json_pending
      return unless pending && pending[cfg[:name]]

      value = @_compressed_json_decoded[cfg[:name]]
      platform_value = cfg[:platform] ? send(cfg[:platform]) : nil
      chosen = Compression::DictChooser.choose(
        db: cfg[:db],
        table: cfg[:table],
        project_id: respond_to?(:project_id) ? project_id : nil,
        platform: platform_value
      )

      self[cfg[:blob]] = value.nil? ? nil :
        Compression::Codec.encode(value.to_json, db: cfg[:db], dict_id: chosen)
      self.dict_id = chosen
      self[cfg[:fallback]] = nil if cfg[:fallback]
      pending[cfg[:name]] = false
    end
  end
end
