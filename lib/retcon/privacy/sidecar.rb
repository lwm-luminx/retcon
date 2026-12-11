# frozen_string_literal: true

module Retcon
  module Privacy
    # Non-durable sidecar tables attached to durable models: fields declared with `sidecar_data` live in a companion
    # table (retcon_sidecar_<table> by default) that is automatically excluded from pg_dump backups, omitted from
    # Retcon::Model version history and tombstone snapshots, swept by Privacy.sweep!, and deleted on purge or forget!.
    module Sidecar
      extend ActiveSupport::Concern

      # Namespace holding generated ActiveRecord::Base classes for sidecar tables so Active Record association
      # reflection resolves class_name cleanly for top-level, namespaced and anonymous models alike.
      module Registry; end

      included do
        class_attribute :privacy_sidecars, instance_accessor: false, default: {}
        after_save :retcon_sidecar_flush
        after_destroy :retcon_sidecar_destroy
      end

      class_methods do
        # Declares fields stored in a non-durable sidecar table (Schema.sidecar_table(table_name) by default, or
        # table:). Automatically excluded from backups and version history; reads return nil after a backup restore.
        def sidecar_data(*fields, kind:, table: nil, retain: nil, from: :updated_at, expire: :field, note: nil)
          kind = validate_sidecar_options!(fields, kind:, expire:)
          sidecar_table = (table || Schema.sidecar_table(table_name)).to_s
          ensure_sidecar_class(sidecar_table)
          added = fields.to_h do |field|
            field = field.to_s
            raise ArgumentError, ':row is only for expire: :row' if field == 'row' && expire != :row

            define_sidecar_accessors(sidecar_table, field) unless field == 'row'
            ["#{sidecar_table}.#{field}",
             Entry.new(model: self, field:, kind:, shred: nil, retain:, from:, expire:, erase: :sidecar,
                       sentinel: nil, sidecar: sidecar_table, note:)]
          end
          self.privacy_entries = privacy_entries.merge(added)
        end

        def privacy_sidecar_tables = privacy_sidecars.keys

        def privacy_sidecar_class(sidecar_table = Schema.sidecar_table(table_name))
          privacy_sidecars[sidecar_table.to_s] || ensure_sidecar_class(sidecar_table.to_s)
        end

        def sidecar_fields(sidecar_table = nil)
          entries = privacy_entries.values.select(&:sidecar?)
          entries = entries.select { |e| e.sidecar == sidecar_table.to_s } if sidecar_table
          entries.map(&:field) - ['row']
        end

        # Preloads sidecar rows for a batch of records in one query per sidecar table.
        def sidecar_preload(records)
          ids = records.filter_map(&:id)
          return records if ids.empty?

          privacy_sidecars.each do |table, klass|
            by_id = klass.where(record_id: ids).index_by(&:record_id)
            records.each { |rec| rec.send(:retcon_sidecar_cache_set, table, by_id[rec.id]) }
          end
          records
        end

        # Deletes every sidecar row belonging to the given parent record ids across all sidecar tables of this model.
        def delete_sidecar_rows(ids)
          return 0 if ids.empty? || privacy_sidecars.empty?

          privacy_sidecars.each_value.sum do |klass|
            Retcon.connection.data_source_exists?(klass.table_name) ? klass.where(record_id: ids).delete_all : 0
          end
        end

        private

        def validate_sidecar_options!(fields, kind:, expire:)
          raise ArgumentError, 'sidecar_data needs at least one field' if fields.empty?

          sym = kind.to_sym
          raise ArgumentError, "unknown data kind #{sym}; add it to Retcon::Privacy.kinds" unless
            Privacy.kinds.include?(sym)
          raise ArgumentError, 'expire must be :field or :row' unless %i[field row].include?(expire)

          sym
        end

        def ensure_sidecar_class(sidecar_table)
          return privacy_sidecars[sidecar_table] if privacy_sidecars.key?(sidecar_table)

          const_name = :"Sidecar#{sidecar_table.camelize.gsub(/[^A-Za-z0-9]/, '')}#{object_id}"
          klass = Class.new(ActiveRecord::Base) do
            self.table_name = sidecar_table
            self.primary_key = 'record_id'
          end
          Registry.const_set(const_name, klass)
          if sidecar_table == Schema.sidecar_table(table_name) && !reflect_on_association(:retcon_sidecar)
            has_one :retcon_sidecar, class_name: "::Retcon::Privacy::Sidecar::Registry::#{const_name}",
                                     foreign_key: :record_id, inverse_of: false
          end
          self.privacy_sidecars = privacy_sidecars.merge(sidecar_table => klass)
          klass
        end

        def define_sidecar_accessors(sidecar_table, field)
          define_method(field) { retcon_sidecar_read(sidecar_table, field) }
          define_method(:"#{field}=") { |value| retcon_sidecar_write(sidecar_table, field, value) }
        end
      end

      # Deletes every sidecar row for this record and clears buffered sidecar values.
      def wipe_sidecar!
        @retcon_sidecar_pending = nil
        @retcon_sidecar_cache = {}
        id ? self.class.delete_sidecar_rows([id]) : 0
      end

      def retcon_sidecar_reset
        @retcon_sidecar_pending = nil
        @retcon_sidecar_cache = nil
      end

      def retcon_sidecar_cache_set(sidecar_table, row)
        (@retcon_sidecar_cache ||= {})[sidecar_table] = row
      end

      def retcon_sidecar_row(sidecar_table)
        return nil if new_record? || id.nil?

        cache = (@retcon_sidecar_cache ||= {})
        return cache[sidecar_table] if cache.key?(sidecar_table)

        if sidecar_table == Schema.sidecar_table(self.class.table_name) && association(:retcon_sidecar).loaded?
          return cache[sidecar_table] = retcon_sidecar
        end

        klass = self.class.privacy_sidecar_class(sidecar_table)
        cache[sidecar_table] = klass.find_by(record_id: id)
      end

      def retcon_sidecar_read(sidecar_table, field)
        pending = @retcon_sidecar_pending&.dig(sidecar_table)
        return pending[field] if pending&.key?(field)

        retcon_sidecar_row(sidecar_table)&.read_attribute(field)
      end

      def retcon_sidecar_write(sidecar_table, field, value)
        ((@retcon_sidecar_pending ||= {})[sidecar_table] ||= {})[field] = value
      end

      def retcon_sidecar_flush
        return if @retcon_sidecar_pending.nil? || @retcon_sidecar_pending.empty?

        pending_by_table = @retcon_sidecar_pending
        @retcon_sidecar_pending = nil
        pending_by_table.each { |sidecar_table, changes| flush_one_sidecar(sidecar_table, changes) }
      end

      def flush_one_sidecar(sidecar_table, changes)
        klass = self.class.privacy_sidecar_class(sidecar_table)
        existing = retcon_sidecar_row(sidecar_table)
        merged = self.class.sidecar_fields(sidecar_table).to_h do |f|
          [f, changes.key?(f) ? changes[f] : existing&.read_attribute(f)]
        end
        if merged.values.all?(&:nil?)
          klass.where(record_id: id).delete_all if existing
          retcon_sidecar_cache_set(sidecar_table, nil)
          return
        end
        upsert_sidecar_row(klass, sidecar_table, existing, merged)
      end

      def upsert_sidecar_row(klass, sidecar_table, existing, merged)
        now = Time.current
        attrs = merged.merge('record_id' => id, 'updated_at' => now, 'created_at' => existing&.created_at || now)
        klass.upsert(attrs, unique_by: :record_id)
        retcon_sidecar_cache_set(sidecar_table, klass.find_by(record_id: id))
      end

      def retcon_sidecar_destroy
        self.class.delete_sidecar_rows([id]) if id
        retcon_sidecar_reset
      end
    end
  end
end
