# frozen_string_literal: true

module Retcon
  module Privacy
    # Right to be Forgotten execution engine and foreign-key coverage audits for Retcon::Privacy.
    module Forget
      AUTHORED_MODES = %i[pseudonymize erase none].freeze
      INTERNAL_TABLES = %w[ar_internal_metadata schema_migrations retcon_actors retcon_changesets
                           retcon_shred_keys].freeze

      # Every declared data_subject rule: [SubjectRule, ...], optionally filtered to one subject type ('User').
      def subject_rules(subject: nil)
        rules = models.values.flat_map(&:privacy_subjects)
        return rules unless subject

        name = subject.respond_to?(:polymorphic_name) ? subject.polymorphic_name : subject.to_s
        rules.select { |r| r.subject.nil? || r.subject == name }
      end

      # Executes Right to be Forgotten for a subject (a record such as a User, or ['User', id]) across every declared
      # model, shred key and Retcon actor/history, in foreign-key dependency order inside one transaction.
      def forget!(subject, actor:, reason: 'right to be forgotten', scope: nil, authored: nil, delete_subject: false,
                  history: nil)
        raise ArgumentError, 'delete_subject: true requires scope: nil' if delete_subject && !scope.nil?

        authored_mode = (authored || (scope.nil? ? :pseudonymize : :none)).to_sym
        unless AUTHORED_MODES.include?(authored_mode)
          raise ArgumentError, "authored must be one of #{AUTHORED_MODES.join(', ')}"
        end

        subject_type, subject_id = Shred.identify(subject)
        ActiveRecord::Base.transaction(requires_new: true) do
          execute_forget(subject:, subject_type:, subject_id:, actor:, reason:, scope:, authored_mode:,
                         delete_subject:, history:)
        end
      end

      # Database foreign keys to target_table (e.g. 'users' or User) that have no matching data_subject rule.
      # Returns [[table, column], ...]; empty means every FK to the subject table is accounted for.
      def unaccounted_subject_columns(target_table = 'users', subject: nil)
        table_name = target_table.respond_to?(:table_name) ? target_table.table_name : target_table.to_s
        subject_name = resolve_subject_name(target_table, table_name, subject)
        rules = subject_rules(subject: subject_name)
        ignored = ignored_subject_audit_tables

        (Retcon.connection.tables - ignored).reject { |t| t.start_with?('retcon_sidecar_') }.sort.flat_map do |table|
          Retcon.connection.foreign_keys(table).select { |fk| fk.to_table == table_name }.filter_map do |fk|
            col = fk.column.to_s
            [table, col] unless rules.any? { |r| r.table == table && r.column == col }
          end
        end
      end

      # Raises Retcon::Error when any database foreign key to target_table lacks a data_subject declaration.
      def verify_subject_coverage!(target_table = 'users', subject: nil)
        missing = unaccounted_subject_columns(target_table, subject:)
        return true if missing.empty?

        names = missing.map { |t, c| "#{t}.#{c}" }.join(', ')
        raise Error, "foreign keys to #{target_table} without data_subject: #{names}"
      end

      private

      def ignored_subject_audit_tables
        history_tables = Retcon.models.values.map { |m| Schema.history_table(m.table_name) }
        sidecar_tables = models.values.flat_map(&:privacy_sidecar_tables)
        INTERNAL_TABLES + history_tables + sidecar_tables
      end

      def resolve_subject_name(target_table, table_name, subject)
        return subject.polymorphic_name if subject.respond_to?(:polymorphic_name)
        return subject.to_s if subject
        return target_table.polymorphic_name if target_table.respond_to?(:polymorphic_name)

        table_name.classify
      end

      def execute_forget(subject:, subject_type:, subject_id:, actor:, reason:, scope:, authored_mode:,
                         delete_subject:, history:)
        counts = { deleted: {}, nullified: {}, scrubbed: {}, custom: {}, shredded_keys: 0, subject_deleted: false }
        changeset = Retcon.changeset(actor:, scope: scope&.to_s, kind: 'redaction', message: 'Right to be forgotten') do
          apply_subject_rules(subject:, subject_type:, subject_id:, actor:, reason:, scope:, history:, counts:)
          counts[:shredded_keys] += crypto_wipe!([subject_type, subject_id], scope: scope.nil? ? :all : scope)
          if delete_subject
            counts[:subject_deleted] =
              purge_subject_record?(subject, subject_type, subject_id, actor:, reason:, history:)
          end
          finalize_forget_changeset(reason:, subject_type:, scope:, counts:)
        end
        authored_result = apply_authored_policy(subject_type, subject_id, actor:, reason:, scope:, mode: authored_mode)
        result = ForgetResult.new(subject_type:, subject_id:, scope: scope&.to_s, deleted: counts[:deleted],
                                  nullified: counts[:nullified], scrubbed: counts[:scrubbed], custom: counts[:custom],
                                  shredded_keys: counts[:shredded_keys], changeset:, authored: authored_result,
                                  subject_deleted: counts[:subject_deleted])
        Retcon.instrument(:forgotten, changeset:, result:)
        result
      end

      def apply_subject_rules(subject:, subject_type:, subject_id:, actor:, reason:, scope:, history:, counts:)
        sorted_privacy_models.each do |model|
          model.privacy_subjects.each do |rule|
            next unless rule.subject.nil? || rule.subject == subject_type

            apply_one_rule(rule, subject:, subject_type:, subject_id:, actor:, reason:, scope:, history:, counts:)
          end
        end
      end

      def apply_one_rule(rule, subject:, subject_type:, subject_id:, actor:, reason:, scope:, history:, counts:)
        act = rule.action_for(!scope.nil?)
        return if act == :keep

        cast_id = rule.model.type_for_attribute(rule.column).cast(subject_id)
        rel = match_live_rows(rule, subject_type, cast_id, scope)
        rule.before&.call(rel, subject:, scope:)
        dispatch_rule_action(act, rule, rel, subject:, subject_type:, cast_id:, scope:, actor:, reason:,
                                             history: history || rule.history, counts:)
      end

      def dispatch_rule_action(act, rule, rel, subject:, subject_type:, cast_id:, scope:, actor:, reason:, history:,
                               counts:)
        case act
        when :delete, :purge, :destroy
          erase_rule_rows(rule, rel, subject_type, cast_id, scope, actor:, reason:, history:, destroy: act == :destroy,
                                                                   counts:)
        when :nullify, :sentinel then nullify_rule_rows(rule, rel, subject_type, cast_id, scope, counts:)
        when :scrub then scrub_rule_rows(rule, rel, actor:, reason:, scope:, counts:)
        when :shred then shred_rule_rows(rule, rel, subject_type, cast_id, scope, counts:)
        when :custom
          ran = rule.handler.call(rel, subject:, scope:)
          counts[:custom][rule.name] = (counts[:custom][rule.name] || 0) + (ran.is_a?(Integer) ? ran : 1)
        end
      end

      def scrub_rule_rows(rule, rel, actor:, reason:, scope:, counts:)
        ids = rel.pluck(rule.model.primary_key)
        return if ids.empty?

        scrub_records!(ids, model: rule.model, actor:, reason:, scope:)
        counts[:scrubbed][rule.table] = (counts[:scrubbed][rule.table] || 0) + ids.size
      end

      def shred_rule_rows(rule, rel, subject_type, cast_id, scope, counts:)
        ids = rel.pluck(rule.model.primary_key) | tombstoned_rule_ids(rule, subject_type, cast_id, scope)
        return if ids.empty?

        counts[:shredded_keys] += crypto_wipe_records!(rule.model, ids, scope: scope.nil? ? :all : scope)
        counts[:scrubbed][rule.table] = (counts[:scrubbed][rule.table] || 0) + ids.size
      end

      def erase_rule_rows(rule, rel, subject_type, cast_id, scope, actor:, reason:, history:, destroy:, counts:)
        live_ids = rel.pluck(rule.model.primary_key)
        ids = live_ids | tombstoned_rule_ids(rule, subject_type, cast_id, scope)
        return if ids.empty?

        Redaction.records(ids, model: rule.model, actor:, reason:, history:, destroy:)
        counts[:deleted][rule.table] = (counts[:deleted][rule.table] || 0) + ids.size
      end

      def nullify_rule_rows(rule, rel, subject_type, cast_id, scope, counts:)
        live_ids = rel.pluck(rule.model.primary_key)
        ids = live_ids | history_field_rule_ids(rule, subject_type, cast_id, scope)
        return if ids.empty?

        cs = rule.model < Retcon::Model ? Context.open.changeset(scope: scope&.to_s) : nil
        Redaction.clear_column(rule.model, ids, rule.column, changeset: cs, value: cast_id, remedy: rule.remedy)
        counts[:nullified][rule.name] = (counts[:nullified][rule.name] || 0) + ids.size
      end

      def match_live_rows(rule, subject_type, cast_id, scope)
        rel = rule.model.unscoped.where(rule.column => cast_id)
        rel = rel.where(rule.polymorphic => subject_type) if rule.polymorphic
        return rel if scope.nil? || rule.scope.nil?
        return rel.where(rule.scope => scope) unless rule.scope.is_a?(Proc)

        rel.merge(rule.model.unscoped.instance_exec(scope, &rule.scope))
      end

      def tombstoned_rule_ids(rule, subject_type, cast_id, scope)
        return [] unless rule.model < Retcon::Model

        pattern = tombstone_pattern(rule, subject_type, cast_id, scope) or return []
        rule.model.retcon_history.where(op: 'tombstone', redacted_by_id: nil)
            .where('value @> ?', pattern.to_json).pluck(:record_id)
      end

      def history_field_rule_ids(rule, subject_type, cast_id, scope)
        return [] unless rule.model < Retcon::Model

        tomb_ids = tombstoned_rule_ids(rule, subject_type, cast_id, scope)
        return tomb_ids if !scope.nil? && !rule.scope.nil? && !scope_filterable_in_history?(rule)

        history = rule.model.retcon_history
        set_scope = history.where(op: 'set', field: rule.column, redacted_by_id: nil,
                                  value: { 'v' => Value.dump(cast_id) })
        set_ids = filter_history_set_ids(rule, subject_type, scope, set_scope)
        tomb_ids | set_ids
      end

      def filter_history_set_ids(rule, subject_type, scope, set_scope)
        history = rule.model.retcon_history
        if rule.polymorphic
          poly = history.where(op: 'set', field: rule.polymorphic, value: { 'v' => subject_type }).select(:record_id)
          set_scope = set_scope.where(record_id: poly)
        end
        return set_scope.distinct.pluck(:record_id) if scope.nil? || rule.scope.nil?

        cast_scope = Value.dump(rule.model.type_for_attribute(rule.scope.to_s).cast(scope))
        in_scope = history.where(op: 'set', field: rule.scope.to_s, value: { 'v' => cast_scope }).select(:record_id)
        live_in_scope = rule.model.unscoped.where(rule.scope => scope).select(rule.model.primary_key)
        (set_scope.where(record_id: in_scope).distinct.pluck(:record_id) |
          set_scope.where(record_id: live_in_scope).distinct.pluck(:record_id))
      end

      def tombstone_pattern(rule, subject_type, cast_id, scope)
        pattern = { rule.column => Value.dump(cast_id) }
        pattern[rule.polymorphic] = subject_type if rule.polymorphic
        return pattern if scope.nil? || rule.scope.nil?
        return nil unless scope_filterable_in_history?(rule)

        col = rule.scope.to_s
        pattern[col] = Value.dump(rule.model.type_for_attribute(col).cast(scope))
        pattern
      end

      def scope_filterable_in_history?(rule) = rule.scope.is_a?(Symbol) || rule.scope.is_a?(String)

      def extra_shred_scopes(subject_type, scope)
        subject_rules(subject: subject_type).filter_map do |rule|
          next unless rule.shred_scope

          rule.shred_scope.is_a?(Proc) ? rule.shred_scope.call(scope) : rule.shred_scope
        end.flatten.map(&:to_s).uniq
      end

      def purge_subject_record?(subject, subject_type, subject_id, actor:, reason:, history:)
        record = subject.is_a?(ActiveRecord::Base) ? subject : find_subject_record(subject_type, subject_id)
        return false unless record

        Redaction.record(record, actor:, reason:, history:)
        true
      end

      def find_subject_record(subject_type, subject_id)
        klass = models[subject_type] || Retcon.models[subject_type] || subject_type.safe_constantize
        return nil unless klass.is_a?(Class) && klass < ActiveRecord::Base

        klass.unscoped.find_by(klass.primary_key => subject_id)
      end

      def finalize_forget_changeset(reason:, subject_type:, scope:, counts:)
        cs = Context.open.created
        return unless cs

        meta = { 'reason' => reason, 'subject_type' => subject_type, 'deleted' => counts[:deleted],
                 'nullified' => counts[:nullified], 'scrubbed' => counts[:scrubbed],
                 'shredded_keys' => counts[:shredded_keys] }
        meta['scope'] = scope.to_s if scope
        cs.update!(metadata: meta)
        Retcon.instrument(:redacted, changeset: cs)
      end

      def apply_authored_policy(subject_type, subject_id, actor:, reason:, scope:, mode:)
        return nil if mode == :none || !Retcon.connection.data_source_exists?(Actor.table_name)

        actors = Actor.where(ref_type: subject_type, ref_id: subject_id, redacted_at: nil).to_a
        return nil if actors.empty?

        if mode == :erase
          actors.map { |a| Redaction.erase(a, by: actor, reason:, scope:) }.last
        else
          pseudonymize_actors(actors, by: actor, reason:)
        end
      end

      def pseudonymize_actors(actors, by:, reason:)
        actors.map do |target|
          Actor.where(on_behalf_of_id: target.id, redacted_at: nil).find_each do |agent|
            Redaction.editor(agent, by:, reason:)
          end
          Redaction.editor(target, by:, reason:)
        end.last
      end

      # Topological sort of registered privacy models so child tables (with FKs to parent tables) are erased first.
      def sorted_privacy_models
        by_table = models.values.index_by(&:table_name)
        deps = fk_dependencies(by_table)
        ordered = []
        visited = {}
        visit = lambda do |table|
          next if visited[table]

          visited[table] = true
          deps.fetch(table, []).each { |child| visit.call(child) }
          ordered << by_table[table]
        end
        by_table.keys.sort.each { |table| visit.call(table) }
        ordered
      end

      def fk_dependencies(by_table)
        deps = Hash.new { |h, k| h[k] = [] }
        by_table.each_key do |table|
          next unless Retcon.connection.data_source_exists?(table)

          Retcon.connection.foreign_keys(table).each do |fk|
            parent = fk.to_table
            deps[parent] << table if parent != table && by_table.key?(parent)
          end
        end
        deps.transform_values(&:sort)
      end
    end
  end
end
