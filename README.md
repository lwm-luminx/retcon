# retcon

[![CI](https://github.com/lwm-luminx/retcon/actions/workflows/ci.yml/badge.svg)](https://github.com/lwm-luminx/retcon/actions/workflows/ci.yml)
[![Gem](https://img.shields.io/gem/v/retcon.svg)](https://rubygems.org/gems/retcon)
[![Guide](https://img.shields.io/badge/guide-lwm--luminx.github.io-1d4ed8)](https://lwm-luminx.github.io/retcon/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE.txt)

**Retroactive continuity for Active Record:** change the past without breaking the story.

retcon adds a VCS-style layer to Active Record on PostgreSQL, so many people can edit shared records with full
attribution, and damage (bad deletes, misinformation, bad actors) can be repaired without losing the good work that
came after it.

**Guide:** <https://lwm-luminx.github.io/retcon/>

```ruby
class Venue < ApplicationRecord
  include Retcon::Model
end

Retcon.as(current_user) { venue.update!(name: 'The Eagle') }           # an attributed, applied changeset

proposal = Retcon.propose(actor: member) { |p| p.update(venue, phone: '555-0100') }
proposal.apply!(committer: reviewer)                                     # or reject!, withdraw!, amend!

Retcon.revert_actor(vandal, actor: staff)                                # drops their changes, keeps later work
Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'privacy')  # scrubs a value from history
```

For an existing application, [roll out one model at a time](docs/01-getting-started.md#progressive-adoption).
Start with ordinary writes, capture history while reporting conflicts, then enforce stale-edit checks.

## How it works

- **History is the source of truth.** Each versioned table gets a history table of immutable field-level versions,
  each in a changeset with an actor, a base version and a place in one global order.
- **Live tables stay fast.** They are a projection of history, written in the same transaction, so reads don't
  change and any live row can be rebuilt from history.
- **Declarative persisted projections and computed columns.** Build proactive read-model tables
  (`Retcon::Projection::Model`, synchronous in the same transaction or `:deferred` via `applied_seq` cursors, single or
  composite keys, `rebuild!` and `verify`) and computed columns directly on versioned models (`computed`), kept in sync
  across edits, proposals, reverts, redactions and Right to be Forgotten.
- **Changesets group changes.** A direct edit is an applied changeset; a proposal is an unapplied one, reviewed before
  it applies, like a pull request. A policy you write decides who commits and who proposes.
- **Field-level conflicts.** A stale edit or proposal conflicts only on fields someone else changed since its base.
  Array fields can merge instead.
- **Tombstones, not lost rows.** Deleted rows leave the live table, and come back with their id and history.
- **Repair.** Reverting an actor's changes drops them and keeps later changes; only same-field overlaps go to review.
  Reverts are changesets too, so they can be undone.
- **Drift is caught.** Writes made outside retcon (`update_all`, SQL, the console) are found by a trigger and recorded
  before anything builds on them.
- **Redaction and full record deletion.** Scrub a value, `NULL` a column (`Redaction.nullify`), replace a `NOT NULL` or
  `UNIQUE` column with a static or dynamic sentinel (`Redaction.sentinel`), purge a record and its entire history,
  tombstones, sidecars, edges and shred keys (`Redaction.record` / `#retcon_purge!`), pseudonymize an editor, or erase
  authored edits. Salted commitments keep history verifiable after values are gone.
- **Privacy metadata, sidecars, Right to be Forgotten and crypto-shredding.** Declare each field's kind, retention and
  in-place wipe rule (`:nullify`, `:sentinel`, `:shred`), isolate non-durable columns in backup-excluded sidecar tables
  (`create_retcon_sidecar`, `sidecar_data`), declare `data_subject` rules for scoped and global `Privacy.forget!`
  (verified against database foreign keys), audit backup exclusions (`data_policy backup: false | :live_only`,
  `Privacy.exclude_from_backup`, `Privacy.backup_audit`), and crypto-wipe scoped or purpose-prefixed keys
  (`Privacy.crypto_wipe!`).
- **Edges.** Graph edges (subject, predicate, object) are versioned rows that revive by triple, and removed edges
  leave the live table, so [graph_query](https://github.com/lwm-luminx/graph_query) walks only live ones.
  [Edit outgoing sets](docs/09-edges.md) with `set_edges!`, union, intersection or difference and compare membership.

## Install

```ruby
gem 'retcon'
```

```ruby
class InstallRetcon < ActiveRecord::Migration[8.0]
  include Retcon::Schema

  def change
    create_retcon_tables
    version_table :venues
  end
end
```

Requires Ruby 3.3+, Active Record 7.1+ and PostgreSQL 15+. See
[Getting started](https://lwm-luminx.github.io/retcon/#getting-started).

## Development

The specs need a PostgreSQL database:

```sh
createdb retcon_test
RETCON_DATABASE_URL=postgres:///retcon_test bundle exec rspec
bundle exec rubocop
bin/check-types      # RBS (sig/) validated and checked at runtime in every spec; RBI (rbi/) generated from it, Sorbet
bin/build-docs site   # the guide, from docs/*.md (needs pandoc)
```

## More open source from Love Wins Media

- **[velvet-align](https://github.com/lwm-luminx/velvet-align)** ([docs](https://lwm-luminx.github.io/velvet-align/)): syllable-level lyric forced alignment in Rust, on your own machine (Demucs vocal stem + wav2vec2 CTC).
- **[diverse_shuffle](https://github.com/lwm-luminx/diverse_shuffle)** ([docs](https://lwm-luminx.github.io/diverse_shuffle/)): a seeded, rule-based diverse shuffle for playlists and lists, in Rust with a pure-Ruby twin.
- **[graph_query](https://github.com/lwm-luminx/graph_query)** ([docs](https://lwm-luminx.github.io/graph_query/)): graph traversals and Cypher queries for Active Record on PostgreSQL, on recursive CTEs.
- **[Garage RAG](https://github.com/lwm-luminx/garage-rag)** ([garagerag.app](https://garagerag.app/)): local-first personal RAG with an MCP server.

Every project and its docs: <https://lwm-luminx.github.io/>. Built alongside [AudienceKit](https://audiencekit.com/open-source/).

## License

MIT. See [LICENSE.txt](LICENSE.txt).

Projection watchers can translate foreign keys into another table's projection keys in batches.
For example, `watches Host, key: :series_id, map_keys: ->(ids) { Event.where(series_id: ids).pluck(:id) }`
maps both sides of a move. Return the complete collection of affected keys.
Use `omit :secret` in a versioned block to exclude a column from both field versions and deletion snapshots.
Revival requires a default or a nullable column for omitted values. Existing history needs separate redaction.
