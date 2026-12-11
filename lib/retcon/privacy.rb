# frozen_string_literal: true

require 'retcon/privacy/backups'
require 'retcon/privacy/forget'

module Retcon
  # What personal data a model holds, how it ties to a data subject, and whether it belongs in backups, declared next
  # to the model so backups, retention, shredding, Right to be Forgotten and privacy notices all read one source.
  #
  #   class SafetyAlert < ApplicationRecord
  #     include Retcon::Privacy::Model
  #
  #     personal_data :description, :staff_note, kind: :health, shred: { owner: :itself },
  #                                              note: 'Emptied a minute after the alert closes'
  #     data_subject :reporter_id, action: :delete, scope: :audience_id
  #   end
  #
  #   class TribeMembership < ApplicationRecord
  #     include Retcon::Privacy::Model
  #
  #     data_policy backup: false, note: 'Lost in a disaster restore, by design'
  #     personal_data :tag_ref, kind: :health, shred: { owner: -> { ['User', user_id] }, scope: :audience_id }
  #     data_subject :user_id, action: :delete, scope: :audience_id
  #   end
  #
  #   Retcon::Privacy.pg_dump_exclusions   # ["--exclude-table-data=public.retcon_shred_keys", ...]
  #   Retcon::Privacy.backup_audit         # flags unshredded personal/redactable tables still in backups
  #   Retcon::Privacy.forget!(user, actor: staff, scope: audience.id)
  #   Retcon::Privacy.sweep!               # {"login_events.ip_address" => 12}
  module Privacy
    DEFAULT_KINDS = %i[personal contact location network health sexual_life biometric financial government_id
                       children content].freeze
    BACKUP_MODES = [true, false, :live_only].freeze
    SUBJECT_ACTIONS = %i[delete destroy purge nullify keep custom].freeze

    # One declared field. retain: a Duration (swept) or a String saying how the app removes it. expire: :field
    # empties the field once retain has passed since from; :row deletes the row.
    Entry = Data.define(:model, :field, :kind, :shred, :retain, :from, :expire, :note) do
      def table = model.table_name

      def name = "#{table}.#{field}"

      def shredded? = !shred.nil?

      def swept? = retain.is_a?(ActiveSupport::Duration)

      def backup? = model.privacy_backup != false

      def backup_mode = model.privacy_backup

      def to_h = super.merge(model: model.name, table:, backup: backup?)
    end

    # How one column (or polymorphic pair) on a model links to a data subject and what forget! does with it.
    SubjectRule = Data.define(:model, :column, :polymorphic, :subject, :action, :scoped, :scope, :remedy,
                              :history, :shred_scope, :before, :handler, :note) do
      def table = model.table_name

      def name = "#{table}.#{column}"

      def action_for(scoped_call) = scoped_call ? scoped : action

      def erases? = action != :keep || scoped != :keep

      def to_h
        { model: model.name, table:, column:, polymorphic:, subject:, action:, scoped:, remedy:, history:, note: }
      end
    end

    # One table excluded from database dumps, where the rule came from, and why.
    BackupExclusion = Data.define(:table, :source, :note)

    # A backed-up table that holds unshredded personal, erasable or redactable data.
    BackupExposure = Data.define(:table, :kind, :fields, :reason)

    # Summary returned by Retcon::Privacy.forget!.
    ForgetResult = Data.define(:subject_type, :subject_id, :scope, :deleted, :nullified, :custom, :shredded_keys,
                               :changeset, :authored, :subject_deleted)

    extend Backups
    extend Forget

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
          backups = { live_only: 'live only', false => 'no' }.fetch(e.backup_mode, 'yes')
          "| #{e.name} | #{e.kind} | #{e.shredded? ? 'yes' : 'no'} | #{backups} | " \
            "#{retention.presence || '-'} | #{e.note} |"
        end
        ['| Field | Kind | Shredded | In backups | Retention | Note |', '| --- | --- | --- | --- | --- | --- |',
         *rows].join("\n")
      end
    end

    # Declares a model's personal data, backup policy and Right to be Forgotten rules. See Retcon::Privacy.
    module Model
      extend ActiveSupport::Concern

      included do
        class_attribute :privacy_entries, instance_accessor: false, default: {}
        class_attribute :privacy_subjects, instance_accessor: false, default: []
        class_attribute :privacy_backup, instance_accessor: false, default: true
        class_attribute :privacy_purge_history, instance_accessor: false, default: :redact
        class_attribute :privacy_allow_unshredded_backup, instance_accessor: false, default: false
        class_attribute :privacy_table_note, instance_accessor: false
        Privacy.models[name] = self if name
        before_save :retcon_shred_encrypt, prepend: true
        after_destroy :retcon_shred_own_key
      end

      class_methods do
        # Table-wide rules: backup: false excludes live and history tables from dumps; :live_only keeps live rows in
        # dumps while excluding retcon_<table> history. purge_history: :redact (default) or :delete when purging rows.
        def data_policy(backup: true, purge_history: :redact, allow_unshredded_backup: false, note: nil)
          raise ArgumentError, 'backup must be true, false or :live_only' unless BACKUP_MODES.include?(backup)
          unless Redaction::HISTORY_MODES.include?(purge_history.to_sym)
            raise ArgumentError, 'purge_history must be :redact or :delete'
          end

          self.privacy_backup = backup
          self.privacy_purge_history = purge_history.to_sym
          self.privacy_allow_unshredded_backup = allow_unshredded_backup
          self.privacy_table_note = note
        end

        # Declares fields. kind: one of Privacy.kinds. shred: { owner:, scope: } (owner :itself, a method name or a
        # proc returning a record or [type, id]; scope a method name or proc, optional). retain: a Duration to
        # sweep, or a String saying how the app removes it.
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

        # Declares how rows reference a person or other data subject, for Right to be Forgotten (Privacy.forget!).
        def data_subject(*targets, action:, subject: nil, scope: nil, scoped: nil, polymorphic: nil, remedy: nil,
                         history: nil, shred_scope: nil, before: nil, handler: nil, note: nil)
          act, scoped_act, hist = validate_subject_options!(targets, action:, scoped:, scope:, history:, handler:)
          rules = targets.map do |target|
            col, poly, subj = resolve_subject_target(target, subject:, polymorphic:)
            SubjectRule.new(model: self, column: col, polymorphic: poly, subject: subj, action: act, scoped: scoped_act,
                            scope:, remedy:, history: hist, shred_scope:, before:, handler:, note:)
          end
          keys = rules.map { |r| [r.column, r.subject] }
          self.privacy_subjects = privacy_subjects.reject { |r| keys.include?([r.column, r.subject]) } + rules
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

        def validate_subject_options!(targets, action:, scoped:, scope:, history:, handler:)
          raise ArgumentError, 'data_subject needs at least one column or association' if targets.empty?

          act = action.to_sym
          scoped_act = (scoped || (scope ? act : :keep)).to_sym
          unless SUBJECT_ACTIONS.include?(act) && SUBJECT_ACTIONS.include?(scoped_act)
            raise ArgumentError, "action must be one of #{SUBJECT_ACTIONS.join(', ')}"
          end
          raise ArgumentError, 'action :custom needs handler:' if [act, scoped_act].include?(:custom) && handler.nil?

          hist = history&.to_sym
          raise ArgumentError, 'history must be :redact or :delete' if hist && !Redaction::HISTORY_MODES.include?(hist)

          [act, scoped_act, hist]
        end

        def resolve_subject_target(target, subject:, polymorphic:)
          ref = reflect_on_association(target.to_sym)
          return resolve_belongs_to_target(ref, subject:, polymorphic:) if ref&.macro == :belongs_to

          col = target.to_s
          by_fk = reflections.values.find { |r| r.macro == :belongs_to && r.foreign_key.to_s == col }
          poly = (polymorphic || (by_fk&.polymorphic? ? by_fk.foreign_type : nil))&.to_s
          inferred = by_fk && !by_fk.polymorphic? ? by_fk.class_name : nil
          subj = (subject || inferred || (poly ? nil : 'User'))&.to_s
          [col, poly, subj]
        end

        def resolve_belongs_to_target(ref, subject:, polymorphic:)
          col = ref.foreign_key.to_s
          poly = (polymorphic || (ref.polymorphic? ? ref.foreign_type : nil))&.to_s
          subj = (subject || (ref.polymorphic? ? nil : ref.class_name))&.to_s
          [col, poly, subj]
        end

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

      # Deletes this record, shreds its keys, and redacts (or deletes) its versioned history if versioned.
      def retcon_purge!(reason:, actor: Retcon.actor, history: nil, destroy: false)
        Redaction.record(self, actor:, reason:, history:, destroy:)
      end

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
