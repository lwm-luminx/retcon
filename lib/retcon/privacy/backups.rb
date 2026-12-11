# frozen_string_literal: true

module Retcon
  module Privacy
    # Explicit backup exclusion metadata and backup audit helpers for Retcon::Privacy.
    module Backups
      def extra_backup_exclusions = @extra_backup_exclusions ||= {}

      # Registers tables without a Privacy::Model (retcon_actors, join tables, outboxes) whose rows must stay out of
      # backups so data redacted or purged later doesn't linger in dumps. Returns backup_excluded_tables.
      def exclude_from_backup(*tables, note: nil)
        tables.flatten.each { |table| extra_backup_exclusions[table.to_s] = note }
        backup_excluded_tables
      end

      # Clears tables registered with exclude_from_backup (keeping retcon_shred_keys and model data_policy rules).
      def reset_backup_exclusions!
        @extra_backup_exclusions = {}
      end

      # Every excluded table with where the rule came from and its note: [BackupExclusion, ...].
      def backup_exclusions
        seen = {}
        add = ->(table, source, note) { seen[table] ||= BackupExclusion.new(table:, source:, note:) }
        add.call(Shred::TABLE, :shred_keys, 'Crypto-shredding keys')
        models.each_value { |model| collect_model_exclusions(model, add) }
        extra_backup_exclusions.each { |table, note| add.call(table, :explicit, note) }
        seen.values
      end

      # Tables whose data stays out of backups: the shred keys table, models' excluded live/history tables, and
      # tables added via exclude_from_backup.
      def backup_excluded_tables = backup_exclusions.map(&:table)

      # pg_dump arguments that keep those tables' rows out of a dump (their definitions stay in it).
      def pg_dump_exclusions(schema: 'public')
        backup_excluded_tables.map { |t| "--exclude-table-data=#{schema}.#{t}" }
      end

      # Lists backed-up tables that hold unshredded personal data, Right to be Forgotten rows/references, redactable
      # version history, or editor identities (retcon_actors), unless the model opted in with
      # `data_policy allow_unshredded_backup: true` or excluded the table.
      def backup_audit(include_actors: true)
        excluded = backup_excluded_tables
        exposures = models.values.flat_map { |model| model_backup_exposures(model, excluded) }
        if include_actors && Retcon.models.any? && !excluded.include?(Actor.table_name)
          exposures << BackupExposure.new(
            table: Actor.table_name, kind: :redactable_actors, fields: %w[ref_type ref_id name],
            reason: 'Editor identities in retcon_actors are pseudonymized in place'
          )
        end
        exposures
      end

      private

      def collect_model_exclusions(model, add)
        model.privacy_sidecar_tables.each { |sidecar| add.call(sidecar, model.name, 'Non-durable sidecar table') }
        note = model.privacy_table_note
        case model.privacy_backup
        when false
          add.call(model.table_name, model.name, note)
          if model < Retcon::Model
            add.call(Schema.history_table(model.table_name), model.name, note || 'History of backup-excluded model')
          end
        when :live_only
          if model < Retcon::Model
            add.call(Schema.history_table(model.table_name), model.name, note || 'History excluded (live_only)')
          end
        end
      end

      def model_backup_exposures(model, excluded)
        return [] if model.privacy_allow_unshredded_backup

        unshredded = model.privacy_entries.values.reject { |e| e.shredded? || e.sidecar? }.map(&:field) - ['row']
        erasable = model.privacy_subjects.select(&:erases_plaintext?).map(&:column).uniq
        exposures = live_backup_exposures(model, excluded, unshredded, erasable)
        return exposures unless model < Retcon::Model

        hist = Schema.history_table(model.table_name)
        redactable = unshredded | erasable
        if !excluded.include?(hist) && redactable.any?
          exposures << BackupExposure.new(
            table: hist, kind: :redactable_history, fields: redactable,
            reason: "#{model.name} versions or tombstones unshredded data in #{hist}"
          )
        end
        exposures
      end

      def live_backup_exposures(model, excluded, unshredded, erasable)
        return [] if excluded.include?(model.table_name)

        list = []
        if unshredded.any?
          list << BackupExposure.new(table: model.table_name, kind: :unshredded_personal_data, fields: unshredded,
                                     reason: "#{model.name} has unshredded personal_data in backups")
        end
        if erasable.any?
          list << BackupExposure.new(table: model.table_name, kind: :erasable_subject_data, fields: erasable,
                                     reason: "#{model.name} has Right to be Forgotten rules on a backed-up table")
        end
        list
      end
    end
  end
end
