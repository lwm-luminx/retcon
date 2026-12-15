# frozen_string_literal: true

module Retcon
  # Choose a rollout stage when the model loads. Off installs no history callbacks or registry entry.
  module Progressive
    extend ActiveSupport::Concern

    STAGES = %i[off capture enforce].freeze

    class_methods do
      def progressive_retcon(stage: :off, edge: nil, &block)
        stage = stage.to_sym if stage.is_a?(String)
        raise ArgumentError, "unknown Retcon stage: #{stage.inspect}" unless STAGES.include?(stage)
        raise ArgumentError, 'declare progressive_retcon once, instead of including Retcon::Model' if
          defined?(@retcon_stage) || self < Retcon::Model

        @retcon_stage = stage
        return self unless retcon_enabled?

        include(edge ? Retcon::Edge : Retcon::Model)

        retcon_triple(**edge) if edge
        versioned(&block) if block
        self
      end

      def retcon_stage
        return @retcon_stage if defined?(@retcon_stage)

        superclass.respond_to?(:retcon_stage) ? superclass.retcon_stage : :off
      end

      def retcon_enabled? = retcon_stage != :off

      # Explicit preflight only. Declaring a model never probes the schema during application boot.
      def retcon_status
        missing = Progressive.missing_schema(self)
        report = { stage: retcon_stage, missing: }
        return report unless missing.empty?

        report.merge(pending: unscoped.where(retcon_seq: nil).count,
                     dirty: unscoped.where(retcon_dirty: true).where.not(retcon_seq: nil).count)
      end
    end

    def self.missing_schema(model)
      connection = model.connection
      table = model.table_name
      tables = [table, Actor.table_name, Changeset.table_name, Schema.history_table(table)]
      missing = tables.reject { |name| connection.table_exists?(name) }
      return missing if missing.include?(table)

      missing.concat((LIVE_COLUMNS - connection.columns(table).map(&:name)).map { |column| "#{table}.#{column}" })
      missing << 'retcon_seq' unless connection.select_value("SELECT to_regclass('retcon_seq') IS NOT NULL")
      trigger = "retcon_mark_dirty_#{table}"
      active = connection.select_value(<<~SQL)
        SELECT EXISTS (SELECT 1 FROM pg_trigger
          WHERE tgrelid = #{connection.quote(model.quoted_table_name)}::regclass
            AND tgname = #{connection.quote(trigger)} AND tgenabled IN ('O', 'A'))
      SQL
      missing << trigger unless active
      missing
    end
  end
end
