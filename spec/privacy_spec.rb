# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Privacy and crypto-shredding' do
  def raw(record, field) = record.class.unscoped.where(id: record.id).pick(field)

  describe Retcon::Shred do
    it 'encrypts per owner with a random IV and decrypts until the key is shredded' do
      key = described_class.key_for(%w[User 1], scope: 'a')
      one = described_class.encrypt('sober', key, context: 'picks.tag_ref')
      two = described_class.encrypt('sober', key, context: 'picks.tag_ref')
      expect(one).to start_with('rs1:')
      expect(one).not_to eq(two)
      expect(described_class.decrypt(one, context: 'picks.tag_ref')).to eq('sober')
      expect(described_class.key_for(%w[User 1], scope: 'a')).to eq(key)
      expect(described_class.shred(%w[User 1])).to eq(1)
      expect(described_class.decrypt(one, context: 'picks.tag_ref')).to be_nil
      expect(described_class).to be_shredded(one)
    end

    it 'binds the context, keeps types and passes plaintext through' do
      key = described_class.key_for(%w[User 2])
      blob = described_class.encrypt({ 'n' => 3 }, key, context: 'a.b')
      expect(described_class.decrypt(blob, context: 'a.b')).to eq('n' => 3)
      expect { described_class.decrypt(blob, context: 'a.c') }.to raise_error(OpenSSL::Cipher::CipherError)
      expect(described_class.decrypt('legacy', context: 'a.b')).to eq('legacy')
      expect(described_class.encrypt(nil, key, context: 'a.b')).to be_nil
      expect(described_class.key_for(%w[User 3], create: false)).to be_nil
    end

    it 'shreds one scope and leaves the others' do
      a = described_class.encrypt('x', described_class.key_for(%w[User 4], scope: 'a'), context: 'c')
      b = described_class.encrypt('y', described_class.key_for(%w[User 4], scope: 'b'), context: 'c')
      expect(described_class.shred(%w[User 4], scope: 'a')).to eq(1)
      expect([a, b].map { |b| described_class.decrypt(b, context: 'c') }).to eq([nil, 'y'])
    end

    it 'shreds only matching owners and invalidates preloaded keys without loading the relation' do
      staff = Retcon::Actor.named('user', 'staff')
      venues = Retcon.as(staff) { %w[a a b].map { |audience| Venue.create!(name: 'Hall', audience:) } }
      owners = Venue.where(audience: 'a').select(:name)
      blobs = [*venues, ['Other', venues.first.id]].map do |owner|
        described_class.encrypt('x', described_class.key_for(owner), context: 'c')
      end
      described_class.cached do
        described_class.preload(blobs)
        expect(described_class.shred_owners(owners)).to eq(2)
        expect(blobs.map { |blob| described_class.decrypt(blob, context: 'c') }).to eq([nil, nil, 'x', 'x'])
        expect(described_class.shred_owners(owners)).to eq(0)
      end
      expect(owners).not_to be_loaded
    end

    it 'respects scope and purpose for bulk shredding' do
      venue = Retcon.as(Retcon::Actor.named('user', 'staff')) { Venue.create!(name: 'Hall') }
      owners = Venue.where(id: venue.id)
      described_class.key_for(venue, scope: 'a', purpose: :chat)
      described_class.key_for(venue, scope: 'b', purpose: :chat)
      described_class.key_for(venue, scope: 'a')
      expect(described_class.shred_owners(owners.none)).to eq(0)
      expect(described_class.shred_owners(owners, scope: 'a', purpose: :chat)).to eq(1)
      expect(described_class.key_for(venue, scope: 'a', purpose: :chat, create: false)).to be_nil
      expect(described_class.shred_owners(owners, purpose: :chat)).to eq(1)
      expect(described_class.shred_owners(owners, scope: 'a')).to eq(1)
    end

    it 'reports the count once for integer owners, including when retried' do
      event = Retcon.as(Retcon::Actor.named('user', 'staff')) { Event.create!(name: 'Show') }
      described_class.key_for(event)
      notifications = []
      listener = ->(*, payload) { notifications << payload }
      ActiveSupport::Notifications.subscribed(listener, 'shredded.retcon') do
        2.times { described_class.shred_owners(Event.where(id: event.id)) }
      end
      expect(notifications).to eq([{ owner_type: 'Event', scope: :all, purpose: nil, keys: 1 }])
      expect(Event.exists?(event.id)).to be(true)
    end

    it 'rejects non-owner input and deletion of unrelated rows' do
      expect { described_class.shred_owners([]) }.to raise_error(ArgumentError)
      expect { described_class.delete_keys(Venue.all) }.to raise_error(ArgumentError)
    end

    it 'wraps stored keys under the key encryption key' do
      described_class.key_encryption_key = SecureRandom.random_bytes(32)
      key = described_class.key_for(%w[User 5])
      expect(key.secret).to start_with('w1:')
      blob = described_class.encrypt('x', key, context: 'c')
      expect(described_class.decrypt(blob, context: 'c')).to eq('x')
      described_class.key_encryption_key = nil
      expect { described_class.decrypt(blob, context: 'c') }.to raise_error(Retcon::Error)
      expect { described_class.key_encryption_key = 'short' }.to raise_error(ArgumentError)
    ensure
      described_class.key_encryption_key = nil
    end

    it 'keeps keys readable across a key encryption key rotation and rewraps them' do
      old_kek = SecureRandom.random_bytes(32)
      described_class.key_encryption_key = old_kek
      blob = described_class.encrypt('x', described_class.key_for(%w[User 6]), context: 'c')
      described_class::Key.insert_all([{ owner_type: 'User', owner_id: '7', secret: described_class.wrap('k' * 32) }])
      described_class.key_encryption_key = SecureRandom.random_bytes(32)
      described_class.previous_key_encryption_keys = [old_kek]
      expect(described_class.decrypt(blob, context: 'c')).to eq('x')
      expect(described_class.rewrap!).to eq(rewrapped: 2, unreadable: 0)
      described_class.previous_key_encryption_keys = []
      expect(described_class.decrypt(blob, context: 'c')).to eq('x')
      expect(described_class.rewrap!).to eq(rewrapped: 0, unreadable: 0)
    ensure
      described_class.key_encryption_key = nil
      described_class.previous_key_encryption_keys = []
    end

    it 'counts keys no known key encryption key opens' do
      described_class.key_encryption_key = SecureRandom.random_bytes(32)
      described_class.key_for(%w[User 8])
      described_class.key_encryption_key = SecureRandom.random_bytes(32)
      expect(described_class.rewrap!).to eq(rewrapped: 0, unreadable: 1)
      expect { described_class.previous_key_encryption_keys = ['short'] }.to raise_error(ArgumentError)
      described_class.key_encryption_key = nil
      expect { described_class.rewrap! }.to raise_error(Retcon::Error)
    ensure
      described_class.key_encryption_key = nil
    end

    it 'reads each key once inside a cached block' do
      blobs = Array.new(3) { |i| described_class.encrypt(i, described_class.key_for(['User', i]), context: 'c') }
      queries = 0
      counter = ->(*, payload) { queries += 1 if payload[:sql].include?('retcon_shred_keys') }
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
        described_class.cached do
          described_class.preload(blobs)
          expect(blobs.map { |b| described_class.decrypt(b, context: 'c') }).to eq([0, 1, 2])
        end
      end
      expect(queries).to eq(1)
    end
  end

  describe Retcon::Privacy::Model do
    it 'encrypts a record under its own key, and destroying it shreds the key' do
      note = Note.create!(body: 'panic attack at the bar', author: 'sam')
      expect(raw(note, :body)).to start_with('rs1:')
      expect(raw(note, :author)).to eq('sam')
      expect(Note.find(note.id).plain_attributes).to include('body' => 'panic attack at the bar', 'author' => 'sam')
      expect(note.reload.body).to eq('panic attack at the bar')
      expect(Retcon::Shred::Key.where(owner_type: 'Note', owner_id: note.id).count).to eq(1)
      copy = raw(note, :body)
      note.shred!
      note.update!(body: nil, summary: nil)
      expect(Retcon::Shred::Key.where(owner_type: 'Note', owner_id: note.id)).to be_empty
      note.destroy!
      expect(Retcon::Shred.decrypt(copy, context: 'notes.body')).to be_nil
    end

    it 'keeps only ciphertext in history and shreds a live record with shred!' do
      note = Retcon.as(Retcon::Actor.named('user', 'sam')) { Note.create!(body: 'first') }
      Retcon.as(Retcon::Actor.named('user', 'sam')) { note.update!(body: 'second', summary: 'brief') }
      stored = Note.retcon_history.where(record_id: note.id, field: 'body').map(&:raw_value)
      expect(stored).to all(start_with('rs1:'))
      note.shred!
      fresh = Note.find(note.id)
      expect([fresh.body, fresh.summary]).to eq([nil, nil])
    end

    it 'matches tribe-style picks across people by decrypting in memory' do
      picks = [%w[u1 sober], %w[u2 sober], %w[u3 bears]].map do |user, tag|
        Pick.create!(user_id: user, audience_id: 'hm', tag_ref: tag)
      end
      expect(picks.map { |p| raw(p, :tag_ref) }.uniq.size).to eq(3)
      matches = Retcon::Shred.cached do
        Pick.shred_preload(Pick.where(audience_id: 'hm').to_a).group_by(&:tag_ref).transform_values do |v|
          v.map(&:user_id)
        end
      end
      expect(matches).to eq('sober' => %w[u1 u2], 'bears' => %w[u3])
      Retcon::Shred.shred(%w[User u1], scope: 'hm')
      expect(Pick.where(audience_id: 'hm').map(&:tag_ref)).to contain_exactly(nil, 'sober', 'bears')
    end

    it 'leaves unchanged ciphertext alone and backfills plaintext rows' do
      pick = Pick.create!(user_id: 'u9', audience_id: 'hm', tag_ref: 'x')
      before = raw(pick, :tag_ref)
      Pick.find(pick.id).update!(updated_at: Time.current)
      expect(raw(pick, :tag_ref)).to eq(before)
      Pick.where(id: pick.id).update_all(tag_ref: 'legacy')
      expect(Pick.shred_backfill!).to eq(1)
      expect(raw(pick, :tag_ref)).to start_with('rs1:')
      expect(Pick.find(pick.id).tag_ref).to eq('legacy')
    end

    it 'rejects unknown kinds and malformed declarations' do
      expect { Class.new(ActiveRecord::Base) { include Retcon::Privacy::Model }.personal_data(:x, kind: :shoe) }
        .to raise_error(ArgumentError, /unknown data kind/)
      expect { Class.new(ActiveRecord::Base) { include Retcon::Privacy::Model }.personal_data(:row, kind: :health) }
        .to raise_error(ArgumentError, /:row/)
    end
  end

  describe Retcon::Privacy do
    it 'lists the catalog, backup exclusions and a report' do
      expect(described_class.catalog(kind: :health).map(&:name)).to contain_exactly('notes.body', 'notes.summary',
                                                                                    'picks.tag_ref')
      expect(described_class.backup_excluded_tables).to eq(%w[retcon_shred_keys picks])
      expect(described_class.pg_dump_exclusions).to eq(%w[--exclude-table-data=public.retcon_shred_keys
                                                          --exclude-table-data=public.picks])
      expect(described_class.report(kind: :health)).to include('| picks.tag_ref | health | yes | no | - |')
      expect(described_class.catalog.find { |e| e.name == 'notes.body' }.to_h).to include(model: 'Note', backup: true)
    end

    it 'sweeps expired fields and rows' do
      now = Time.current
      old = LoginEvent.create!(ip_address: '10.0.0.1', created_at: now - 100.days)
      ancient = LoginEvent.create!(ip_address: '10.0.0.2', created_at: now - 400.days)
      fresh = LoginEvent.create!(ip_address: '10.0.0.3', created_at: now - 1.day)
      expect(described_class.sweep!(now:)).to eq('login_events.ip_address' => 2, 'login_events.row' => 1)
      expect(LoginEvent.exists?(ancient.id)).to be(false)
      expect([old.reload.ip_address, fresh.reload.ip_address]).to eq([nil, '10.0.0.3'])
    end
  end
end
