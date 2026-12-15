# Declarative projections and computed columns

Every versioned live table in retcon is already a projection of history, written in the same transaction and
rebuildable from it. You can declare your own persisted projections the same way — either as standalone read-model
tables (`Retcon::Projection::Model`) or as computed columns directly on a versioned model (`Retcon::Model.computed`).

## Standalone projection tables

A projection model watches one or more versioned models (and edges) and persists derived rows keyed by a primary key or
a composite key:

```ruby
class CreateVenueCards < ActiveRecord::Migration[8.0]
  include Retcon::Schema

  def change
    create_retcon_projections                         # applied_seq watermarks (retcon_projections)
    create_retcon_projection :venue_cards, id: :uuid do |t|
      t.string :name, null: false
      t.string :audience
      t.integer :upcoming_count, null: false, default: 0
      t.string :event_names, array: true, default: []
      t.string :roles, array: true, default: []
    end
  end
end
```

```ruby
class VenueCard < ApplicationRecord
  include Retcon::Projection::Model

  projection mode: :sync, backup: false, note: 'Rebuildable directory cache' do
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
      next nil unless venue                           # nil deletes the projected row when tombstoned or purged

      names = Event.where(venue_id: venue.id).order(:name).pluck(:name)
      roles = Link.where(subject_type: 'Venue', subject_id: venue.id.to_s).filter_map(&:role)
      { name: venue.name, audience: venue.audience, upcoming_count: names.size, event_names: names, roles: }
    end
  end
end
```

With `mode: :sync` (the default), `VenueCard` updates in the **same transaction** as every applied change: direct saves
and destroys, `proposal.apply!`, `Retcon.revert`, `Retcon::Redaction` (including `history: :delete` purges),
`Retcon::Privacy.forget!`, `Retcon::Edge.link!`/`unlink!`, `Retcon::Bulk.upsert`, `Retcon::Drift` sweeps, and
`Model.retcon_rebuild!`. Because `retcon` inspects field history and pre-purge snapshots, moving an `Event` from venue
A to venue B refreshes **both** venue A and venue B.

### Composite keys and deferred catch-up

Heavy rollups can run asynchronously with `mode: :deferred` and composite keys (`id: false`, optional `unlogged: true`):

```ruby
class AudiencePostStat < ApplicationRecord
  include Retcon::Projection::Model

  projection mode: :deferred, key: %i[audience_id member_id], backup: false do
    watches Post, key: %i[audience_id member_id]
    scopes { Post.unscoped.where.not(member_id: nil).distinct.pluck(:audience_id, :member_id) }

    compute do |(audience_id, member_id)|
      count = Post.where(audience_id:, member_id:).count
      count.positive? ? { posts_count: count } : nil
    end
  end
end

AudiencePostStat.lag                        # applied changesets past its retcon_projections watermark
AudiencePostStat.catch_up!(limit: 500)      # => { changesets: 42, refreshed: 9, last_seq: 1084 }
Retcon::Projection.catch_up_all!            # advances every :deferred projection
```

Multiple edits to the same key across a batch of changesets are coalesced so `compute` runs once per affected key.
Catching up across a `redaction` changeset also re-evaluates existing projected keys so purged or forgotten data is
always evicted even when history rows were scrubbed or deleted.

### On-demand caching

Use `projection mode: :on_demand, backup: false` with the same `watches` and `compute` declarations.
A watched write evicts affected rows in its transaction. `VenueCard.fetch_projection!(venue.id)` reads the
cached row, or computes and stores it on a miss. A nil result leaves no cached row. Concurrent misses and
evictions share a PostgreSQL transaction advisory lock per key. Use `VenueCard.invalidate!([id])` to explicitly
evict a key and `VenueCard.refresh!([id])` to warm it. A rebuild explicitly warms all candidates.

For transitive dependencies, add `expand_keys { |ids| additional_ids_for(ids) }` in the projection block.
Retcon passes the distinct watched keys, including former and current owners, and combines the returned keys
with them before synchronous refresh, on-demand eviction or deferred catch-up.

### Pausing, rebuilding and verifying

```ruby
Retcon::Projection.pause do
  # Synchronous projections coalesce inside the block and flush once at the end.
end

VenueCard.verify(sample: 100)               # [[key, column, persisted, expected], ...]; [] when clean
VenueCard.rebuild!                          # recomputes every key, deletes stale rows, updates rebuilt_at
Retcon::Projection.rebuild_all!             # rebuilds every computed column and standalone projection
```

### Backups and privacy

Pass `backup: false` on `projection` to add the table to `Retcon::Privacy.backup_exclusions` / `pg_dump_exclusions`
(projections are derived state and rebuild cleanly after a disaster restore). If a projection stays in backups while
watching models with `personal_data` or erasing `data_subject` rules, `Retcon::Privacy.backup_audit` flags it as
`:derived_personal_data` unless `backup: false` or `allow_unshredded_backup: true` is set.

## Computed columns on versioned models

When derived values belong directly on an existing live table rather than in a separate table, declare them with
`computed` on any `Retcon::Model`:

```ruby
class Venue < ApplicationRecord
  include Retcon::Model

  computed(:search_text) { |v| [v.name, v.phone, *v.tags].compact.join(' ').downcase }

  computed(:event_names, watches: { Event => :venue_id }) do |v|
    Event.where(venue_id: v.id).order(:name).pluck(:name)
  end
end
```

- **No circular history or false drift:** `computed` automatically ignores the column in `tracked_fields` (so it never
  writes version rows or causes conflicts) and persists updates inside `Context.writing` (so the PostgreSQL dirty
  trigger leaves `retcon_dirty` false).
- **Always in sync:** updated on the in-memory record and in PostgreSQL in the same transaction whenever the record or
  any watched model changes, reverts, or is redacted.
- **Verify and recompute:** `Venue.retcon_verify_computed` checks persisted values against fresh computation, and
  `Venue.retcon_recompute!` (or `Retcon::Projection.rebuild_all!`) recomputes them in batches.
