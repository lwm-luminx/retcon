# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Progressive adoption' do
  let(:model) do
    klass = Class.new(ActiveRecord::Base) do
      self.table_name = 'venues'
      include Retcon::Progressive
    end
    stub_const('RolloutVenue', klass)
  end

  after { Retcon.models.delete('RolloutVenue') }

  it 'can deploy before the history migration without adding callbacks or requiring an actor' do
    model.table_name = 'login_events'
    model.progressive_retcon
    expect(model.retcon_status[:missing]).to include('retcon_login_events', 'login_events.retcon_seq')
    expect(model.retcon_enabled?).to be(false)
    expect(Retcon.models).not_to have_key('RolloutVenue')
    expect(model).not_to respond_to(:retcon_history)
    expect { model.create!(ip_address: '192.0.2.1') }.not_to change(Retcon::Changeset, :count)
  end

  it 'keeps legacy writes ordinary even when the migration has already run' do
    model.progressive_retcon(stage: 'off') { only :name }
    expect { model.create!(name: 'Legacy') }.not_to change(Retcon::Changeset, :count)
    expect(model.retcon_status).to eq(stage: :off, missing: [], pending: 1, dirty: 0)
  end

  it 'reports conflicts without exposing field values or rejecting a legacy edit' do
    model.progressive_retcon(stage: 'capture') { only :name }
    first = model.create!(name: 'First', phone: 'private')
    stale = model.find(first.id)
    first.update!(name: 'Second')
    events = []
    listener = ->(*, payload) { events << payload }
    ActiveSupport::Notifications.subscribed(listener, 'conflict_observed.retcon') { stale.update!(name: 'Third') }
    expect(events).to eq([{ model: 'RolloutVenue', record_id: first.id, fields: ['name'] }])
    expect(stale.retcon_conflicts.map(&:field)).to eq(['name'])
    expect(stale.retcon_heads.keys).to eq(['name'])
    expect(first.reload.name).to eq('Third')
    expect(Retcon.verify(model)).to be_empty
  end

  it 'still honors explicit version preconditions during capture' do
    model.progressive_retcon(stage: :capture)
    first = model.create!(name: 'One')
    base = first.retcon_seq
    first.update!(name: 'Two')
    first.retcon_base = base
    expect { first.update!(name: 'Three') }.to raise_error(Retcon::Conflict)
  end

  it 'enforces conflicts once enabled and preserves explicit skip handling' do
    model.progressive_retcon(stage: :enforce)
    first = model.create!(name: 'One')
    stale = model.find(first.id)
    first.update!(name: 'Two')
    expect { stale.update!(name: 'Three') }.to raise_error(Retcon::Conflict)
    stale.retcon_on_conflict = :skip
    stale.update!(name: 'Four', phone: 'new')
    expect(first.reload.attributes.values_at('name', 'phone')).to eq(%w[Two new])
  end

  it 'resumes a bounded backfill and catches a legacy edit before the next batch' do
    model.progressive_retcon(stage: :capture)
    model.insert_all!(Array.new(5) { |i| { name: "Old #{i}" } })
    expect(model.retcon_genesis!(batch_size: 2, max_batches: 1)).to eq(2)
    expect(model.retcon_status).to include(pending: 3, dirty: 0)
    model.where(retcon_seq: nil).first.update!(name: 'Edited')
    expect(model.retcon_genesis!(batch_size: 1, max_batches: 2)).to eq(2)
    expect(model.retcon_genesis!).to eq(0)
    expect(model.retcon_history.where(op: 'create').count).to eq(5)
    expect(model.retcon_status).to include(pending: 0, dirty: 0)
    expect(Retcon.verify(model)).to be_empty
  end

  it 'catches up newly tracked fields before an ordinary edit can hide the change' do
    model.progressive_retcon(stage: :capture) { only :name }
    row = model.create!(name: 'Old', phone: '123')
    model.versioned { only :name, :phone }
    row.update!(name: 'New')
    expect(row.retcon_heads['phone'].value).to eq('123')
    expect(Retcon.verify(model)).to be_empty
    model.where(id: row.id).update_all(phone: '456')
    expect(model.retcon_status).to include(pending: 0, dirty: 1)
  end

  it 'enables the versioned edge API independently on a join model' do
    model.table_name = 'links'
    model.progressive_retcon(stage: :capture, edge: { subject: %i[subject_type subject_id], predicate: :predicate,
                                                      object: %i[object_type object_id] })
    source = Venue.create!(name: 'Here')
    target = Venue.create!(name: 'There')
    model.link!(source, :near, target)
    expect(model.edges(source, :near).include?(target)).to be(true)
  end

  it 'fails on a misspelled stage, a live stage change or an invalid batch limit' do
    expect { model.progressive_retcon(stage: :typo) }.to raise_error(ArgumentError)
    model.progressive_retcon(stage: :capture)
    expect { model.progressive_retcon(stage: :off) }.to raise_error(ArgumentError)
    expect { model.retcon_genesis!(max_batches: 0) }.to raise_error(ArgumentError)
  end
end
