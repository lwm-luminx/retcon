# frozen_string_literal: true

module Retcon
  # Migration helpers, available in migrations as Retcon::Schema methods (include it, or call
  # Retcon::Schema.install(self)):
  #
  #   class InstallRetcon < ActiveRecord::Migration[8.0]
  #     include Retcon::Schema
  #
  #     def change
  #       create_retcon_tables                # retcon_actors, retcon_changesets, the retcon_seq sequence
  #       version_table :venues               # retcon_venues history + live columns + the dirty trigger
  #     end
  #   end
  module Schema
    # The history table for a live table.
    def self.history_table(table) = "retcon_#{table}"

    # The default non-durable sidecar table for a live table.
    def self.sidecar_table(table) = "retcon_sidecar_#{table}"

    def create_retcon_tables
      reversible do |dir|
        dir.up { execute 'CREATE SEQUENCE IF NOT EXISTS retcon_seq' }
        dir.down { execute 'DROP SEQUENCE IF EXISTS retcon_seq' }
      end

      create_table :retcon_actors do |t|
        t.string :kind, null: false, comment: 'user, device, import, research, system, untracked or agent'
        t.string :ref_type, comment: 'The record this actor stands for (User, a device grant); null once redacted'
        t.string :ref_id
        t.string :name, comment: 'A display name, for imports and systems; null once redacted'
        t.string :pseudonym, comment: 'Shown instead of the actor once redacted'
        t.references :on_behalf_of, foreign_key: { to_table: :retcon_actors }, comment: 'Who an agent acts for'
        t.datetime :redacted_at
        t.timestamps
      end
      add_index :retcon_actors, %i[kind ref_type ref_id name on_behalf_of_id], unique: true, nulls_not_distinct: true,
                                                                               where: 'redacted_at IS NULL',
                                                                               name: 'index_retcon_actors_identity'

      create_table :retcon_changesets do |t|
        t.string :kind, null: false, default: 'edit',
                        comment: 'edit, proposal, genesis, catch_up, revert, redaction, merge or import'
        t.string :state, null: false, default: 'applied',
                         comment: 'applied, proposed, rejected, withdrawn, amended or superseded'
        t.string :scope, comment: 'The tenant it belongs to (an audience, say); policy decides what it means'
        t.references :author, null: false, foreign_key: { to_table: :retcon_actors }
        t.references :committer, foreign_key: { to_table: :retcon_actors }, comment: 'Who applied or decided it'
        t.references :parent, foreign_key: { to_table: :retcon_changesets }, comment: 'Amended or grouped under'
        t.bigint :applied_seq, comment: 'Its place in the order of application (retcon_seq)'
        t.text :message
        t.jsonb :metadata, null: false, default: {}
        t.datetime :applied_at
        t.datetime :decided_at
        t.timestamps
      end
      add_index :retcon_changesets, :applied_seq, unique: true
      add_index :retcon_changesets, %i[state scope]
    end

    # The keys table for Retcon::Shred: one key per owner and scope. Keep its rows out of backups
    # (Retcon::Privacy.pg_dump_exclusions), so deleting a key shreds the backup copies too.
    def create_retcon_shred_keys
      create_table :retcon_shred_keys, id: :uuid, default: -> { 'gen_random_uuid()' } do |t|
        t.string :owner_type, null: false
        t.string :owner_id, null: false
        t.string :scope, comment: 'What the key covers for its owner (an audience id, say); null for a general key'
        t.text :secret, null: false, comment: 'The key: r1: base64, or w1: wrapped under the key encryption key'
        t.datetime :created_at, null: false, default: -> { 'CURRENT_TIMESTAMP' }
      end
      add_index :retcon_shred_keys, %i[owner_type owner_id scope], unique: true, nulls_not_distinct: true,
                                                                   name: 'index_retcon_shred_keys_owner'
    end

    # Creates a 1-to-1 non-durable sidecar table for columns that must stay out of backups and out of version history
    # (retcon_sidecar_<table> by default). With unlogged: true, PostgreSQL marks the table UNLOGGED so its writes skip
    # the WAL and physical streaming replicas as well as pg_dump backups.
    def create_retcon_sidecar(table, id_type: nil, table_name: nil, unlogged: false)
      id_type ||= primary_key_type(table)
      sidecar = table_name || Schema.sidecar_table(table)
      create_table sidecar, id: false do |t|
        t.column :record_id, id_type, null: false, primary_key: true
        yield t if block_given?
        t.timestamps
      end
      if unlogged
        reversible { |dir| dir.up { execute "ALTER TABLE #{quote_table_name(sidecar)} SET UNLOGGED" } }
      else
        add_foreign_key sidecar, table, column: :record_id, on_delete: :cascade
      end
    end

    # Creates the watermark table tracking applied_seq cursors for persisted projections (Retcon::Projection::Model).
    def create_retcon_projections
      create_table :retcon_projections, id: false do |t|
        t.string :name, null: false, primary_key: true
        t.bigint :last_seq, null: false, default: 0
        t.datetime :rebuilt_at
        t.timestamps
      end
    end

    # Creates a persisted projection read-model table (with retcon_seq and updated_at columns). Pass id: :uuid,
    # id: :string, or id: false (for composite-key projections); pass unlogged: true for UNLOGGED cache tables.
    def create_retcon_projection(table, id: :bigint, unlogged: false)
      create_table table, id: do |t|
        yield t if block_given?
        t.bigint :retcon_seq, null: false, default: 0 unless t.columns.any? { |c| c.name.to_s == 'retcon_seq' }
        t.datetime :updated_at, null: false unless t.columns.any? { |c| c.name.to_s == 'updated_at' }
      end
      return unless unlogged

      reversible { |dir| dir.up { execute "ALTER TABLE #{quote_table_name(table)} SET UNLOGGED" } }
    end

    # Versions a live table: creates its history table, adds the live columns Retcon keeps, and installs the trigger
    # that marks rows written outside Retcon as dirty. id_type: the live table's primary key type.
    def version_table(table, id_type: nil)
      id_type ||= primary_key_type(table)
      history = Schema.history_table(table)
      create_table history do |t|
        t.bigint :changeset_id, null: false
        t.column :record_id, id_type, null: false
        t.string :op, null: false, comment: 'set, create, tombstone or revive'
        t.string :field, comment: 'For set: the field'
        t.jsonb :value, comment: 'set: {"v": value}; tombstone: the row as it was; null once redacted'
        t.string :salt, comment: 'Random salt of the commitment; null once redacted'
        t.string :commitment, comment: 'SHA-256 of salt and value, kept after redaction'
        t.boolean :applied, null: false, default: false
        t.bigint :seq, comment: 'retcon_seq when applied'
        t.bigint :base_seq, comment: 'The field head the change was made against'
        t.integer :schema_version, null: false, default: 1
        t.bigint :redacted_by_id, comment: 'The redaction changeset that scrubbed this value'
        t.datetime :created_at, null: false
      end
      add_foreign_key history, :retcon_changesets, column: :changeset_id
      add_index history, %i[record_id field seq], name: "index_#{history}_head"
      add_index history, :changeset_id
      add_index history, :value, using: :gin, opclass: :jsonb_path_ops, where: "op = 'tombstone'",
                                 name: "index_#{history}_tombstones"

      add_column table, :retcon_seq, :bigint
      add_column table, :retcon_digest, :string
      add_column table, :retcon_dirty, :boolean, null: false, default: false
      add_index table, :retcon_dirty, where: 'retcon_dirty'
      add_retcon_dirty_trigger(table)
    end

    # A trigger that sets retcon_dirty on rows inserted or updated without Retcon (insert_all, update_all, SQL, the
    # console), so Retcon::Drift only has to look at those rows.
    def add_retcon_dirty_trigger(table)
      function = "retcon_mark_dirty_#{table}"
      reversible do |dir|
        dir.up do
          execute <<~SQL.squish
            CREATE OR REPLACE FUNCTION #{function}() RETURNS trigger AS $$
            BEGIN
              IF current_setting('retcon.writing', true) IS DISTINCT FROM 'on' THEN
                NEW.retcon_dirty := true;
              END IF;
              RETURN NEW;
            END $$ LANGUAGE plpgsql
          SQL
          execute "CREATE TRIGGER #{function} BEFORE INSERT OR UPDATE ON #{quote_table_name(table)} " \
                  "FOR EACH ROW EXECUTE FUNCTION #{function}()"
        end
        dir.down do
          execute "DROP TRIGGER IF EXISTS #{function} ON #{quote_table_name(table)}"
          execute "DROP FUNCTION IF EXISTS #{function}()"
        end
      end
    end

    private

    def primary_key_type(table)
      pk = connection.primary_key(table) || 'id'
      column = connection.columns(table).find { |c| c.name == pk }
      column&.type || :bigint
    end
  end
end
