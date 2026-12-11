# frozen_string_literal: true

module Retcon
  module Privacy
    # Column-level scrubbing (:nullify, :sentinel, :shred, :sidecar) and scoped crypto-wiping for Retcon::Privacy.
    module Scrub
      # Crypto-wipes an owner's Shred keys: all keys (scope: :all), one scope (plus every declared purpose prefix and
      # shred_scope rule for that scope), or a single purpose (purpose: :tribes, globally or in one scope).
      def crypto_wipe!(owner, scope: :all, purpose: nil)
        return 0 unless Retcon.connection.data_source_exists?(Shred::TABLE)
        return Shred.shred(owner, scope:, purpose:) if purpose || scope == :all

        type, id = Shred.identify(owner)
        pair = [type, id]
        total = Shred.shred(pair, scope:)
        declared_purposes.each { |p| total += Shred.shred(pair, scope:, purpose: p) }
        extra_shred_scopes(type, scope).each { |s| total += Shred.shred(pair, scope: s) }
        total
      end

      # Crypto-wipes keys used by or owned by specific records of a model (without deleting the structural rows),
      # and deletes any non-durable sidecar rows attached to them. Returns how many keys were shredded.
      def crypto_wipe_records!(model, ids, scope: :all)
        return 0 if ids.empty?

        model.delete_sidecar_rows(ids) if model.respond_to?(:delete_sidecar_rows)
        return 0 unless Retcon.connection.data_source_exists?(Shred::TABLE)

        shred_fields = model.respond_to?(:shredded_fields) ? model.shredded_fields : []
        wiped = Shred.shred_blobs(collect_record_blobs(model, ids, shred_fields))
        wiped + shred_owned_record_keys(model, ids, scope:)
      end

      # Wipes every declared personal_data / sidecar_data field on one record in place (keeping the row itself so
      # foreign keys stay valid): NULLs :nullify fields, writes sentinels on :sentinel fields, deletes scoped keys for
      # :shred fields, deletes sidecar rows, and redacts version history and tombstones.
      def scrub_record!(record, actor:, reason: 'privacy scrub')
        scrub_records!([record], model: record.class, actor:, reason:)
      end

      # Scrubs many records in place (an Array of records, a Relation, or an Array of ids with model:).
      def scrub_records!(targets, actor:, reason: 'privacy scrub', model: nil, scope: nil)
        klass, ids = resolve_scrub_targets(targets, model)
        return nil if ids.empty?

        nested = !Context.open.nil?
        Retcon.changeset(actor:, scope: scope&.to_s, kind: 'redaction', message: 'Record scrub') do
          cs = klass < Retcon::Model ? Context.open.changeset(scope: scope&.to_s) : nil
          apply_field_scrubs(klass, ids, cs, scope: scope || :all)
          finalize_scrub_changeset(cs, reason:, model: klass, ids:) if cs && !nested
        end
      end

      private

      def declared_purposes
        catalog.filter_map { |e| e.shred&.dig(:purpose) }.uniq
      end

      def collect_record_blobs(model, ids, fields)
        return [] if fields.empty?

        live = model.unscoped.where(model.primary_key => ids).pluck(*fields).flatten
        return live unless model < Retcon::Model

        history = model.retcon_history
        sets = history.where(record_id: ids, op: 'set', field: fields).map(&:raw_value)
        tombs = history.where(record_id: ids, op: 'tombstone').filter_map(&:value).flat_map do |snap|
          fields.map { |f| snap[f] }
        end
        (live + sets + tombs).select { |v| Shred.ciphertext?(v) }
      end

      def shred_owned_record_keys(model, ids, scope:)
        keys = Shred::Key.where(owner_type: model.polymorphic_name, owner_id: ids.map(&:to_s))
        keys = filter_record_key_scopes(keys, scope) unless scope == :all
        count = keys.delete_all
        if count.positive?
          Context.state[:shred_keyring]&.clear
          Retcon.instrument(:shredded, owner_type: model.polymorphic_name, owner_id: ids.map(&:to_s), scope:,
                                       keys: count)
        end
        count
      end

      def filter_record_key_scopes(keys, scope)
        names = [scope.to_s, *declared_purposes.map { |p| Shred.compose_scope(scope, purpose: p) }]
        keys.where(scope: names)
      end

      def resolve_scrub_targets(targets, model)
        if targets.is_a?(ActiveRecord::Relation)
          klass = model || targets.klass
          return [klass, targets.pluck(klass.primary_key)]
        end
        list = Array(targets).compact
        return [model, []] if list.empty?
        return [list.first.class, list.map(&:id)] if list.first.is_a?(ActiveRecord::Base)
        raise ArgumentError, 'pass model: when scrubbing record ids' unless model

        [model, list]
      end

      def apply_field_scrubs(model, ids, changeset, scope:)
        model.delete_sidecar_rows(ids) if model.respond_to?(:delete_sidecar_rows)
        entries = model.respond_to?(:privacy_entries) ? model.privacy_entries.values : []
        shred_fields = entries.select { |e| e.erase == :shred }.map(&:field)
        if shred_fields.any? && Retcon.connection.data_source_exists?(Shred::TABLE)
          Shred.shred_blobs(collect_record_blobs(model, ids, shred_fields))
          shred_owned_record_keys(model, ids, scope:)
        end
        entries.each do |entry|
          case entry.erase
          when :nullify then Redaction.clear_column(model, ids, entry.field, changeset:, remedy: nil)
          when :sentinel then Redaction.clear_column(model, ids, entry.field, changeset:, remedy: entry.sentinel)
          end
        end
      end

      def finalize_scrub_changeset(changeset, reason:, model:, ids:)
        changeset.update!(metadata: { 'reason' => reason, 'table' => model.table_name, 'scrubbed_ids' => ids })
        Retcon.instrument(:redacted, changeset:)
      end
    end
  end
end
