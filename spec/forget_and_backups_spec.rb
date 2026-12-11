# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Right to be forgotten and backup exclusion metadata' do
  let(:staff) { Retcon::Actor.named('user', 'staff') }
  let(:member) { Retcon.as(staff) { Member.create!(handle: 'sam', email: 'sam@example.com') } }
  let(:other) { Retcon.as(staff) { Member.create!(handle: 'alex', email: 'alex@example.com') } }

  before { PostAttachment.purged_keys.clear }

  describe 'scoped and global Right to be Forgotten' do
    def seed_audiences
      %w[hm hd].to_h do |aud|
        post = Retcon.as(member) { Post.create!(member:, audience_id: aud, body: "secret in #{aud}") }
        PostAttachment.create!(post:, member:, storage_key: "file-#{aud}")
        other_post = Retcon.as(other) { Post.create!(member: other, reviewer: member, audience_id: aud, body: 'ok') }
        Retcon::Shred.key_for(['Member', member.id], scope: "drafts:#{aud}")
        [aud, [post, other_post]]
      end
    end

    it 'forgets a subject in one scope, ordering FKs, running destroy callbacks and leaving other scopes' do
      seeded = seed_audiences
      MemberBan.create!(member:, created_by: member, audience_id: 'hm')
      Receipt.create!(member:, cents: 500)
      res = Retcon::Privacy.forget!(member, actor: staff, scope: 'hm')
      expect(res.deleted).to eq('post_attachments' => 1, 'posts' => 1)
      expect(res.nullified).to eq('posts.reviewer_id' => 1)
      expect(res.shredded_keys).to eq(2)
      expect(PostAttachment.purged_keys).to eq(['file-hm'])
      expect(Post.retcon_history).to be_purged(seeded['hm'].first.id)
      expect(seeded['hm'].last.reload.reviewer_id).to be_nil
      expect(seeded['hd'].first.reload.body).to eq('secret in hd')
      expect(MemberBan.where(member:).count).to eq(1)
    end

    it 'redacts already-tombstoned rows and historical references belonging to the subject' do
      old_post = Retcon.as(member) { Post.create!(member:, audience_id: 'hm', body: 'deleted yesterday') }
      Retcon.as(member) { old_post.destroy! }
      shared = Retcon.as(other) { Post.create!(member: other, reviewer: member, audience_id: 'hm', body: 'hi') }
      Retcon.as(other) { shared.update!(reviewer: other) }
      Retcon::Privacy.forget!(member, actor: staff, scope: 'hm')
      expect(Post.retcon_history).to be_purged(old_post.id)
      reviewer_vals = Post.retcon_history.where(record_id: shared.id, field: 'reviewer_id').map(&:raw_value)
      expect(reviewer_vals).not_to include(member.id)
      expect(shared.reload.reviewer_id).to eq(other.id)
    end

    it 'forgets a subject everywhere, pseudonymizing their actor (and agents) and deleting the subject row' do
      seed_audiences
      MemberBan.create!(member:, created_by: other, audience_id: 'hm')
      ban_by = MemberBan.create!(member: other, created_by: member, audience_id: 'hm')
      receipt = Receipt.create!(member:, cents: 900)
      venue = Retcon.as('bot', on_behalf_of: member) { Venue.create!(name: 'Shared') }
      Receipt.where(id: receipt.id).delete_all
      res = Retcon::Privacy.forget!(member, actor: staff, delete_subject: true)
      expect(res.subject_deleted).to be(true)
      expect(Member.exists?(member.id)).to be(false)
      expect(Member.retcon_history).to be_purged(member.id)
      expect(MemberBan.exists?(ban_by.id)).to be(true)
      expect(ban_by.reload.created_by_id).to be_nil
      expect(venue.retcon_versions.first.changeset.author).to be_redacted
      expect(Retcon::Actor.where(ref_type: 'Member', ref_id: member.id.to_s, redacted_at: nil)).to be_empty
    end

    it 'reverts and scrubs authored edits on shared records when authored: :erase' do
      venue = Retcon.as(other) { Venue.create!(name: 'Eagle', phone: '111', audience: 'hm') }
      Retcon.as(member) { venue.update!(phone: 'member-personal-cell') }
      res = Retcon::Privacy.forget!(member, actor: staff, scope: 'hm', authored: :erase)
      expect(venue.reload.phone).to eq('111')
      expect(res.authored[:redaction]).to be_present
    end

    def build_poly_link_model(seen, counts)
      Class.new(ActiveRecord::Base) do
        self.table_name = 'links'
        include Retcon::Privacy::Model

        data_subject :subject_id, polymorphic: :subject_type, action: :custom, scoped: :custom,
                                  before: ->(rel, **) { seen.concat(rel.pluck(:predicate)) },
                                  handler: ->(rel, **) { counts[:ran] += rel.delete_all }
        data_subject :object_id, polymorphic: :object_type, action: :nullify, remedy: '0', scoped: :nullify
      end
    end

    def seed_poly_links(member_id)
      now = Time.current
      Link.insert_all!([
                         { subject_type: 'Member', subject_id: member_id.to_s, predicate: 'liked',
                           object_type: 'Venue', object_id: 'v1', created_at: now, updated_at: now },
                         { subject_type: 'Venue', subject_id: 'v1', predicate: 'starred_by',
                           object_type: 'Member', object_id: member_id.to_s, created_at: now, updated_at: now }
                       ])
    end

    it 'supports polymorphic subjects, before hooks, custom handlers and non-versioned nullification' do
      seen = []
      counts = { ran: 0 }
      Retcon::Privacy.models['PolyLinkSpec'] = build_poly_link_model(seen, counts)
      seed_poly_links(member.id)
      res = Retcon::Privacy.forget!(member, actor: staff)
      expect([seen, counts[:ran], res.custom['links.subject_id']]).to eq([['liked'], 1, 1])
      expect(Link.find_by(predicate: 'starred_by').object_id).to eq('0')
    ensure
      Retcon::Privacy.models.delete('PolyLinkSpec')
    end

    it 'validates data_subject, data_policy and forget! arguments' do
      anon = Class.new(ActiveRecord::Base) { include Retcon::Privacy::Model }
      expect { anon.data_subject(action: :delete) }.to raise_error(ArgumentError)
      expect { anon.data_subject(:x, action: :fly) }.to raise_error(ArgumentError)
      expect { anon.data_subject(:x, action: :custom) }.to raise_error(ArgumentError, /handler/)
      expect { anon.data_subject(:x, action: :delete, history: :keep) }.to raise_error(ArgumentError)
      expect { anon.data_policy(backup: :never) }.to raise_error(ArgumentError)
      expect { anon.data_policy(purge_history: :keep) }.to raise_error(ArgumentError)
      expect { Retcon::Privacy.forget!(member, actor: staff, scope: 'hm', delete_subject: true) }
        .to raise_error(ArgumentError)
      expect { Retcon::Privacy.forget!(member, actor: staff, authored: :bogus) }.to raise_error(ArgumentError)
    end
  end

  describe 'foreign-key coverage audit' do
    it 'verifies every foreign key to members is covered, and flags missing ones' do
      expect(Retcon::Privacy.unaccounted_subject_columns(Member)).to be_empty
      expect(Retcon::Privacy.verify_subject_coverage!('members')).to be(true)
      expect(Retcon::Privacy.subject_rules(subject: Member).map(&:to_h)).to all(include(subject: 'Member'))
      expect(Retcon::Privacy.unaccounted_subject_columns('venues')).to eq([%w[events venue_id]])
      expect { Retcon::Privacy.verify_subject_coverage!('venues') }
        .to raise_error(Retcon::Error, /events\.venue_id/)
    end
  end

  describe 'explicit backup exclusions and backup audit' do
    after do
      Note.data_policy(backup: true)
      Post.data_policy(backup: true)
      Retcon::Privacy.reset_backup_exclusions!
    end

    it 'excludes both live and history tables for backup: false, and only history for :live_only' do
      Note.data_policy(backup: false, note: 'Sensitive clinical notes')
      Post.data_policy(backup: :live_only, note: 'Live posts kept; redactable history excluded')
      Retcon::Privacy.exclude_from_backup(:retcon_actors, 'outbox_events', note: 'Pseudonymized in place')
      tables = Retcon::Privacy.backup_excluded_tables
      expect(tables).to include('retcon_shred_keys', 'notes', 'retcon_notes', 'retcon_posts',
                                'retcon_actors', 'outbox_events')
      expect(tables).not_to include('posts')
      expect(Retcon::Privacy.report).to include('| posts.body | content | yes | live only |')
      expect(Retcon::Privacy.pg_dump_exclusions).to include('--exclude-table-data=public.retcon_notes',
                                                            '--exclude-table-data=public.retcon_posts',
                                                            '--exclude-table-data=public.retcon_actors')
    end

    it 'audits backed-up tables that still hold unshredded personal, erasable or redactable data' do
      exposures = Retcon::Privacy.backup_audit
      by_table = exposures.group_by(&:table).transform_values { |list| list.map(&:kind) }
      expect(by_table['notes']).to eq([:unshredded_personal_data])
      expect(by_table['retcon_notes']).to eq([:redactable_history])
      expect(by_table['posts']).to eq([:erasable_subject_data])
      expect(by_table['retcon_posts']).to eq([:redactable_history])
      expect(by_table['retcon_actors']).to eq([:redactable_actors])
      expect(by_table).not_to have_key('picks')
    end

    it 'clears backup audit findings when tables are excluded or explicitly opt in' do
      Post.data_policy(backup: :live_only, allow_unshredded_backup: false)
      Note.data_policy(backup: false)
      Retcon::Privacy.exclude_from_backup('retcon_actors')
      tables = Retcon::Privacy.backup_audit.map(&:table)
      expect(tables).not_to include('notes', 'retcon_notes', 'retcon_posts', 'retcon_actors')
      expect(tables).to include('posts')
      Post.data_policy(backup: :live_only, allow_unshredded_backup: true)
      expect(Retcon::Privacy.backup_audit.map(&:table)).not_to include('posts')
    end
  end
end
