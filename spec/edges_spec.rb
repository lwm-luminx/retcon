# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Edges' do
  let(:alice) { Retcon::Actor.named('user', 'alice') }
  let(:venue) { Retcon.as(alice) { Venue.create!(name: 'The Eagle') } }
  let(:event) { Retcon.as(alice) { Event.create!(name: 'Drag Bingo', venue:) } }

  it 'creates an edge once and updates it in place when linked again' do
    link = Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'host') }
    again = Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'sponsor') }
    expect(again.id).to eq(link.id)
    expect(Link.count).to eq(1)
    expect(again.reload.role).to eq('sponsor')
    expect(link.retcon_versions.where(field: 'role').count).to eq(2)
  end

  it 'does not write a changeset when linking an unchanged edge' do
    Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'host') }
    expect { Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'host') } }
      .not_to change(Retcon::Changeset, :count)
  end

  it 'tombstones on unlink, so the live table holds only live edges' do
    link = Retcon.as(alice) { Link.link!(event, :held_at, venue) }
    removed = Retcon.as(alice) { Link.unlink!(event, :held_at, venue) }
    expect(removed.id).to eq(link.id)
    expect(Link.exists?(link.id)).to be(false)
    expect(Link.retcon_history.alive?(link.id)).to be(false)
    expect(Retcon.as(alice) { Link.unlink!(event, :held_at, venue) }).to be_nil
  end

  it 'revives the same row, with its id and history, when the triple is linked again' do
    link = Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'host') }
    Retcon.as(alice) { Link.unlink!(event, :held_at, venue) }
    revived = Retcon.as(alice) { Link.link!(event, :held_at, venue, role: 'cohost') }
    expect(revived.id).to eq(link.id)
    expect(revived.reload.role).to eq('cohost')
    expect(revived.retcon_versions.map(&:op)).to include('create', 'tombstone', 'revive')
    expect(Link.retcon_history.alive?(link.id)).to be(true)
  end

  it 'keeps different predicates as different edges' do
    a = Retcon.as(alice) { Link.link!(event, :held_at, venue) }
    b = Retcon.as(alice) { Link.link!(event, :promoted_by, venue) }
    expect(a.id).not_to eq(b.id)
  end

  it 'builds identities with polymorphic ends cast to the column types' do
    identity = Link.retcon_identity(event, :held_at, venue)
    expect(identity).to eq('subject_type' => 'Event', 'subject_id' => event.id.to_s, 'predicate' => 'held_at',
                           'object_type' => 'Venue', 'object_id' => venue.id)
  end

  describe 'outgoing edge sets' do
    let(:other) { Retcon.as(alice) { Venue.create!(name: 'Annex') } }

    let(:edges) { Link.edges(event, :held_at) }

    it 'adds and subtracts exactly one target at a time' do
      Retcon.as(alice) do
        Link.link!(event, :held_at, venue)
        Link.link!(event, :held_at, other)
        expect(edges.same_members?([venue, other])).to be(true)
        Link.unlink!(event, :held_at, venue)
        expect(edges.same_members?([other])).to be(true)
        expect(Link.unlink!(event, :held_at, venue)).to be_nil
        expect(edges.include?(other)).to be(true)
      end
    end

    it 'isolates discriminators even when replacing with an empty set' do
      columns = Link.retcon_triple_columns.merge(discriminator: 'role')
      allow(Link).to receive(:retcon_triple_columns).and_return(columns)
      Retcon.as(alice) do
        hosts = Link.edges(event, :held_at, discriminator: 'host')
        sponsors = Link.edges(event, :held_at, discriminator: 'sponsor')
        hosts.add!(venue)
        sponsors.add!(other)
        hosts.clear!
        expect(hosts.same_members?([])).to be(true)
        expect(sponsors.same_members?([other])).to be(true)
      end
    end

    it 'applies set algebra to live targets without rewriting retained links' do
      Retcon.as(alice) do
        kept = edges.add!(venue)
        expect(edges.union!(Set[other, venue]).map(&:id)).to include(kept.id)
        expect { edges.union!([other]) }.not_to change(Retcon::Changeset, :count)
        expect(edges.intersection!([venue, event]).map(&:id)).to eq([kept.id])
        edges.symmetric_difference!([venue, other, event, event])
        expect(edges.same_members?([other, event])).to be(true)
        edges.difference!([event, venue])
        expect(edges.same_members?([other])).to be(true)
        expect(edges.clear!).to be_empty
      end
    end

    it 'compares sets without requiring an actor or writing history' do
      Retcon.as(alice) { edges.add!(venue) }
      both = [venue, other]
      expect(edges.subset?([venue])).to be(true)
      expect(edges.proper_subset?(both)).to be(true)
      expect(edges.superset?(both)).to be(false)
      expect(edges.proper_superset?([])).to be(true)
      expect(edges.disjoint?([other])).to be(true)
      expect(edges.intersect?(both)).to be(true)
      expect(edges.same_members?([venue, venue])).to be(true)
    end

    it 'takes another outgoing set as an operand without changing its source' do
      Retcon.as(alice) do
        source = Link.edges(other, :related)
        source.replace!([venue, event])
        edges.union!(source)
        expect(edges.same_members?(source)).to be(true)
        edges.remove!(venue)
        expect(edges.proper_subset?(source)).to be(true)
        expect(source.same_members?([venue, event])).to be(true)
      end
    end

    it 'adds, removes and revives by identity, keeping attributes and the first occurrence order' do
      Retcon.as(alice) do
        original = Link.add_edge!(event, :held_at, venue, role: 'host')
        Link.remove_edge!(event, :held_at, venue)
        links = Link.set_edges!(event, :held_at, [other, venue, other])
        expect(links.map { |link| link[:object_id] }).to eq([other.id, venue.id])
        expect(links.last.id).to eq(original.id)
        expect(links.last.role).to eq('host')
        expect { Link.set_edges!(event, :held_at, [venue, other]) }.not_to change(Retcon::Changeset, :count)
      end
    end

    it 'records additions and tombstones in one reversible changeset' do
      Retcon.as(alice) do
        old = Link.add_edge!(event, :held_at, venue)
        other
        expect { Link.set_edges!(event, :held_at, [other]) }.to change(Retcon::Changeset, :count).by(1)
        expect(Link.pluck(:object_id)).to eq([other.id])
        Retcon.revert(Retcon::Changeset.order(:applied_seq).last, actor: alice)
        expect(Link.pluck(:id)).to eq([old.id])
      end
    end

    it 'clears one target type without touching other types, predicates or subjects' do
      Retcon.as(alice) do
        Link.set_edges!(event, :related, [venue, event])
        a = Link.add_edge!(other, :related, venue)
        b = Link.add_edge!(event, :held_at, venue)
        expect(Link.set_edges!(event, :related, [], to: Venue)).to eq([])
        expect(Link.where(object_type: 'Event').count).to eq(1)
        Link.set_edges!(event, :related, [])
        expect(Link.pluck(:id)).to contain_exactly(a.id, b.id)
      end
    end

    it 'rolls back earlier tombstones when a replacement fails to save' do
      Retcon.as(alice) do
        kept = Link.add_edge!(event, :related, venue)
        replacement = other
        Link.connection.execute("ALTER TABLE links ADD CHECK (object_id <> '#{replacement.id}')")
        expect { Link.set_edges!(event, :related, [replacement]) }.to raise_error(ActiveRecord::StatementInvalid)
        expect(Link.pluck(:id)).to eq([kept.id])
        expect(kept.retcon_versions.where(op: 'tombstone')).to be_empty
      end
    end

    it 'rejects missing sets, invalid targets and identity overrides without losing existing edges' do
      Retcon.as(alice) do
        kept = Link.add_edge!(event, :related, venue)
        expect { Link.link!(event, :related, [venue]) }.to raise_error(ArgumentError)
        expect { Link.unlink!(event, :related, [venue]) }.to raise_error(ArgumentError)
        expect { Link.set_edges!(event, :related, nil) }.to raise_error(ArgumentError)
        expect { Link.set_edges!(event, :related, [Venue.new]) }.to raise_error(ArgumentError)
        expect { Link.set_edges!(event, :related, [event], to: Venue) }.to raise_error(ArgumentError)
        expect { Link.add_edge!(event, :related, venue, predicate: 'else') }.to raise_error(ArgumentError)
        expect(Link.pluck(:id)).to eq([kept.id])
      end
    end
  end
end
