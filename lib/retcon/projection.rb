# frozen_string_literal: true

require 'retcon/projection/watcher'
require 'retcon/projection/model'
require 'retcon/projection/computed'

module Retcon
  # Writes history into live tables (the built-in 1:1 current-state projection) AND coordinates declarative persisted
  # projections: standalone read-model tables (`Retcon::Projection::Model`) and computed columns on versioned models
  # (`Retcon::Model.computed`).
  module Projection
    class << self
      # Registered standalone projection models (Retcon::Projection::Model), by name.
      def models = @models ||= {}

      # Versioned models that declare one or more `computed` columns.
      def computed_models = @computed_models ||= []

      def register_computed(klass)
        computed_models << klass unless computed_models.include?(klass)
      end

      def paused? = Context.state[:projections_paused] == true

      # Defers synchronous projection updates inside the block, coalescing and flushing affected keys once on exit.
      def pause
        return yield if paused?

        Context.state[:projections_paused] = true
        buffer = { touched: Hash.new { |h, m| h[m] = [] }, captured: Hash.new { |h, m| h[m] = [] }, seq: 0 }
        Context.state[:paused_projections] = buffer
        result = yield
        Context.state[:projections_paused] = false
        Context.state[:paused_projections] = nil
        sync_now(buffer[:touched], buffer[:captured], seq: buffer[:seq].positive? ? buffer[:seq] : nil)
        result
      ensure
        if Context.state[:paused_projections].equal?(buffer)
          Context.state[:projections_paused] = false
          Context.state[:paused_projections] = nil
        end
      end

      # Snapshots attributes of records about to be purged so foreign-key watchers still know which parent keys to
      # refresh after live rows and history are scrubbed.
      def capture_before_purge(model, ids)
        return if ids.empty? || (models.empty? && computed_models.empty?)

        store = (Context.state[:captured_purge] ||= Hash.new { |h, m| h[m] = [] })
        live = model.unscoped.where(model.primary_key => ids).map(&:attributes)
        store[model].concat(live)
        return unless model < Retcon::Model

        live_ids = live.map { |a| a[model.primary_key] }
        (ids - live_ids).each do |rid|
          state = model.retcon_state(rid)
          store[model] << state['attributes'].merge(model.primary_key => rid) if state
        end
      end

      def track_instance(record)
        return if computed_models.empty? || record.id.nil?

        (Context.state[:live_instances] ||= {})[[record.class, record.id]] = record
      end

      # Proactively updates synchronous projections and computed columns affected by one or more applied changesets.
      def sync_changesets!(changesets)
        list = Array(changesets).compact
        captured = Context.state.delete(:captured_purge) || {}
        return if (list.empty? && captured.empty?) || Context.state[:projecting]
        return if models.empty? && computed_models.empty?

        touched = touched_in_changesets(list)
        max_seq = list.filter_map(&:applied_seq).max
        dispatch_sync(touched, captured, seq: max_seq)
      end

      def sync_changeset!(changeset)
        return unless changeset

        if Context.open
          (Context.state[:pending_changesets] ||= []) << changeset
        else
          sync_changesets!([changeset])
        end
      end

      def sync_records!(model, ids, seq: nil)
        target_ids = Array(ids).compact.uniq
        return if target_ids.empty? || Context.state[:projecting]
        return if models.empty? && computed_models.empty?

        dispatch_sync({ model => target_ids }, {}, seq:)
      end

      # Advances every `:deferred` standalone projection from its last_seq cursor.
      def catch_up_all!(limit: nil)
        models.values.select { |m| m.projection_definition&.deferred? }.to_h do |m|
          [m.projection_name, m.catch_up!(limit:)]
        end
      end

      # Rebuilds every computed column and every standalone projection table from scratch.
      def rebuild_all!(batch_size: 500)
        counts = computed_models.to_h { |m| [m.name || m.table_name, m.retcon_recompute!(nil, batch_size:)] }
        models.each_value { |m| counts[m.projection_name] = m.rebuild!(batch_size:) }
        counts
      end

      # The digest a live row's versioned fields should have.
      def digest(record)
        fields = record.class.retcon_config.tracked_fields
        Value.digest(fields.to_h { |f| [f, Value.dump(record.read_attribute(f))] })
      end

      # Sets attributes on a live row. Returns the record.
      def update(model, record_id, attributes, seq:, validate: true)
        record = model.unscoped.find_by(model.primary_key => record_id) or
          raise ActiveRecord::RecordNotFound, "#{model.name} #{record_id} isn't live"
        attributes.each { |field, value| record[field] = Value.load(model, field, value) }
        check!(record) if validate
        Context.writing do
          values = attributes.keys.to_h { |f| [f, record.read_attribute(f)] }
          model.unscoped.where(model.primary_key => record_id)
               .update_all(values.merge(retcon_seq: seq, retcon_digest: digest(record), retcon_dirty: false))
        end
        record
      end

      # Puts a row back (or in for the first time) with its id. attributes: every column to set.
      def insert(model, record_id, attributes, seq:, validate: true)
        record = model.new
        attributes.each do |field, value|
          record[field] = Value.load(model, field, value) if model.has_attribute?(field)
        end
        record[model.primary_key] = record_id
        check!(record) if validate
        values = record.attributes.compact.merge('retcon_seq' => seq, 'retcon_digest' => digest(record),
                                                 'retcon_dirty' => false)
        Context.writing { model.insert!(values) }
        record
      end

      def delete(model, record_id)
        Context.writing { model.unscoped.where(model.primary_key => record_id).delete_all }
      end

      def check!(record)
        Context.replaying { raise Invalid, record unless record.valid? }
      end

      private

      def touched_in_changesets(changesets)
        cs_ids = changesets.map(&:id)
        touched = {}
        return touched if cs_ids.empty?

        Retcon.models.each_value do |model|
          ids = model.retcon_history.where(changeset_id: cs_ids).distinct.pluck(:record_id)
          touched[model] = ids if ids.any?
        end
        touched
      end

      def dispatch_sync(touched, captured, seq:)
        if paused?
          buf = Context.state[:paused_projections]
          touched.each { |m, ids| buf[:touched][m].concat(ids) }
          captured.each { |m, snaps| buf[:captured][m].concat(snaps) }
          buf[:seq] = [buf[:seq], seq.to_i].max
          return
        end
        sync_now(touched, captured, seq:)
      end

      def sync_now(touched, captured, seq:)
        return if touched.empty? && captured.empty?

        Context.state[:projecting] = true
        computed_models.each do |klass|
          ids = klass.retcon_computed_ids_for(touched, captured)
          klass.retcon_recompute!(ids) if ids.any?
        end
        models.each_value do |proj|
          defn = proj.projection_definition
          next if !defn || defn.deferred?

          keys = proj.keys_for_changes(touched, captured)
          next if keys.empty?

          defn.on_demand? ? proj.invalidate!(keys) : proj.refresh!(keys, seq:)
        end
      ensure
        Context.state[:projecting] = false
      end
    end
  end
end
