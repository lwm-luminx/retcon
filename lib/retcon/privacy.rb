# frozen_string_literal: true

module Retcon
  # What personal data a model holds, declared next to the model, so backups, retention, shredding and privacy
  # notices all read one source instead of lists kept by hand.
  #
  #   class SafetyAlert < ApplicationRecord
  #     include Retcon::Privacy::Model
  #
  #     personal_data :description, :staff_note, kind: :health, shred: { owner: :itself },
  #                                              note: 'Emptied a minute after the alert closes'
  #   end
  #
  #   class TribeMembership < ApplicationRecord
  #     include Retcon::Privacy::Model
  #
  #     data_policy backup: false, note: 'Lost in a disaster restore, by design'
  #     personal_data :tag_ref, kind: :health, shred: { owner: -> { ['User', user_id] }, scope: :audience_id }
  #   end
  #
  #   class LoginEvent < ApplicationRecord
  #     include Retcon::Privacy::Model
  #
  #     personal_data :ip_address, kind: :network, retain: 90.days            # Privacy.sweep! empties it after
  #     personal_data :row, kind: :network, retain: 1.year, expire: :row        # or deletes the whole row
  #   end
  #
  #   Retcon::Privacy.pg_dump_exclusions   # ["--exclude-table-data=public.retcon_shred_keys", ...]
  #   Retcon::Privacy.sweep!               # {"login_events.ip_address" => 12}
  #   Retcon::Privacy.catalog(kind: :health)
  #
  # shred: encrypts the field under its owner's key (Retcon::Shred): reads decrypt, saves encrypt, and deleting the
  # key (Shred.shred(owner), or destroying a record that owns its own key) makes every copy unreadable, backups too.
  # Shredded fields can't be queried in SQL; load the rows and compare in memory (Model.shred_preload first).
  module Privacy
    # Kinds of data a field may be declared as. Add your own with Retcon::Privacy.kinds << :kind.
    DEFAULT_KINDS = %i[personal contact location network health sexual_life biometric financial government_id
                       children content].freeze

    # One declared field. retain: a Duration (swept) or a String saying how the app removes it. expire: :field
    # empties the field once retain has passed since from; :row deletes the row.
    Entry = Data.define(:model, :field, :kind, :shred, :retain, :from, :expire, :note) do
      def table = model.table_name

      def name = "#{table}.#{field}"

      def shredded? = !shred.nil?

      def swept? = retain.is_a?(ActiveSupport::Duration)

      def backup? = model.privacy_backup

      def to_h = super.merge(model: model.name, table:, backup: backup?)
    end

    class << self
      def kinds = @kinds ||= DEFAULT_KINDS.dup

      # Models that include Retcon::Privacy::Model. In Rails, eager load first (Rails.application.eager_load!) so
      # every model has registered.
      def models = @models ||= {}

      # Every declared field: [Entry, ...], optionally only one kind.
      def catalog(kind: nil)
        entries = models.values.flat_map { |m| m.privacy_entries.values }
        kind ? entries.select { |e| e.kind == kind.to_sym } : entries
      end

      # Tables whose data stays out of backups: the shred keys table and every model with data_policy backup: false.
      def backup_excluded_tables
        [Shred::TABLE, *models.values.reject(&:privacy_backup).map(&:table_name)].uniq
      end

      # pg_dump arguments that keep those tables' rows out of a dump (their definitions stay in it).
      def pg_dump_exclusions(schema: 'public')
        backup_excluded_tables.map { |t| "--exclude-table-data=#{schema}.#{t}" }
      end

      # Applies every Duration retention: empties expired fields (or deletes expired rows). Returns
      # {"table.field" => rows changed}.
      def sweep!(now: Time.current)
        catalog.select(&:swept?).to_h do |entry|
          scope = entry.model.unscoped.where(entry.from => ...(now - entry.retain))
          count = if entry.expire == :row
                    scope.in_batches.sum(&:delete_all)
                  else
                    scope.where.not(entry.field => nil).update_all(entry.field => nil)
                  end
          [entry.name, count]
        end
      end

      # The catalog as a Markdown table, for a privacy notice's appendix or a review.
      def report(kind: nil)
        rows = catalog(kind:).sort_by(&:name).map do |e|
          retention = e.retain.respond_to?(:inspect) && e.swept? ? e.retain.inspect : e.retain.to_s
          "| #{e.name} | #{e.kind} | #{e.shredded? ? 'yes' : 'no'} | #{e.backup? ? 'yes' : 'no'} | " \
            "#{retention.presence || '-'} | #{e.note} |"
        end
        ['| Field | Kind | Shredded | In backups | Retention | Note |', '| --- | --- | --- | --- | --- | --- |',
         *rows].join("\n")
      end
    end

    # Declares a model's personal data. See Retcon::Privacy.
    module Model
      extend ActiveSupport::Concern

      included do
        class_attribute :privacy_entries, instance_accessor: false, default: {}
        class_attribute :privacy_backup, instance_accessor: false, default: true
        class_attribute :privacy_table_note, instance_accessor: false
        Privacy.models[name] = self if name
        before_save :retcon_shred_encrypt, prepend: true
        after_destroy :retcon_shred_own_key
      end

      class_methods do
        # Table-wide rules: backup: false keeps the table's rows out of backups.
        def data_policy(backup: true, note: nil)
          self.privacy_backup = backup
          self.privacy_table_note = note
        end

        # Declares fields. kind: one of Privacy.kinds. shred: { owner:, scope: } (owner :itself, a method name or a
        # proc returning a record or [type, id]; scope a method name or proc, optional). retain: a Duration to
        # sweep, or a String saying how the app removes it. from: the timestamp retain counts from. expire: :field
        # or :row. note: shown in the catalog. The field name :row declares the row as a whole (retention only).
        def personal_data(*fields, kind:, shred: nil, retain: nil, from: :created_at, expire: :field, note: nil)
          kind = kind.to_sym
          raise ArgumentError, "unknown data kind #{kind}; add it to Retcon::Privacy.kinds" unless
            Privacy.kinds.include?(kind)
          raise ArgumentError, 'expire must be :field or :row' unless %i[field row].include?(expire)

          shred &&= { owner: shred.fetch(:owner), scope: shred[:scope] }
          added = fields.to_h do |field|
            field = field.to_s
            raise ArgumentError, ':row is only for expire: :row, without shred' if field == 'row' &&
                                                                                   (shred || expire != :row)

            define_shred_accessors(field) if shred
            [field, Entry.new(model: self, field:, kind:, shred:, retain:, from:, expire:, note:)]
          end
          self.privacy_entries = privacy_entries.merge(added)
        end

        def shredded_fields = privacy_entries.values.select(&:shredded?).map(&:field)

        # Loads the keys of these records' shredded values in one query, for the enclosing Shred.cached block.
        def shred_preload(records)
          Shred.preload(records.flat_map { |r| shredded_fields.map { |f| r.read_attribute(f) } })
          records
        end

        # Encrypts values written before a field was shredded, in batches, without callbacks. Returns rows changed.
        def shred_backfill!(batch_size: 500)
          shredded_fields.sum do |field|
            changed = 0
            unscoped.where.not(field => nil).where.not(field => Shred::PREFIX...(Shred::PREFIX.succ))
                    .find_each(batch_size:) do |record|
              record.public_send(:"#{field}=", record.read_attribute(field))
              record.send(:retcon_shred_encrypt)
              record.update_columns(field => record.read_attribute(field))
              changed += 1
            end
            changed
          end
        end

        private

        def define_shred_accessors(field)
          define_method(field) do
            plain = (@retcon_plain ||= {})
            plain.fetch(field) { plain[field] = Shred.decrypt(read_attribute(field), context: retcon_context(field)) }
          end
          define_method(:"#{field}=") do |value|
            (@retcon_plain ||= {})[field] = value
            write_attribute(field, value)
          end
        end
      end

      def reload(*)
        @retcon_plain = nil
        super
      end

      # Its attributes with shredded fields decrypted: for copies that must outlive the key (evidence kept after an
      # account is deleted), which then hold plaintext and need their own retention.
      def plain_attributes
        attributes.merge(self.class.shredded_fields.to_h { |field| [field, public_send(field)] })
      end

      # Deletes this record's own key (fields shredded with owner: :itself): their values are gone everywhere.
      def shred! = Shred.shred(self)

      def retcon_context(field) = "#{self.class.table_name}.#{field}"

      def retcon_shred_encrypt
        self.class.privacy_entries.each_value do |entry|
          next unless entry.shredded? && @retcon_plain&.key?(entry.field)
          next if @retcon_plain[entry.field].nil? || Shred.ciphertext?(read_attribute(entry.field))

          key = Shred.key_for(retcon_shred_resolve(entry.shred[:owner]),
                              scope: entry.shred[:scope] && retcon_shred_resolve(entry.shred[:scope]))
          write_attribute(entry.field,
                          Shred.encrypt(@retcon_plain[entry.field], key, context: retcon_context(entry.field)))
        end
      end

      def retcon_shred_resolve(spec)
        case spec
        when :itself
          self.id ||= SecureRandom.uuid if id.nil? && %i[uuid string].include?(self.class.type_for_attribute(
            self.class.primary_key
          ).type)
          self
        when Symbol, String then public_send(spec)
        when Proc then instance_exec(&spec)
        else spec
        end
      end

      def retcon_shred_own_key
        Shred.shred(self) if self.class.privacy_entries.each_value.any? { |e| e.shred&.dig(:owner) == :itself }
      end
    end
  end
end
