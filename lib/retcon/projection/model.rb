# frozen_string_literal: true

module Retcon
  module Projection
    # Persistent applied_seq watermark row in `retcon_projections` (create_retcon_projections).
    class Cursor < ActiveRecord::Base
      self.table_name = 'retcon_projections'
      self.primary_key = 'name'

      class << self
        def available? = Retcon.connection.data_source_exists?(table_name)

        def seq_for(projection_name)
          return 0 unless available?

          where(name: projection_name).pick(:last_seq) || 0
        end

        def advance!(projection_name, seq, rebuilt_at: nil)
          return unless available?

          now = Time.current
          existing = find_by(name: projection_name)
          attrs = { 'name' => projection_name, 'last_seq' => seq, 'updated_at' => now,
                    'created_at' => existing&.created_at || now,
                    'rebuilt_at' => rebuilt_at || existing&.rebuilt_at }
          upsert(attrs, unique_by: :name)
        end
      end
    end

    # Declarative configuration of a standalone persisted projection model.
    class Definition
      MODES = %i[sync deferred on_demand].freeze

      attr_reader :model, :mode, :key_columns, :backup, :allow_unshredded_backup, :note, :watchers,
                  :scopes_proc, :compute_proc

      def initialize(model, mode: :sync, key: nil, backup: true, allow_unshredded_backup: false, note: nil,
                     scopes: nil)
        sym = mode.to_sym
        raise ArgumentError, 'projection mode must be :sync, :deferred or :on_demand' unless MODES.include?(sym)
        raise ArgumentError, 'projection backup must be true or false' unless [true, false].include?(backup)

        @model = model
        @mode = sym
        @key_columns = Array(key || default_model_key(model)).map(&:to_s)
        @backup = backup
        @allow_unshredded_backup = allow_unshredded_backup
        @note = note
        @watchers = []
        @scopes_proc = scopes
        @compute_proc = nil
      end

      def composite_key? = @key_columns.size > 1

      def sync? = @mode == :sync

      def on_demand? = @mode == :on_demand

      def deferred? = @mode == :deferred

      def watches(source, key: :id, map_keys: nil, &block)
        @watchers << Watcher.new(source:, key_spec: block || key, map_keys:)
      end

      def scopes(&block)
        @scopes_proc = block
      end

      # Expand the complete batch of old and new watcher keys to dependent projection keys.
      def expand_keys(&block)
        @expand_keys = block
      end

      def affected_keys(keys)
        return keys if keys.empty? || !@expand_keys

        (keys + @expand_keys.call(keys.uniq)).uniq
      end

      def compute(&block)
        @compute_proc = block
      end

      def validate!
        raise ArgumentError, "#{@model.name || 'Model'} projection needs a compute block" unless @compute_proc
        raise ArgumentError, "#{@model.name || 'Model'} projection needs at least one watches rule" if @watchers.empty?
      end

      private

      def default_model_key(model)
        model.primary_key || :id
      rescue ArgumentError
        :id
      end
    end

    # Turns an Active Record table into a persisted, rebuildable projection of one or more versioned models.
    module Model
      extend ActiveSupport::Concern

      included do
        class_attribute :projection_definition, instance_accessor: false
        Projection.models[name] = self if name
      end

      class_methods do
        def projection(mode: :sync, key: nil, backup: true, allow_unshredded_backup: false, note: nil,
                       scopes: nil, &block)
          defn = Definition.new(self, mode:, key:, backup:, allow_unshredded_backup:, note:, scopes:)
          defn.instance_eval(&block) if block
          defn.validate!
          self.projection_definition = defn
          Projection.models[name] = self if name
          self
        end

        def projection_name = name || table_name

        def cursor_seq = Cursor.seq_for(projection_name)

        # How many applied changesets wait past this projection's watermark cursor.
        def lag
          Changeset.applied.where('applied_seq > ?', cursor_seq).count
        end

        # Cache misses and invalidations take the same transaction lock, including when the row is absent.
        def fetch_projection!(key)
          defn = require_projection!
          raise ArgumentError, 'fetch_projection! requires an on-demand projection' unless defn.on_demand?

          key = cast_key(key, defn)
          raise ArgumentError, 'invalid projection key' if key.nil?

          attrs = key_attributes(defn, key)
          uncached do
            find_by(attrs) || transaction do
              lock_projection_key(key)
              find_by(attrs) || begin
                persist_projected_key(defn, key, current_head_seq, Time.current)
                find_by(attrs)
              end
            end
          end
        end

        def invalidate!(keys)
          defn = require_projection!
          transaction do
            normalize_keys(keys, defn).sort_by(&:to_s).sum do |key|
              lock_projection_key(key)
              unscoped.where(key_attributes(defn, key)).delete_all
            end
          end
        end

        # Recomputes and persists (or deletes, when compute returns nil) the given projection keys.
        def refresh!(keys, seq: nil)
          defn = require_projection!
          unique = normalize_keys(keys, defn)
          return 0 if unique.empty?

          stamp = seq || current_head_seq
          now = Time.current
          if defn.on_demand?
            transaction do
              unique.sort_by(&:to_s).each do |key|
                lock_projection_key(key)
                persist_projected_key(defn, key, stamp, now)
              end
            end
          else
            unique.each { |key| persist_projected_key(defn, key, stamp, now) }
          end
          Cursor.advance!(projection_name, stamp) if defn.sync? && seq
          unique.size
        end

        # Advances this projection from its last_seq watermark across applied changesets (for mode: :deferred).
        def catch_up!(limit: nil)
          defn = require_projection!
          from_seq = cursor_seq
          scope = Changeset.applied.where('applied_seq > ?', from_seq).order(:applied_seq)
          scope = scope.limit(limit) if limit
          sets = scope.to_a
          return { changesets: 0, refreshed: 0, last_seq: from_seq } if sets.empty?

          last_seq = sets.last.applied_seq
          keys = defn.affected_keys(keys_from_changeset_ids(defn, sets.map(&:id)))
          keys += existing_keys(defn) if sets.any? { |cs| cs.kind == 'redaction' }
          refreshed = refresh!(keys, seq: last_seq)
          Cursor.advance!(projection_name, last_seq)
          { changesets: sets.size, refreshed:, last_seq: }
        end

        # Rebuilds the entire projection table from scratch, deleting stale rows and advancing its cursor.
        def rebuild!(batch_size: 500)
          defn = require_projection!
          head_seq = current_head_seq
          existing = existing_keys(defn)
          candidates = (candidate_keys(defn) + existing).uniq
          candidates.each_slice(batch_size) { |slice| refresh!(slice, seq: head_seq) }
          Cursor.advance!(projection_name, head_seq, rebuilt_at: Time.current)
          unscoped.count
        end

        # Checks persisted rows against fresh compute(key): returns [[key, field, persisted, expected], ...].
        def verify(sample: 100)
          defn = require_projection!
          unscoped.order(Arel.sql('random()')).limit(sample).flat_map { |row| verify_row(defn, row) }
        end

        def keys_for_changes(touched_by_model, captured_by_model = {})
          defn = require_projection!
          keys = defn.watchers.flat_map do |watcher|
            src = watcher.source_model
            next [] unless src

            ids = touched_by_model.fetch(src, [])
            cap = captured_by_model.fetch(src, [])
            watcher.keys_for(ids, composite: defn.composite_key?, captured: cap)
          end
          defn.affected_keys(keys)
        end

        private

        def lock_projection_key(key)
          token = Digest::SHA256.digest(JSON.generate([table_name, key])).unpack1('q>')
          connection.execute("SELECT pg_advisory_xact_lock(#{token})")
        end

        def require_projection!
          projection_definition or raise Error, "#{name} has no projection block"
        end

        def current_head_seq = Changeset.applied.maximum(:applied_seq) || 0

        def normalize_keys(keys, defn)
          list = wrap_key_list(keys, defn)
          list.filter_map { |k| cast_key(k, defn) }.uniq
        end

        def wrap_key_list(keys, defn)
          return [] if keys.nil?
          return Array(keys) unless defn.composite_key?
          return [] if keys == []

          keys.is_a?(Array) && keys.first.is_a?(Array) ? keys : [keys]
        end

        def cast_key(key, defn)
          if defn.composite_key?
            tuple = Array(key)
            return nil if tuple.size != defn.key_columns.size || tuple.any?(&:nil?)

            defn.key_columns.zip(tuple).map { |col, val| type_for_attribute(col).cast(val) }
          else
            key.nil? ? nil : type_for_attribute(defn.key_columns.first).cast(key)
          end
        end

        def key_attributes(defn, key)
          defn.composite_key? ? defn.key_columns.zip(key).to_h : { defn.key_columns.first => key }
        end

        def persist_projected_key(defn, key, seq, now)
          key_hash = key_attributes(defn, key)
          computed = defn.compute_proc.call(key)
          if computed.nil?
            unscoped.where(key_hash).delete_all
            return
          end
          payload = build_upsert_payload(key_hash, computed, seq, now)
          upsert(payload, unique_by: defn.key_columns.map(&:to_sym))
        end

        def build_upsert_payload(key_hash, computed, seq, now)
          cols = column_names
          payload = computed.transform_keys(&:to_s).merge(key_hash)
          payload['retcon_seq'] = seq if cols.include?('retcon_seq')
          payload['updated_at'] = now if cols.include?('updated_at')
          if cols.include?('created_at') && !payload.key?('created_at')
            payload['created_at'] = unscoped.where(key_hash).pick(:created_at) || now
          end
          payload
        end

        def keys_from_changeset_ids(defn, changeset_ids)
          defn.watchers.flat_map do |watcher|
            src = watcher.source_model
            next [] unless src && src < Retcon::Model

            ids = src.retcon_history.where(changeset_id: changeset_ids).distinct.pluck(:record_id)
            watcher.keys_for(ids, composite: defn.composite_key?)
          end
        end

        def candidate_keys(defn)
          raw = if defn.scopes_proc
                  defn.scopes_proc.call
                else
                  defn.watchers.flat_map { |w| w.all_keys(composite: defn.composite_key?) }
                end
          normalize_keys(raw, defn)
        end

        def existing_keys(defn)
          rows = unscoped.pluck(*defn.key_columns)
          defn.composite_key? ? rows.map { |r| Array(r) } : rows
        end

        def verify_row(defn, row)
          key = if defn.composite_key?
                  defn.key_columns.map { |c| row.read_attribute(c) }
                else
                  row.read_attribute(defn.key_columns.first)
                end
          expected = defn.compute_proc.call(key)
          return [[key, nil, 'persisted', nil]] if expected.nil?

          expected.transform_keys(&:to_s).filter_map do |col, val|
            live = Value.dump(row.read_attribute(col))
            exp = Value.dump(type_for_attribute(col).cast(val))
            [key, col, live, exp] unless Value.same?(live, exp)
          end
        end
      end
    end
  end
end
