# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Redaction' do
  let(:alice) { Retcon::Actor.named('user', 'alice') }
  let(:doxxer) { Retcon::Actor.named('user', 'doxxer') }
  let(:staff) { Retcon::Actor.named('user', 'staff') }
  let!(:venue) { Retcon.as(alice) { Venue.create!(name: 'Eagle', phone: '1', audience: 'hm') } }

  it 'scrubs a value from every version and proposal, keeping commitments' do
    Retcon.as(doxxer) { venue.update!(phone: '206-555-0199') }
    proposal = Retcon.propose(actor: doxxer) { |p| p.update(venue, phone: '206-555-0199') }
    redaction = Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'privacy', value: '206-555-0199',
                                                       remedy: '1')
    rows = Venue.retcon_history.where(record_id: venue.id, field: 'phone').order(:id).to_a
    expect(rows.map(&:raw_value)).to eq(['1', nil, nil, '1'])
    expect(rows.select(&:redacted?).map(&:commitment)).to all(be_present)
    expect(rows).to all(be_verified)
    expect(venue.reload.phone).to eq('1')
    expect(redaction.metadata).to include('reason' => 'privacy', 'field' => 'phone')
    expect(redaction.metadata.to_json).not_to include('206-555-0199')
    expect(proposal.reload.changes.values.first['phone']).to be_nil
    expect(Retcon.verify(Venue)).to be_empty
  end

  it 'scrubs tombstone snapshots' do
    Retcon.as(alice) { venue.update!(phone: 'secret') }
    Retcon.as(alice) { venue.destroy! }
    Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'privacy', remedy: Retcon::Redaction::KEEP)
    expect(Venue.retcon_history.find_by(record_id: venue.id, op: 'tombstone').value).not_to have_key('phone')
  end

  it 'detects a tampered value through its commitment' do
    row = Venue.retcon_history.find_by(record_id: venue.id, field: 'name')
    Venue.retcon_history.where(id: row.id).update_all(value: { 'v' => 'Forged' })
    expect(row.reload).not_to be_verified
  end

  it 'pseudonymizes an editor and keeps their edits grouped' do
    Retcon.as(doxxer) { venue.update!(name: 'X') }
    Retcon::Redaction.editor(doxxer, by: staff, reason: 'account deleted')
    expect(doxxer.reload).to be_redacted
    expect(doxxer.label).to start_with('editor-')
    expect(Retcon::Changeset.where(author: doxxer).count).to eq(1)
    expect(Retcon::Actor.named('user', 'doxxer')).not_to eq(doxxer)
  end

  it "erases only the requester's own edits, sending overlaps to review" do
    Retcon.as(doxxer) { venue.update!(name: 'Mine', phone: 'mine') }
    Retcon.as(alice) { venue.reload.update!(phone: 'alice') }
    result = Retcon::Redaction.erase(doxxer, by: staff, reason: 'deletion request')
    expect(venue.reload.attributes.slice('name', 'phone')).to eq('name' => 'Eagle', 'phone' => 'alice')
    expect(result[:review].changes.values.first).to eq('phone' => '1')
    authored = Venue.retcon_history.joins(:changeset).where(retcon_changesets: { author_id: doxxer.id })
    expect(authored.map(&:raw_value)).to all(be_nil)
    expect(doxxer.reload).to be_redacted
  end

  it 'erases authored edits in one scope without pseudonymizing the editor elsewhere' do
    other = Retcon.as(doxxer) { Venue.create!(name: 'Garage', audience: 'hd') }
    Retcon.as(doxxer) { venue.update!(phone: 'scoped-secret') }
    Retcon::Redaction.erase(doxxer, by: staff, reason: 'left audience', scope: 'hm')
    expect(venue.reload.phone).to eq('1')
    expect(other.reload.name).to eq('Garage')
    expect(doxxer.reload).not_to be_redacted
  end

  describe 'record purge' do
    it 'deletes a record, redacts all versions and tombstones, and blocks revive and proposals' do
      Retcon.as(doxxer) { venue.update!(phone: '555-9999') }
      proposal = Retcon.propose(actor: doxxer) { |p| p.update(venue, phone: '555-0000') }
      cs = venue.retcon_purge!(actor: staff, reason: 'takedown')
      rows = Venue.retcon_history.where(record_id: venue.id).to_a
      expect(Venue.exists?(venue.id)).to be(false)
      expect(Venue.retcon_history).to be_purged(venue.id)
      expect(rows.map(&:raw_value)).to all(be_nil)
      expect(rows.select { |r| r.op == 'set' }).to all(be_verified)
      expect(cs.metadata.to_json).not_to include('555-9999')
      expect { Venue.retcon_revive!(venue.id, actor: staff) }.to raise_error(Retcon::Error, /redacted/)
      expect { proposal.apply!(committer: staff) }.to raise_error(Retcon::InvalidState, /redacted/)
    end

    it 'keeps reverts from reviving or restoring fields onto a purged record' do
      edit = Retcon.changeset(actor: doxxxer = doxxer) { venue.update!(name: 'Changed') }
      Retcon::Redaction.record(venue, actor: staff, reason: 'takedown')
      Retcon.revert(edit, actor: staff)
      Retcon.revert_actor(alice, actor: staff)
      expect(Venue.exists?(venue.id)).to be(false)
      expect(doxxxer).to eq(doxxer)
    end

    it 'purges incident edges (live and tombstoned) and shreds keys owned by the record' do
      event = Retcon.as(alice) { Event.create!(name: 'Show') }
      live_edge = Retcon.as(alice) { Link.link!(venue, :hosts, event, role: 'main') }
      dead_edge = Retcon.as(alice) { Link.link!(event, :at, venue, role: 'past') }
      Retcon.as(alice) { Link.unlink!(event, :at, venue) }
      note = Retcon.as(alice) { Note.create!(body: 'sensitive', author: 'sam') }
      note.retcon_purge!(actor: staff, reason: 'erase')
      venue.retcon_purge!(actor: staff, reason: 'erase')
      expect(Retcon::Shred::Key.where(owner_type: 'Note', owner_id: note.id)).to be_empty
      expect(Link.exists?(live_edge.id)).to be(false)
      expect([live_edge.id, dead_edge.id].all? { |id| Link.retcon_history.purged?(id) }).to be(true)
      expect(Retcon.as(alice) { Link.link!(venue, :hosts, event) }.id).not_to eq(live_edge.id)
    end

    it 'stops decrypting cached ciphertext as soon as its owner is purged' do
      note = Retcon.as(alice) { Note.create!(body: 'sensitive', author: 'sam') }
      blob = Note.where(id: note.id).pick(:body)
      Retcon::Shred.cached do
        Retcon::Shred.preload([blob])
        note.retcon_purge!(actor: staff, reason: 'erase')
        expect(Retcon::Shred.decrypt(blob, context: 'notes.body')).to be_nil
      end
    end

    it 'hard-deletes history rows and withdraws empty proposals when history: :delete' do
      proposal = Retcon.propose(actor: doxxer) { |p| p.update(venue, phone: '555-1212') }
      cs = Retcon::Redaction.record(venue, actor: staff, reason: 'sealed', history: :delete)
      expect(Venue.exists?(venue.id)).to be(false)
      expect(Venue.retcon_history.where(record_id: venue.id)).to be_empty
      expect(proposal.reload).to be_withdrawn
      expect(cs.metadata).to eq('reason' => 'sealed', 'table' => 'venues', 'history' => 'delete',
                                'records_deleted' => 1, 'versions_deleted' => 7)
    end

    it 'runs destroy callbacks without writing a plaintext tombstone when destroy: true' do
      event = Retcon.as(alice) { Event.create!(venue:, name: 'Night') }
      Retcon.as(staff) { venue.retcon_purge!(reason: 'cascade', destroy: true) }
      expect(Event.exists?(event.id)).to be(false)
      expect(Venue.retcon_history.where(record_id: venue.id, op: 'tombstone').map(&:value)).to eq([nil])
    end

    it 'purges batches by relation or id list and validates arguments' do
      two = Retcon.as(alice) { Venue.create!(name: 'Cuff', audience: 'hm') }
      expect(Retcon::Redaction.records([], actor: staff, reason: 'none')).to be_nil
      Retcon::Redaction.records(Venue.where(id: [venue.id, two.id]), actor: staff, reason: 'batch')
      expect(Venue.where(id: [venue.id, two.id])).to be_empty
      expect { Retcon::Redaction.records([venue.id], actor: staff, reason: 'x') }.to raise_error(ArgumentError)
      expect { Retcon::Redaction.record(venue, actor: staff, reason: 'x', history: :bogus) }
        .to raise_error(ArgumentError)
    end
  end
end
