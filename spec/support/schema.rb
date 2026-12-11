# frozen_string_literal: true

module RetconSpec
  # The tables the specs use: venues (uuid ids), events (bigint ids), links (edges) and Retcon's own.
  class Schema < ActiveRecord::Migration[7.1]
    include Retcon::Schema

    TABLES = %w[venue_cards audience_post_stats retcon_projections retcon_sidecar_members venue_ephemera
                post_attachments posts member_bans receipts members notes picks login_events retcon_shred_keys
                retcon_posts retcon_members retcon_notes retcon_links retcon_events retcon_venues links events venues
                retcon_changesets retcon_actors].freeze

    def self.create!
      drop!
      new.migrate(:up)
    end

    def self.drop!
      conn = ActiveRecord::Base.connection
      TABLES.each { |t| conn.execute("DROP TABLE IF EXISTS #{t} CASCADE") }
      conn.execute('DROP SEQUENCE IF EXISTS retcon_seq')
      %w[venues events links notes members posts].each do |t|
        conn.execute("DROP FUNCTION IF EXISTS retcon_mark_dirty_#{t}() CASCADE")
      end
    end

    def change
      enable_extension 'pgcrypto'
      create_retcon_tables
      create_retcon_projections
      create_table :venues, id: :uuid do |t|
        t.string :name, null: false
        t.string :phone
        t.string :tags, array: true, default: []
        t.jsonb :hours, default: {}
        t.date :opened_on
        t.integer :events_count, default: 0, null: false
        t.string :audience
        t.string :search_text
        t.string :event_names, array: true
        t.timestamps
      end
      create_table :events do |t|
        t.references :venue, type: :uuid, foreign_key: true
        t.string :name, null: false
        t.datetime :starts_at
        t.timestamps
      end
      create_table :links do |t|
        t.string :subject_type, null: false
        t.string :subject_id, null: false
        t.string :predicate, null: false
        t.string :object_type, null: false
        t.string :object_id, null: false
        t.string :role
        t.timestamps
      end
      add_index :links, %i[subject_type subject_id predicate object_type object_id], unique: true
      create_retcon_shred_keys
      create_table :notes, id: :uuid do |t|
        t.text :body
        t.text :summary
        t.string :author
        t.timestamps
      end
      create_table :picks do |t|
        t.string :user_id, null: false
        t.string :audience_id, null: false
        t.text :tag_ref
        t.timestamps
      end
      create_table :login_events do |t|
        t.string :ip_address
        t.timestamps
      end
      create_table :members do |t|
        t.string :handle, null: false
        t.string :email
        t.string :phone
        t.string :region
        t.text :secret_tag
        t.timestamps
      end
      create_retcon_sidecar :members do |t|
        t.string :ip_address
        t.string :device_token
      end
      create_retcon_sidecar :venues, table_name: :venue_ephemera, unlogged: true do |t|
        t.string :door_notes
      end
      create_table :posts do |t|
        t.references :member, foreign_key: true
        t.references :reviewer, foreign_key: { to_table: :members }
        t.string :audience_id, null: false
        t.text :body
        t.timestamps
      end
      create_table :post_attachments do |t|
        t.references :post, null: false, foreign_key: true
        t.references :member, null: false, foreign_key: true
        t.string :storage_key, null: false
        t.timestamps
      end
      create_table :member_bans do |t|
        t.references :member, null: false, foreign_key: true
        t.references :created_by, foreign_key: { to_table: :members }
        t.string :audience_id, null: false
        t.timestamps
      end
      create_table :receipts do |t|
        t.references :member, null: false, foreign_key: true
        t.integer :cents, null: false, default: 0
        t.timestamps
      end
      create_retcon_projection :venue_cards, id: :uuid do |t|
        t.string :name, null: false
        t.string :audience
        t.integer :upcoming_count, null: false, default: 0
        t.string :event_names, array: true, default: []
        t.string :roles, array: true, default: []
      end
      create_retcon_projection :audience_post_stats, id: false, unlogged: true do |t|
        t.string :audience_id, null: false
        t.bigint :member_id, null: false
        t.integer :posts_count, null: false, default: 0
        t.index %i[audience_id member_id], unique: true
      end
      version_table :notes
      version_table :venues
      version_table :events
      version_table :links
      version_table :members
      version_table :posts
    end
  end
end
