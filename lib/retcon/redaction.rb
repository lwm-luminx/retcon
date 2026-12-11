# frozen_string_literal: true

module Retcon
  # Removing what history must not keep (privacy requests, DMCA, the right to be forgotten). The one place Retcon
  # changes history rows: it deletes their value and salt and keeps the commitment (or deletes a record's history rows
  # outright when even its existence is sensitive), so history still verifies while the data is gone.
  #
  #   Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'privacy request', remedy: nil)
  #   Retcon::Redaction.record(venue, actor: staff, reason: 'takedown')
  #   Retcon::Redaction.editor(actor, by: staff, reason: 'account deleted')
  #   Retcon::Redaction.erase(actor, by: deletion_job, reason: 'deletion request')
  #
  # Every redaction is a changeset (kind redaction) recording who, when, why and which rows: never what.
  module Redaction
    KEEP = Object.new.freeze
    HISTORY_MODES = %i[redact delete].freeze

    class << self
      # Scrubs a field's values from every version (applied or proposed) of a record and from its tombstone
      # snapshots. value: only versions holding this value (default: every version). remedy: the live value afterwards
      # (a value or Proc ->(record), written as a new version so a rebuild lands on it); Redaction::KEEP leaves live
      # alone. Works on both versioned and non-versioned models.
      def field(record, field, actor:, reason:, value: KEEP, remedy: nil)
        model = record.class
        field = field.to_s
        unless model < Retcon::Model
          clear_column(model, [record.id], field, changeset: nil, value:, remedy:)
          return nil
        end

        nested = !Context.open.nil?
        Retcon.changeset(actor:, kind: 'redaction', message: 'Redaction') do
          changeset = Context.open.changeset(scope: model.retcon_config.scope_for(record))
          stats = scrub_field_rows(model, [record.id], field, changeset, value:, remedy:)
          unless nested
            changeset.update!(metadata: { 'reason' => reason, 'table' => model.table_name, 'record_id' => record.id,
                                          'field' => field, 'version_ids' => stats[:version_ids],
                                          'snapshots' => stats[:snapshots] })
            Retcon.instrument(:redacted, changeset:)
          end
        end
      end

      # Sets one or more columns on a record to NULL and scrubs their prior values from version history and tombstones.
      def nullify(record, *fields, actor:, reason:, value: KEEP)
        raise ArgumentError, 'nullify needs at least one field' if fields.empty?

        fields.flatten.map { |f| field(record, f, actor:, reason:, value:, remedy: nil) }.last
      end

      # Replaces a column on a record with a sentinel (a static value or ->(record) { ... }) and scrubs prior values
      # from version history and tombstones, recording the sentinel as the new head version.
      def sentinel(record, field, sentinel:, actor:, reason:, value: KEEP)
        self.field(record, field, actor:, reason:, value:, remedy: sentinel)
      end

      # Deletes a record and scrubs (or deletes) its entire history, tombstones, shred keys, sidecars and incident
      # edges.
      def record(record, actor:, reason:, history: nil, destroy: false)
        records([record], model: record.class, actor:, reason:, history:, destroy:, single_id: record.id)
      end

      # Purges many records (an Array of records, an ActiveRecord::Relation, or an Array of ids with model:) in one
      # redaction changeset. Returns the Changeset, or nil when targets is empty.
      def records(targets, actor:, reason:, model: nil, history: nil, destroy: false, single_id: nil)
        model, ids = resolve_targets(targets, model)
        return nil if ids.empty?

        mode = resolve_history_mode(model, history)
        nested = !Context.open.nil?
        scope = single_scope(targets, model)
        Retcon.changeset(actor:, kind: 'redaction', message: 'Record redaction') do
          changeset = Context.open.changeset(scope:)
          stats = purge_model_records(model, ids, changeset, mode:, destroy:)
          unless nested
            changeset.update!(metadata: record_metadata(reason:, model:, ids:, single_id:, mode:, stats:))
            Retcon.instrument(:redacted, changeset:)
          end
        end
      end

      # Clears (or replaces with a static value or ->(record) sentinel proc) a column across records, scrubbing
      # matching values from history and tombstones when the model is versioned.
      def clear_column(model, ids, field, changeset:, value: KEEP, remedy: nil)
        field = field.to_s
        return 0 if ids.empty?
        return clear_unversioned_column(model, ids, field, value:, remedy:) unless model < Retcon::Model

        scrub_field_rows(model, ids, field, changeset, value:, remedy:)[:updated]
      end

      # Replaces an editor's identity with a pseudonym. Their edits stay, grouped under the pseudonym for audit and
      # revert.
      def editor(target, by:, reason:)
        target = Actor.resolve(target)
        Retcon.changeset(actor: by, kind: 'redaction', message: 'Editor redaction',
                         metadata: { 'reason' => reason, 'actor_id' => target.id }) do
          Context.open.changeset
          target.pseudonymize!
        end
      end

      # An automated personal deletion request: reverts the requester's own changes, scrubs the values they wrote,
      # and pseudonymizes them (when unscoped).
      def erase(target, by:, reason:, scope: nil)
        target = Actor.resolve(target)
        scope = scope&.to_s
        ActiveRecord::Base.transaction(requires_new: true) do
          result = Retcon.revert_actor(target, actor: by, scope:, message: 'Revert for deletion request')
          meta = { 'reason' => reason, 'actor_id' => target.id }.tap { |m| m['scope'] = scope if scope }
          redaction = Retcon.changeset(actor: by, scope:, kind: 'redaction', message: 'Deletion request',
                                       metadata: meta) do
            changeset = Context.open.changeset(scope:)
            scrub_authored_versions(target, changeset, scope:)
            target.pseudonymize! if scope.nil?
          end
          result.to_h.merge(redaction:)
        end
      end

      private

      def clear_unversioned_column(model, ids, field, value:, remedy:)
        return 0 if remedy.equal?(KEEP)

        scope = model.unscoped.where(model.primary_key => ids)
        scope = scope.where(field => value) unless value.equal?(KEEP)
        return scope.update_all(field => remedy) unless remedy.is_a?(Proc)

        rows = scope.to_a
        rows.each { |rec| rec.update_columns(field => remedy.call(rec)) }
        rows.size
      end

      def scrub_authored_versions(target, changeset, scope:)
        authored = scope ? Changeset.where(author_id: target.id, scope:) : Changeset.where(author_id: target.id)
        Retcon.models.each_value do |model|
          model.retcon_history.where(changeset_id: authored.select(:id), op: 'set', redacted_by_id: nil)
               .update_all(value: nil, salt: nil, redacted_by_id: changeset.id)
        end
      end

      def scrub_field_rows(model, record_ids, field, changeset, value:, remedy:)
        history = model.retcon_history
        rows = history.where(record_id: record_ids, field:, op: 'set', redacted_by_id: nil)
        rows = rows.to_a.select { |r| Value.same?(r.raw_value, value) } unless value.equal?(KEEP)
        version_ids = rows.map(&:id)
        history.where(id: version_ids).update_all(value: nil, salt: nil, redacted_by_id: changeset.id)
        snapshots = scrub_tombstone_field(history, record_ids, field, value)
        { version_ids:, snapshots:, updated: write_field_remedy(model, record_ids, field, changeset, value:, remedy:) }
      end

      def scrub_tombstone_field(history, record_ids, field, value)
        snapshots = history.where(record_id: record_ids, op: 'tombstone').where('value ? :f', f: field)
        snapshots = snapshots.where('value @> ?', { field => Value.dump(value) }.to_json) unless value.equal?(KEEP)
        count = snapshots.count
        snapshots.update_all(['value = value - ?', field]) if count.positive?
        count
      end

      def write_field_remedy(model, record_ids, field, changeset, value:, remedy:)
        return 0 if remedy.equal?(KEEP)

        updated = 0
        record_ids.each do |rid|
          live = model.unscoped.find_by(model.primary_key => rid)
          next if !value.equal?(KEEP) && live && !Value.same?(Value.dump(live.read_attribute(field)), Value.dump(value))

          resolved = remedy.is_a?(Proc) ? remedy.call(live || model.new(model.primary_key => rid)) : remedy
          heads = model.retcon_history.heads(rid)
          Projection.update(model, rid, { field => resolved }, seq: changeset.applied_seq, validate: false) if live
          updated += 1 if live
          model.retcon_history.write(changeset, [{ record_id: rid, op: 'set', field:, value: resolved,
                                                   base_seq: heads[field]&.seq }], applied: true)
        end
        updated
      end

      def resolve_targets(targets, model)
        return [model || targets.klass, targets.pluck((model || targets.klass).primary_key)] if
          targets.is_a?(ActiveRecord::Relation)

        list = Array(targets).compact
        return [model, []] if list.empty?
        return [list.first.class, list.map(&:id)] if list.first.is_a?(ActiveRecord::Base)
        raise ArgumentError, 'pass model: when purging record ids' unless model

        [model, list]
      end

      def resolve_history_mode(model, history)
        default = model.respond_to?(:privacy_purge_history) ? model.privacy_purge_history : :redact
        mode = (history || default).to_sym
        raise ArgumentError, 'history must be :redact or :delete' unless HISTORY_MODES.include?(mode)

        mode
      end

      def single_scope(targets, model)
        return nil unless model && model < Retcon::Model && targets.is_a?(Array) && targets.size == 1

        first = targets.first
        first.is_a?(ActiveRecord::Base) ? model.retcon_config.scope_for(first) : nil
      end

      def purge_model_records(model, ids, changeset, mode:, destroy:)
        Projection.capture_before_purge(model, ids)
        purge_incident_edges(model, ids, changeset, mode:)
        model.delete_sidecar_rows(ids) if model.respond_to?(:delete_sidecar_rows)
        delete_live_rows(model, ids, destroy:)
        shred_record_keys(model, ids)
        return { version_ids: [], snapshots: 0, versions_deleted: 0 } unless model < Retcon::Model

        mode == :delete ? delete_model_history(model, ids, changeset) : redact_model_history(model, ids, changeset)
      end

      def purge_incident_edges(model, ids, changeset, mode:)
        Retcon.models.each_value do |edge_model|
          next if edge_model == model || !(edge_model < Retcon::Edge)

          edge_ids = incident_edge_ids(edge_model, model, ids)
          purge_model_records(edge_model, edge_ids, changeset, mode:, destroy: false) if edge_ids.any?
        end
      end

      def incident_edge_ids(edge_model, model, ids)
        cols = edge_model.retcon_triple_columns
        [cols[:subject], cols[:object]].select { |pair| pair.size == 2 }.flat_map do |type_col, id_col|
          cast_ids = ids.map { |i| edge_model.type_for_attribute(id_col).cast(i) }
          live = edge_model.unscoped.where(type_col => model.polymorphic_name, id_col => cast_ids)
                           .pluck(edge_model.primary_key)
          hist = history_edge_ids(edge_model, type_col, id_col, model.polymorphic_name, cast_ids)
          live | hist
        end.uniq
      end

      def history_edge_ids(edge_model, type_col, id_col, poly_name, cast_ids)
        history = edge_model.retcon_history
        dumped = cast_ids.map { |i| { 'v' => Value.dump(i) } }
        by_set = history.where(op: 'set', field: type_col, value: { 'v' => poly_name })
                        .where(record_id: history.where(op: 'set', field: id_col, value: dumped).select(:record_id))
                        .pluck(:record_id)
        by_tomb = cast_ids.flat_map do |i|
          pattern = { type_col => poly_name, id_col => Value.dump(i) }.to_json
          history.where(op: 'tombstone').where('value @> ?', pattern).pluck(:record_id)
        end
        by_set | by_tomb
      end

      def delete_live_rows(model, ids, destroy:)
        if destroy
          model.unscoped.where(model.primary_key => ids).find_each do |rec|
            rec.instance_variable_set(:@retcon_purging, true)
            Context.writing { rec.destroy! }
          end
        else
          Context.writing { model.unscoped.where(model.primary_key => ids).delete_all }
        end
      end

      def shred_record_keys(model, ids)
        return unless Retcon.connection.data_source_exists?(Shred::TABLE)

        string_ids = ids.map(&:to_s)
        count = Shred::Key.where(owner_type: model.polymorphic_name, owner_id: string_ids).delete_all
        return unless count.positive?

        Retcon.instrument(:shredded, owner_type: model.polymorphic_name, owner_id: string_ids, scope: :all, keys: count)
      end

      def redact_model_history(model, ids, changeset)
        history = model.retcon_history
        version_ids = history.where(record_id: ids, op: 'set', redacted_by_id: nil).pluck(:id)
        history.where(id: version_ids).update_all(value: nil, salt: nil, redacted_by_id: changeset.id)
        snapshots = history.where(record_id: ids, op: 'tombstone').count
        history.where(record_id: ids, op: 'tombstone').update_all(value: nil, redacted_by_id: changeset.id)
        write_terminal_tombstones(history, ids, changeset)
        { version_ids:, snapshots:, versions_deleted: 0 }
      end

      def write_terminal_tombstones(history, ids, changeset)
        now = Time.current
        version = history.config.schema_version
        needed = ids.reject { |rid| history.purged?(rid) }
        return if needed.empty?

        history.insert_all!(needed.map do |rid|
          { changeset_id: changeset.id, record_id: rid, op: 'tombstone', field: nil, value: nil,
            salt: nil, commitment: nil, applied: true, seq: changeset.applied_seq, base_seq: nil,
            schema_version: version, redacted_by_id: changeset.id, created_at: now }
        end)
      end

      def delete_model_history(model, ids, changeset)
        affected_proposals = Changeset.proposed.where(
          id: model.retcon_history.where(record_id: ids, applied: false).select(:changeset_id)
        ).pluck(:id)
        deleted = model.retcon_history.where(record_id: ids).delete_all
        withdraw_empty_proposals(affected_proposals, changeset.author)
        { version_ids: [], snapshots: 0, versions_deleted: deleted }
      end

      def withdraw_empty_proposals(proposal_ids, actor)
        return if proposal_ids.empty?

        Changeset.proposed.where(id: proposal_ids).find_each do |proposal|
          proposal.withdraw!(by: actor) if proposal.versions.empty?
        end
      end

      def record_metadata(reason:, model:, ids:, single_id:, mode:, stats:)
        if mode == :delete
          return { 'reason' => reason, 'table' => model.table_name, 'history' => 'delete',
                   'records_deleted' => ids.size, 'versions_deleted' => stats[:versions_deleted] }
        end

        base = { 'reason' => reason, 'table' => model.table_name, 'history' => 'redact',
                 'record_ids' => ids, 'version_ids' => stats[:version_ids], 'snapshots' => stats[:snapshots] }
        single_id ? base.merge('record_id' => single_id) : base
      end
    end
  end
end
