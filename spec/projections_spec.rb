# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Declarative persisted projections and computed columns' do
  let(:alice) { Retcon::Actor.named('user', 'alice') }
  let(:staff) { Retcon::Actor.named('user', 'staff') }

  after do
    Retcon::Projection.models.delete('VenueCardSpec')
    Retcon::Projection.models.delete('AudiencePostStatSpec')
  end

  it 'maps old and new owner ids in one batch without emitting those ids as projection keys' do
    watcher = Retcon::Projection::Watcher.new(source: Venue, key_spec: :id,
                                              map_keys: ->(ids) { [ids.sum, ids.sum] })
    expect(watcher.keys_for([1, 2], captured: [{ 'id' => 3 }])).to eq([6])
    expect(watcher.keys_for([])).to eq([])
    expect(watcher.all_keys).to eq([])
  end

  def build_venue_card_class(mode: :sync, backup: true)
    Class.new(ActiveRecord::Base) do
      self.table_name = 'venue_cards'
      def self.name = 'VenueCardSpec'

      include Retcon::Projection::Model

      projection mode:, backup:, note: 'Venue directory cache' do
        watches Venue, key: :id
        watches Event, key: :venue_id
        watches(Link) do |row|
          ids = []
          ids << row['subject_id'] if row['subject_type'] == 'Venue'
          ids << row['object_id'] if row['object_type'] == 'Venue'
          ids
        end

        compute do |venue_id|
          venue = Venue.find_by(id: venue_id)
          next nil unless venue

          names = Event.where(venue_id: venue.id).order(:name).pluck(:name)
          roles = Link.where(subject_type: 'Venue', subject_id: venue.id.to_s).order(:role).filter_map(&:role)
          { name: venue.name, audience: venue.audience, upcoming_count: names.size, event_names: names, roles: }
        end
      end
    end
  end

  def build_deferred_post_stats_class(backup: true, allow_unshredded_backup: false)
    Class.new(ActiveRecord::Base) do
      self.table_name = 'audience_post_stats'
      def self.name = 'AudiencePostStatSpec'

      include Retcon::Projection::Model

      projection mode: :deferred, key: %i[audience_id member_id], backup:, allow_unshredded_backup: do
        watches Post, key: %i[audience_id member_id]
        scopes { Post.unscoped.where.not(member_id: nil).distinct.pluck(:audience_id, :member_id) }

        compute do |(aud, mid)|
          count = Post.where(audience_id: aud, member_id: mid).count
          count.positive? ? { posts_count: count } : nil
        end
      end
    end
  end

  describe 'on-demand projections' do
    let(:cards) { build_venue_card_class(mode: :on_demand) }

    it 'fills on first read and invalidates both ends of a move' do
      Retcon.as(alice) do
        a = Venue.create!(name: 'A')
        b = Venue.create!(name: 'B')
        event = Event.create!(name: 'Bingo', venue: a)
        expect(cards.count).to eq(0)
        expect(cards.fetch_projection!(a.id).event_names).to eq(['Bingo'])
        expect(cards.fetch_projection!(b.id).event_names).to eq([])
        event.update!(venue: b)
        expect(cards.count).to eq(0)
        expect(cards.fetch_projection!(b.id).event_names).to eq(['Bingo'])
      end
    end

    it 'expands watcher keys for dependent rows and supports an explicit warm-up' do
      a = Retcon.as(alice) { Venue.create!(name: 'A') }
      b = Retcon.as(alice) { Venue.create!(name: 'B') }
      cards.projection_definition.expand_keys { |keys| keys.include?(a.id) ? [b.id] : [] }
      expect(cards.refresh!([a.id, b.id])).to eq(2)
      expect(cards.count).to eq(2)
      Retcon.as(alice) { a.update!(name: 'Updated') }
      expect(cards.count).to eq(0)
    end

    it 'reuses hits, rolls back eviction, and leaves missing owners uncached' do
      v = Retcon.as(alice) { Venue.create!(name: 'A') }
      first = cards.fetch_projection!(v.id)
      expect(cards.fetch_projection!(v.id).updated_at).to eq(first.updated_at)
      cards.transaction(requires_new: true) do
        expect(cards.invalidate!(v.id)).to eq(1)
        raise ActiveRecord::Rollback
      end
      expect(cards.exists?(v.id)).to be(true)
      Retcon.as(alice) { v.destroy! }
      expect(cards.fetch_projection!(v.id)).to be_nil
    end
  end

  describe 'standalone synchronous projections (Retcon::Projection::Model)' do
    it 'proactively updates across creates, moves, edges, proposals, reverts and purges' do
      cards = build_venue_card_class
      v1 = Retcon.as(alice) { Venue.create!(name: 'Eagle', audience: 'hm') }
      v2 = Retcon.as(alice) { Venue.create!(name: 'Cuff', audience: 'hm') }
      ev = Retcon.as(alice) { Event.create!(venue: v1, name: 'Bingo') }
      Retcon.as(alice) { Link.link!(v1, :featured, ev, role: 'main') }
      expect([cards.find(v1.id).event_names, cards.find(v1.id).roles]).to eq([['Bingo'], ['main']])
      Retcon.as(alice) { ev.update!(venue: v2) }
      expect([cards.find(v1.id).event_names, cards.find(v2.id).event_names]).to eq([[], ['Bingo']])
      ev.retcon_purge!(actor: staff, reason: 'cancelled', history: :delete)
      expect(cards.find(v2.id).event_names).to eq([])
    end

    it 'stays clean across proposals, reverts, tombstones, revives, drift sweeps and rebuild!' do
      cards = build_venue_card_class
      v = Retcon.as(alice) { Venue.create!(name: 'Eagle', audience: 'hm') }
      prop = Retcon.propose(actor: alice) { |p| p.update(v, name: 'Proposed') }
      expect(cards.find(v.id).name).to eq('Eagle')
      applied = prop.apply!(committer: staff)[:changeset]
      expect(cards.find(v.id).name).to eq('Proposed')
      Retcon.revert(applied, actor: staff)
      expect(cards.find(v.id).name).to eq('Eagle')
      Retcon.as(alice) { v.destroy! }
      expect(cards.exists?(v.id)).to be(false)
      Venue.retcon_revive!(v.id, actor: staff)
      expect(cards.find(v.id).name).to eq('Eagle')
    end

    it 'verifies persisted rows, repairs tampered rows on rebuild!, and coalesces inside Projection.pause' do
      cards = build_venue_card_class
      runs = 0
      v = nil
      Retcon::Projection.pause do
        v = Retcon.as(alice) { Venue.create!(name: 'One') }
        Retcon.as(alice) { v.update!(name: 'Two') }
        runs = cards.where(id: v.id).count
      end
      expect([runs, cards.find(v.id).name, cards.verify]).to eq([0, 'Two', []])
      cards.where(id: v.id).update_all(name: 'Stale')
      expect(cards.verify.first[1]).to eq('name')
      expect([cards.rebuild!, cards.verify]).to eq([1, []])
    end
  end

  describe 'composite keys, deferred cursor catch_up! and privacy integration' do
    it 'tracks applied_seq lag, catches up composite-key projections, and drops forgotten data' do
      stats = build_deferred_post_stats_class
      m = Retcon.as(staff) { Member.create!(handle: 'sam') }
      Retcon.as(m) { Post.create!(member: m, audience_id: 'hm', body: 'one') }
      Retcon.as(m) { Post.create!(member: m, audience_id: 'hm', body: 'two') }
      expect([stats.count, stats.lag >= 2]).to eq([0, true])
      res = Retcon::Projection.catch_up_all!['AudiencePostStatSpec']
      expect([res[:refreshed], stats.lag, stats.find_by(audience_id: 'hm', member_id: m.id).posts_count])
        .to eq([1, 0, 2])
      Retcon::Privacy.forget!(m, actor: staff, scope: 'hm')
      stats.catch_up!
      expect(stats.where(audience_id: 'hm', member_id: m.id)).to be_empty
    end

    it 'audits backed-up projections deriving from personal data and excludes backup: false projections' do
      stats = build_deferred_post_stats_class(backup: true)
      kinds = Retcon::Privacy.backup_audit.select { |e| e.table == 'audience_post_stats' }.map(&:kind)
      expect(kinds).to eq([:derived_personal_data])
      build_deferred_post_stats_class(backup: false)
      expect(Retcon::Privacy.backup_excluded_tables).to include('audience_post_stats')
      expect(Retcon::Privacy.backup_audit.map(&:table)).not_to include('audience_post_stats')
      expect(stats.table_name).to eq('audience_post_stats')
    end
  end

  describe 'declarative computed columns on versioned models (Retcon::Model.computed)' do
    def build_computed_venue_class
      Class.new(ActiveRecord::Base) do
        self.table_name = 'venues'
        def self.name = 'ComputedVenueSpec'
        def self.polymorphic_name = 'Venue'

        include Retcon::Model

        computed(:search_text) { |v| [v.name, v.phone].compact.join(' ').downcase }
        computed(:event_names, watches: { Event => :venue_id }) do |v|
          Event.where(venue_id: v.id).order(:name).pluck(:name)
        end
      end
    end

    after do
      Retcon.models.delete('ComputedVenueSpec')
      Retcon::Projection.computed_models.reject! { |k| k.name == 'ComputedVenueSpec' }
    end

    it 'persists computed columns without versioning or drift, and updates across watched child changes' do
      klass = build_computed_venue_class
      v = Retcon.as(alice) { klass.create!(name: 'The Eagle', phone: '555') }
      expect([v.search_text, v.retcon_drifted?]).to eq(['the eagle 555', false])
      expect(klass.retcon_config.tracked_fields).not_to include('search_text', 'event_names')
      ev = Retcon.as(alice) { Event.create!(venue_id: v.id, name: 'Bear Night') }
      expect(v.reload.event_names).to eq(['Bear Night'])
      Retcon::Redaction.nullify(v, :phone, actor: staff, reason: 'privacy')
      expect([v.reload.search_text, klass.retcon_verify_computed, ev.venue_id]).to eq(['the eagle', [], v.id])
    end

    it 'detects tampered computed columns, rebuilds all projections, and validates projection DSL' do
      klass = build_computed_venue_class
      v = Retcon.as(alice) { klass.create!(name: 'Cuff') }
      Retcon.bypass { klass.where(id: v.id).update_all(search_text: 'wrong') }
      expect(klass.retcon_verify_computed.first[1]).to eq('search_text')
      Retcon::Projection.rebuild_all!
      expect([v.reload.search_text, klass.retcon_verify_computed]).to eq(['cuff', []])
      expect { klass.computed(:search_text) }.to raise_error(ArgumentError)
      anon = Class.new(ActiveRecord::Base) { include Retcon::Projection::Model }
      expect { anon.projection(mode: :bogus) }.to raise_error(ArgumentError)
      expect { anon.projection { watches Venue } }.to raise_error(ArgumentError, /compute/)
    end
  end
end
