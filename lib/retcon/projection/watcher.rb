# frozen_string_literal: true

module Retcon
  module Projection
    # Extracts target projection keys affected when records of a watched source model change, are tombstoned, or are
    # purged by redaction. Inspects captured pre-purge attributes, live rows, field history and tombstone snapshots so
    # moves (e.g. an Event moving from venue A to venue B) refresh both the old and new keys.
    Watcher = Data.define(:source, :key_spec, :map_keys) do
      def initialize(source:, key_spec:, map_keys: nil)
        raise ArgumentError, 'map_keys must be callable' if map_keys && !map_keys.respond_to?(:call)

        super
      end

      # Map the complete set of previous and current foreign keys together. A parent id is
      # never itself a projection id, even if the tables happen to use overlapping keys.
      def keys_for(record_ids, composite: false, captured: [])
        keys = source_keys(record_ids, composite: composite && !map_keys, captured:)
        mapped(keys)
      end

      def all_keys(composite: false)
        mapped(all_source_keys(composite: composite && !map_keys))
      end

      def mapped(keys)
        return keys unless map_keys && keys.any?

        map_keys.call(keys.uniq).to_a.compact.uniq
      end
      private :mapped

      def source_model
        return source if source.is_a?(Class)

        name = source.to_s
        Retcon.models[name] || Privacy.models[name] || name.safe_constantize
      end

      def source_name = source.is_a?(Class) ? (source.name || source.table_name) : source.to_s

      private

      def source_keys(record_ids, composite:, captured:)
        model = source_model
        return [] if model.nil? || (record_ids.empty? && captured.empty?)

        case key_spec
        when Symbol, String then column_keys(model, record_ids, key_spec.to_s, composite:, captured:)
        when Array then tuple_keys(model, record_ids, key_spec.map(&:to_s), captured:)
        when Proc then proc_keys(model, record_ids, key_spec, composite:, captured:)
        else []
        end
      end

      def all_source_keys(composite:)
        model = source_model
        return [] unless model

        case key_spec
        when Symbol, String
          col = key_spec.to_s
          model.unscoped.pluck(col).compact.uniq
        when Array
          cols = key_spec.map(&:to_s)
          model.unscoped.pluck(*cols).map { |r| Array(r) }.reject { |t| t.any?(&:nil?) }.uniq
        when Proc
          model.unscoped.find_each.flat_map { |rec| normalize_proc_result(key_spec.call(rec.attributes), composite:) }
               .compact.uniq
        else []
        end
      end

      def column_keys(model, record_ids, col, composite:, captured:)
        if !composite && (col == 'id' || col == model.primary_key)
          from_cap = captured.filter_map { |h| h[model.primary_key] || h['id'] }
          return (record_ids + from_cap).compact.uniq
        end

        from_cap = captured.filter_map { |h| h[col] }
        from_live = record_ids.any? ? model.unscoped.where(model.primary_key => record_ids).pluck(col) : []
        from_hist = history_column_values(model, record_ids, col)
        (from_cap + from_live + from_hist).compact.uniq
      end

      def history_column_values(model, record_ids, col)
        return [] unless model < Retcon::Model && record_ids.any?

        caster = model.type_for_attribute(col)
        history = model.retcon_history
        sets = history.where(record_id: record_ids, op: 'set', field: col).filter_map(&:raw_value)
        tombs = history.where(record_id: record_ids, op: 'tombstone').filter_map { |t| t.value&.dig(col) }
        (sets + tombs).filter_map { |v| caster.cast(v) }
      end

      def tuple_keys(model, record_ids, cols, captured:)
        from_cap = captured.map { |h| cols.map { |c| h[c] } }
        from_live = if record_ids.any?
                      model.unscoped.where(model.primary_key => record_ids).pluck(*cols).map { |r| Array(r) }
                    else
                      []
                    end
        from_hist = history_snapshots(model, record_ids).map do |snap|
          cols.map { |c| model.type_for_attribute(c).cast(snap[c]) }
        end
        (from_cap + from_live + from_hist).reject { |tuple| tuple.any?(&:nil?) }.uniq
      end

      def proc_keys(model, record_ids, extractor, composite:, captured:)
        live = record_ids.any? ? model.unscoped.where(model.primary_key => record_ids).map(&:attributes) : []
        snaps = captured + live + history_snapshots(model, record_ids)
        snaps.flat_map { |attrs| normalize_proc_result(extractor.call(attrs), composite:) }.compact.uniq
      end

      def history_snapshots(model, record_ids)
        return [] unless model < Retcon::Model && record_ids.any?

        history = model.retcon_history
        tombs = history.where(record_id: record_ids, op: 'tombstone').filter_map(&:value)
        states = record_ids.filter_map do |rid|
          state = model.retcon_state(rid)
          state && state['attributes'].merge(model.primary_key => rid)
        end
        tombs + states
      end

      def normalize_proc_result(raw, composite:)
        return [] if raw.nil?
        return Array(raw) unless composite

        raw.is_a?(Array) && raw.first.is_a?(Array) ? raw.reject { |t| t.any?(&:nil?) } : [raw]
      end
    end
  end
end
