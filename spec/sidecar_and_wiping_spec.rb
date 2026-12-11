# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Column NULLing, sentinels, scoped crypto-wiping and sidecar tables' do
  let(:staff) { Retcon::Actor.named('user', 'staff') }

  def build_scrubbable_member_class
    Class.new(ActiveRecord::Base) do
      self.table_name = 'members'
      def self.name = 'ScrubbedMember'
      def self.polymorphic_name = 'Member'

      include Retcon::Privacy::Model
      include Retcon::Model

      personal_data :handle, kind: :personal, erase: :sentinel, sentinel: '[deleted]'
      personal_data :email, kind: :contact, sentinel: ->(m) { "deleted-#{m.id}@deleted.invalid" }
      personal_data :phone, kind: :contact, erase: :nullify
      personal_data :region, kind: :location, erase: :none
      personal_data :secret_tag, kind: :personal, shred: { owner: :itself, scope: :region, purpose: :tags }
      sidecar_data :ip_address, :device_token, kind: :network, retain: 30.days
      data_subject :id, subject: 'Member', action: :scrub, scoped: :scrub
    end
  end

  def cleanup_registered(*names)
    names.each do |n|
      Retcon::Privacy.models.delete(n)
      Retcon.models.delete(n)
    end
  end

  describe 'column NULLing and sentinel replacement' do
    it 'NULLs columns and replaces NOT NULL columns with static or dynamic sentinels across history' do
      m = Retcon.as(staff) { Member.create!(handle: 'sam', email: 'sam@a.com', phone: '555-0101') }
      Retcon.as(staff) { m.update!(email: 'sam@b.com', phone: '555-0102') }
      Retcon::Redaction.nullify(m, :phone, actor: staff, reason: 'clear phone')
      Retcon::Redaction.sentinel(m, :handle, sentinel: '[deleted]', actor: staff, reason: 'scrub handle')
      Retcon::Redaction.sentinel(m, :email, sentinel: ->(rec) { "anon-#{rec.id}@invalid" }, actor: staff, reason: 'pi')
      m.reload
      expect([m.phone, m.handle, m.email]).to eq([nil, '[deleted]', "anon-#{m.id}@invalid"])
      emails = Member.retcon_history.where(record_id: m.id, field: 'email').order(:id).map(&:raw_value)
      expect(emails).to eq([nil, nil, "anon-#{m.id}@invalid"])
      expect(Retcon.verify(Member)).to be_empty
    end

    it 'supports dynamic sentinels and NULLing on unversioned models and validates arguments' do
      p1 = Pick.create!(user_id: 'u1', audience_id: 'hm', tag_ref: 'a')
      Retcon::Redaction.sentinel(p1, :user_id, sentinel: ->(r) { "anon-#{r.id}" }, actor: staff, reason: 'anon')
      expect(p1.reload.user_id).to eq("anon-#{p1.id}")
      expect { Retcon::Redaction.nullify(p1, actor: staff, reason: 'empty') }.to raise_error(ArgumentError)
      anon = Class.new(ActiveRecord::Base) { include Retcon::Privacy::Model }
      expect { anon.personal_data(:x, kind: :contact, erase: :sentinel) }.to raise_error(ArgumentError, /sentinel/)
      expect { anon.personal_data(:x, kind: :contact, erase: :bogus) }.to raise_error(ArgumentError, /erase/)
      expect { anon.data_subject(:x, action: :sentinel) }.to raise_error(ArgumentError, /sentinel/)
    end

    it 'scrubs a record in place on forget! so foreign keys stay valid while history and sidecars are wiped' do
      klass = build_scrubbable_member_class
      attrs = { handle: 'sam', email: 'sam@x.com', phone: '555', region: 'us', secret_tag: 'vip',
                ip_address: '10.0.0.5', device_token: 'tok-1' }
      m = Retcon.as(staff) { klass.create!(attrs) }
      receipt = Receipt.create!(member_id: m.id, cents: 1200)
      res = Retcon::Privacy.forget!(m, actor: staff)
      m.reload
      expect([res.scrubbed['members'], Receipt.exists?(receipt.id)]).to eq([1, true])
      expect([m.handle, m.email, m.phone, m.region]).to eq(['[deleted]', "deleted-#{m.id}@deleted.invalid", nil, 'us'])
      expect([m.secret_tag, m.ip_address, m.device_token]).to eq([nil, nil, nil])
      expect(klass.retcon_history.where(record_id: m.id, field: 'phone').map(&:raw_value)).to eq([nil, nil])
    ensure
      cleanup_registered('ScrubbedMember')
    end

    it 'supports sentinel replacement on data_subject reference columns and direct privacy_scrub!' do
      klass = build_scrubbable_member_class
      m = Retcon.as(staff) { klass.create!(handle: 'pat', email: 'pat@x.com', phone: '999', ip_address: '1.1.1.1') }
      Retcon.as(staff) { m.privacy_scrub!(reason: 'self-scrub') }
      expect([m.reload.handle, m.phone, m.ip_address]).to eq(['[deleted]', nil, nil])
      expect(Retcon::Privacy.scrub_records!([], actor: staff)).to be_nil
      expect { Retcon::Privacy.scrub_records!([m.id], actor: staff) }.to raise_error(ArgumentError, /model/)
    ensure
      cleanup_registered('ScrubbedMember')
    end
  end

  describe 'scoped and purpose-prefixed crypto-wiping' do
    def build_shred_only_post_class
      Class.new(ActiveRecord::Base) do
        self.table_name = 'posts'
        def self.name = 'ShredOnlyPost'

        include Retcon::Privacy::Model
        include Retcon::Model

        personal_data :body, kind: :content, shred: { owner: :itself, scope: :audience_id, purpose: :alert }
        data_subject :member_id, subject: 'Member', action: :shred, scope: :audience_id
      end
    end

    it 'wipes one purpose in one scope or globally without touching other keys, even inside Shred.cached' do
      k_tribes_hm = Retcon::Shred.key_for(%w[User 9], scope: 'hm', purpose: :tribes)
      k_chat_hm = Retcon::Shred.key_for(%w[User 9], scope: 'hm', purpose: :chat)
      k_tribes_hd = Retcon::Shred.key_for(%w[User 9], scope: 'hd', purpose: :tribes)
      b1 = Retcon::Shred.encrypt('poz', k_tribes_hm, context: 't')
      b2 = Retcon::Shred.encrypt('hello', k_chat_hm, context: 'c')
      b3 = Retcon::Shred.encrypt('sober', k_tribes_hd, context: 't')
      Retcon::Shred.cached do
        expect(Retcon::Shred.decrypt(b1, context: 't')).to eq('poz')
        expect(Retcon::Privacy.crypto_wipe!(%w[User 9], scope: 'hm', purpose: :tribes)).to eq(1)
        expect([Retcon::Shred.decrypt(b1, context: 't'), Retcon::Shred.decrypt(b2, context: 'c')]).to eq([nil, 'hello'])
      end
      expect(Retcon::Privacy.crypto_wipe!(%w[User 9], purpose: :tribes)).to eq(1)
      expect([Retcon::Shred.decrypt(b3, context: 't'), Retcon::Shred.decrypt(b2, context: 'c')]).to eq([nil, 'hello'])
    end

    it 'crypto-wipes matched records on data_subject action: :shred while keeping structural rows' do
      shred_only = build_shred_only_post_class
      m = Retcon.as(staff) { Member.create!(handle: 'kai') }
      p_hm = Retcon.as(staff) { shred_only.create!(member_id: m.id, audience_id: 'hm', body: 'sensitive alert') }
      p_hd = Retcon.as(staff) { shred_only.create!(member_id: m.id, audience_id: 'hd', body: 'other audience') }
      Retcon::Privacy.forget!(m, actor: staff, scope: 'hm')
      expect([shred_only.exists?(p_hm.id), shred_only.find(p_hm.id).body]).to eq([true, nil])
      expect(shred_only.find(p_hd.id).body).to eq('other audience')
    ensure
      cleanup_registered('ShredOnlyPost')
    end
  end

  describe 'non-durable sidecar tables' do
    def build_unlogged_venue_class
      Class.new(ActiveRecord::Base) do
        self.table_name = 'venues'
        def self.name = 'SidecarVenue'

        include Retcon::Privacy::Model
        include Retcon::Model

        sidecar_data :door_notes, kind: :personal, table: :venue_ephemera, retain: 7.days
        sidecar_data :row, kind: :personal, table: :venue_ephemera, retain: 30.days, expire: :row
      end
    end

    def relpersistence(table)
      ActiveRecord::Base.connection.select_value("SELECT relpersistence FROM pg_class WHERE relname = '#{table}'")
    end

    it 'keeps sidecar fields out of backups, history, tombstones and backup_audit, and survives empty restores' do
      klass = build_scrubbable_member_class
      m = Retcon.as(staff) { klass.create!(handle: 'rio', ip_address: '10.1.1.1', device_token: 'abc') }
      Retcon.as(staff) { m.update!(ip_address: '10.1.1.2') }
      expect(klass.sidecar_preload([klass.find(m.id)]).first.ip_address).to eq('10.1.1.2')
      expect(klass.includes(:retcon_sidecar).find(m.id).device_token).to eq('abc')
      expect(klass.retcon_history.where(record_id: m.id).map(&:field)).not_to include('ip_address', 'device_token')
      expect(Retcon::Privacy.backup_excluded_tables).to include('retcon_sidecar_members')
      expect(Retcon::Privacy.report).to include('| retcon_sidecar_members.ip_address | network | no | no (sidecar) |')
      member_audit = Retcon::Privacy.backup_audit.select { |e| e.table.include?('member') }.flat_map(&:fields)
      expect(member_audit).not_to include('ip_address', 'device_token')
      klass.privacy_sidecar_class.delete_all # simulate restoring a pg_dump where sidecar data was excluded
      expect(m.reload.ip_address).to be_nil
    ensure
      cleanup_registered('ScrubbedMember')
    end

    it 'deletes empty sidecar rows, creates UNLOGGED sidecars, sweeps sidecar retention and validates options' do
      v_klass = build_unlogged_venue_class
      expect(relpersistence('venue_ephemera')).to eq('u')
      v = Retcon.as(staff) { v_klass.create!(name: 'Cuff', door_notes: 'check IDs') }
      v_klass.privacy_sidecar_class(:venue_ephemera).where(record_id: v.id).update_all(updated_at: 10.days.ago)
      expect([Retcon::Privacy.sweep!['venue_ephemera.door_notes'], v.reload.door_notes]).to eq([1, nil])
      v.update!(door_notes: 'temp')
      v.update!(door_notes: nil)
      expect(v_klass.privacy_sidecar_class(:venue_ephemera).exists?(record_id: v.id)).to be(false)
      expect { v_klass.sidecar_data(kind: :personal) }.to raise_error(ArgumentError)
      expect { v_klass.sidecar_data(:row, kind: :personal) }.to raise_error(ArgumentError)
    ensure
      cleanup_registered('SidecarVenue')
    end
  end
end
