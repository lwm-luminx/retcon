# frozen_string_literal: true

require 'retcon/privacy/backups'
require 'retcon/privacy/sidecar'
require 'retcon/privacy/scrub'
require 'retcon/privacy/forget'

module Retcon
  # What personal data a model holds, how it ties to a data subject, how each column is wiped (NULL, sentinel, scoped
  # crypto-shredding, or a non-durable sidecar table), and whether its tables belong in backups.
  module Privacy
    DEFAULT_KINDS = %i[personal contact location network health sexual_life biometric financial government_id
                       children content].freeze
    BACKUP_MODES = [true, false, :live_only].freeze
    ERASE_MODES = %i[nullify sentinel shred sidecar none].freeze
    SUBJECT_ACTIONS = %i[delete destroy purge nullify sentinel scrub shred keep custom].freeze

    # One declared field (either on the model's table or on a non-durable sidecar table).
    Entry = Data.define(:model, :field, :kind, :shred, :retain, :from, :expire, :erase, :sentinel, :sidecar, :note) do
      def table = sidecar || model.table_name

      def name = "#{table}.#{field}"

      def shredded? = !shred.nil?

      def sidecar? = !sidecar.nil?

      def swept? = retain.is_a?(ActiveSupport::Duration)

      def backup? = !sidecar? && model.privacy_backup != false

      def backup_mode = sidecar? ? :sidecar : model.privacy_backup

      def to_h = super.merge(model: model.name, table:, backup: backup?)
    end

    # How one column (or polymorphic pair) on a model links to a data subject and what forget! does with it.
    SubjectRule = Data.define(:model, :column, :polymorphic, :subject, :action, :scoped, :scope, :remedy,
                              :history, :shred_scope, :before, :handler, :note) do
      def table = model.table_name

      def name = "#{table}.#{column}"

      def action_for(scoped_call) = scoped_call ? scoped : action

      def erases? = action != :keep || scoped != :keep

      def erases_plaintext? = !%i[keep shred].include?(action) || !%i[keep shred].include?(scoped)

      def to_h
        { model: model.name, table:, column:, polymorphic:, subject:, action:, scoped:, remedy:, history:, note: }
      end
    end

    # One table excluded from database dumps, where the rule came from, and why.
    BackupExclusion = Data.define(:table, :source, :note)

    # A backed-up table that holds unshredded personal, erasable or redactable data.
    BackupExposure = Data.define(:table, :kind, :fields, :reason)

    # Summary returned by Retcon::Privacy.forget!.
    ForgetResult = Data.define(:subject_type, :subject_id, :scope, :deleted, :nullified, :scrubbed, :custom,
                               :shredded_keys, :changeset, :authored, :subject_deleted)

    extend Backups
    extend Scrub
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

      # Applies every Duration retention across live tables and sidecar tables. Returns {"table.field" => rows changed}.
      def sweep!(now: Time.current)
        catalog.select(&:swept?).to_h do |entry|
          target = entry.sidecar? ? entry.model.privacy_sidecar_class(entry.sidecar) : entry.model
          scope = target.unscoped.where(entry.from => ...(now - entry.retain))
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
          backups = { sidecar: 'no (sidecar)', live_only: 'live only', false => 'no' }.fetch(e.backup_mode, 'yes')
          "| #{e.name} | #{e.kind} | #{e.shredded? ? 'yes' : 'no'} | #{backups} | " \
            "#{retention.presence || '-'} | #{e.note} |"
        end
        ['| Field | Kind | Shredded | In backups | Retention | Note |', '| --- | --- | --- | --- | --- | --- |',
         *rows].join("\n")
      end
    end

    # Declares a model's personal data, sidecar fields, backup policy and Right to be Forgotten rules.
    module Model
      extend ActiveSupport::Concern
      include Sidecar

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

        # Declares fields on the model's table. shred: { owner:, scope:, purpose: }. erase: :nullify (default for
        # unshredded fields), :sentinel (with sentinel: value or ->(record)), :shred (default when shred: is set), or
        # :none. For non-durable fields kept in a backup-excluded sidecar table, use sidecar_data instead.
        def personal_data(*fields, kind:, shred: nil, retain: nil, from: :created_at, expire: :field, erase: nil,
                          sentinel: nil, note: nil)
          kind = validate_kind_and_expire!(kind, expire)
          shred &&= { owner: shred.fetch(:owner), scope: shred[:scope], purpose: shred[:purpose]&.to_sym }.compact
          added = fields.to_h do |raw_field|
            field = raw_field.to_s
            erase_mode = resolve_field_erase(field, shred:, expire:, erase:, sentinel:)
            define_shred_accessors(field) if shred
            [field, Entry.new(model: self, field:, kind:, shred:, retain:, from:, expire:, erase: erase_mode,
                              sentinel:, sidecar: nil, note:)]
          end
          self.privacy_entries = privacy_entries.merge(added)
        end

        # Declares how rows reference a person or other data subject, for Right to be Forgotten (Privacy.forget!).
        def data_subject(*targets, action:, subject: nil, scope: nil, scoped: nil, polymorphic: nil, remedy: nil,
                         sentinel: nil, history: nil, shred_scope: nil, before: nil, handler: nil, note: nil)
          eff_remedy = sentinel.nil? ? remedy : sentinel
          act, scoped_act, hist = validate_subject_options!(targets, action:, scoped:, scope:, history:, handler:,
                                                                     remedy: eff_remedy)
          rules = targets.map do |target|
            col, poly, subj = resolve_subject_target(target, subject:, polymorphic:)
            SubjectRule.new(model: self, column: col, polymorphic: poly, subject: subj, action: act, scoped: scoped_act,
                            scope:, remedy: eff_remedy, history: hist, shred_scope:, before:, handler:, note:)
          end
          keys = rules.map { |r| [r.column, r.subject] }
          self.privacy_subjects = privacy_subjects.reject { |r| keys.include?([r.column, r.subject]) } + rules
        end

        def shredded_fields = privacy_entries.values.select(&:shredded?).map(&:field)

        def shred_preload(records)
          Shred.preload(records.flat_map { |r| shredded_fields.map { |f| r.read_attribute(f) } })
          records
        end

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

        def validate_kind_and_expire!(kind, expire)
          sym = kind.to_sym
          raise ArgumentError, "unknown data kind #{sym}; add it to Retcon::Privacy.kinds" unless
            Privacy.kinds.include?(sym)
          raise ArgumentError, 'expire must be :field or :row' unless %i[field row].include?(expire)

          sym
        end

        def resolve_field_erase(field, shred:, expire:, erase:, sentinel:)
          raise ArgumentError, ':row is only for expire: :row, without shred' if field == 'row' &&
                                                                                 (shred || expire != :row)

          mode = (erase || default_field_erase(field, shred:, sentinel:)).to_sym
          raise ArgumentError, "erase must be one of #{ERASE_MODES.join(', ')}" unless ERASE_MODES.include?(mode)
          raise ArgumentError, 'erase: :sentinel needs sentinel:' if mode == :sentinel && sentinel.nil?

          mode
        end

        def default_field_erase(field, shred:, sentinel:)
          return :none if field == 'row'
          return :sentinel unless sentinel.nil?

          shred ? :shred : :nullify
        end

        def validate_subject_options!(targets, action:, scoped:, scope:, history:, handler:, remedy:)
          raise ArgumentError, 'data_subject needs at least one column or association' if targets.empty?

          act = action.to_sym
          scoped_act = (scoped || (scope ? act : :keep)).to_sym
          unless SUBJECT_ACTIONS.include?(act) && SUBJECT_ACTIONS.include?(scoped_act)
            raise ArgumentError, "action must be one of #{SUBJECT_ACTIONS.join(', ')}"
          end
          raise ArgumentError, 'action :custom needs handler:' if [act, scoped_act].include?(:custom) && handler.nil?
          raise ArgumentError, 'action :sentinel needs sentinel:' if [act, scoped_act].include?(:sentinel) &&
                                                                     remedy.nil?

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
        retcon_sidecar_reset
        super
      end

      def plain_attributes
        attributes.merge(self.class.shredded_fields.to_h { |field| [field, public_send(field)] })
      end

      def shred! = Shred.shred(self)

      def retcon_purge!(reason:, actor: Retcon.actor, history: nil, destroy: false)
        Redaction.record(self, actor:, reason:, history:, destroy:)
      end

      # Scrubs this record's personal fields in place (:nullify, :sentinel, :shred, and sidecar rows), keeping the row.
      def privacy_scrub!(reason: 'privacy scrub', actor: Retcon.actor)
        Privacy.scrub_record!(self, actor:, reason:)
      end

      def retcon_context(field) = "#{self.class.table_name}.#{field}"

      def retcon_shred_encrypt
        self.class.privacy_entries.each_value do |entry|
          next unless entry.shredded? && @retcon_plain&.key?(entry.field)
          next if @retcon_plain[entry.field].nil? || Shred.ciphertext?(read_attribute(entry.field))

          key = Shred.key_for(retcon_shred_resolve(entry.shred[:owner]),
                              scope: entry.shred[:scope] && retcon_shred_resolve(entry.shred[:scope]),
                              purpose: entry.shred[:purpose])
          write_attribute(entry.field,
                          Shred.encrypt(@retcon_plain[entry.field], key, context: retcon_context(entry.field)))
        end
      end

      def retcon_shred_resolve(spec)
        case spec
        when :itself
          assign_shred_id if id.nil?
          self
        when Symbol, String then public_send(spec)
        when Proc then instance_exec(&spec)
        else spec
        end
      end

      def assign_shred_id
        pk_type = self.class.type_for_attribute(self.class.primary_key).type
        self.id = %i[uuid string].include?(pk_type) ? SecureRandom.uuid : Proposal.new_id(self.class)
      end

      def retcon_shred_own_key
        Shred.shred(self) if self.class.privacy_entries.each_value.any? { |e| e.shred&.dig(:owner) == :itself }
      end
    end
  end
end
