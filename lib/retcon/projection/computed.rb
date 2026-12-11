# frozen_string_literal: true

module Retcon
  module Projection
    # Declarative computed columns persisted directly on a versioned live table (Retcon::Model). Computed columns are
    # automatically ignored by versioning (so they never cause circular history or field conflicts) and written inside
    # Context.writing (so the dirty trigger never flags them as untracked drift).
    module Computed
      extend ActiveSupport::Concern

      Field = Data.define(:column, :watchers, :compute_proc)

      included do
        class_attribute :retcon_computed_fields, instance_accessor: false, default: {}
      end

      class_methods do
        # Declares a proactively computed column persisted on this model's live table:
        #   computed(:search_text) { |venue| [venue.name, venue.phone].compact.join(' ').downcase }
        #   computed(:next_event_at, watches: { Event => :venue_id }) { |v| v.events.minimum(:starts_at) }
        def computed(column, watches: nil, &block)
          raise ArgumentError, "computed #{column} needs a block" unless block

          col = column.to_s
          retcon_config.ignore(col)
          retcon_config.reset!
          watchers = [Watcher.new(source: self, key_spec: :id), *parse_computed_watchers(watches)]
          self.retcon_computed_fields = retcon_computed_fields.merge(
            col => Field.new(column: col, watchers:, compute_proc: block)
          )
          Projection.register_computed(self)
          self
        end

        # Recomputes and persists every declared computed column for ids (or every live row when ids is nil).
        def retcon_recompute!(ids = nil, batch_size: 500)
          return 0 if retcon_computed_fields.empty?

          if ids.nil?
            total = 0
            unscoped.find_in_batches(batch_size:) { |batch| total += recompute_records(batch) }
            return total
          end
          target_ids = Array(ids).compact.uniq
          return 0 if target_ids.empty?

          recompute_records(unscoped.where(primary_key => target_ids).to_a)
        end

        # Verifies persisted computed columns on a sample of live rows: returns [[id, col, persisted, expected], ...].
        def retcon_verify_computed(sample: 100)
          return [] if retcon_computed_fields.empty?

          unscoped.order(Arel.sql('random()')).limit(sample).flat_map do |rec|
            retcon_computed_fields.values.filter_map do |spec|
              live = Value.dump(rec.read_attribute(spec.column))
              exp = Value.dump(type_for_attribute(spec.column).cast(spec.compute_proc.call(rec)))
              [rec.id, spec.column, live, exp] unless Value.same?(live, exp)
            end
          end
        end

        def retcon_computed_ids_for(touched_by_model, captured_by_model = {})
          retcon_computed_fields.values.flat_map(&:watchers).flat_map do |watcher|
            src = watcher.source_model
            next [] unless src

            ids = touched_by_model.fetch(src, [])
            cap = captured_by_model.fetch(src, [])
            watcher.keys_for(ids, composite: false, captured: cap)
          end.compact.uniq
        end

        private

        def parse_computed_watchers(watches)
          case watches
          when nil then []
          when Hash then watches.map { |src, key| Watcher.new(source: src, key_spec: key) }
          when Array
            watches.map do |item|
              if item.is_a?(Hash)
                Watcher.new(source: item.fetch(:model), key_spec: item.fetch(:key, :id))
              else
                fk = :"#{(name || table_name.singularize).underscore}_id"
                Watcher.new(source: item, key_spec: fk)
              end
            end
          else raise ArgumentError, 'watches must be a Hash or Array'
          end
        end

        def recompute_records(records)
          live_instances = Context.state[:live_instances] || {}
          records.each do |rec|
            updates = retcon_computed_fields.to_h do |col, spec|
              [col, type_for_attribute(col).cast(spec.compute_proc.call(rec))]
            end
            Context.writing { unscoped.where(primary_key => rec.id).update_all(updates) }
            sync_in_memory_record(live_instances[[self, rec.id]], updates)
            sync_in_memory_record(rec, updates)
          end
          records.size
        end

        def sync_in_memory_record(instance, updates)
          return unless instance

          updates.each do |col, val|
            instance.write_attribute(col, val)
            instance.clear_attribute_change(col) if instance.respond_to?(:clear_attribute_change)
          end
        end
      end
    end
  end
end
