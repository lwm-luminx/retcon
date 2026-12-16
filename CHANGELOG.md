# Changelog

## 0.3.1 (unreleased)

- Batch-map previous and current projection watcher keys with `map_keys:`. Use `omit` to exclude sensitive columns from field history and tombstones.

## 0.3.0 (unreleased)

- `Retcon::Progressive` adds per-model `:off`, `:capture` and `:enforce` stages, a schema and progress report,
  and `conflict_observed.retcon` notifications. `retcon_genesis!` accepts `max_batches:` and rechecks rows under lock.

- On-demand projections with transactional invalidation, explicit warming and dependency expansion.

- `Retcon::Edge` supports exact replacement with `set_edges!` and scoped set operations through `edges`, including
  union, intersection, difference, symmetric difference and membership comparisons. `link!` and `unlink!` edit one
  target each. Passing a collection as a single endpoint or overriding an edge identity raises an argument error.

- `Retcon::Shred.shred_owners(relation, scope:, purpose:)` deletes keys for matching records in one SQL statement.
- Record purges now invalidate preloaded keys in the current `Shred.cached` block.

## 0.2.0 (2026-12-11)

- `Retcon::Projection`: declarative persisted projections (`Retcon::Projection::Model` with `watches`, `compute`,
  single or composite keys, synchronous in-transaction updates or `:deferred` cursor `catch_up!` via
  `create_retcon_projections` / `create_retcon_projection`, `pause`, `rebuild!`, `verify`, and `Retcon::Privacy`
  backup exclusion/audit integration) and proactive computed columns on versioned models (`Retcon::Model.computed`,
  `retcon_recompute!`, `retcon_verify_computed`).
- `Retcon::Privacy`: declare personal data in models (`personal_data` with `kind:`, `shred:`, `retain:`, and in-place
  `erase: :nullify | :sentinel | :shred | :none`), non-durable sidecar tables (`create_retcon_sidecar` with optional
  `unlogged: true`, and `sidecar_data` automatically excluded from `pg_dump` backups and version history), Right to be
  Forgotten rules (`data_subject` with `:delete`, `:destroy`, `:purge`, `:nullify`, `:sentinel`, `:scrub`, `:shred`,
  `:keep` or `:custom`, scoped and global `forget!` in foreign-key dependency order, `#privacy_scrub!`, and
  `unaccounted_subject_columns` / `verify_subject_coverage!`), scoped/purpose crypto-wiping (`Privacy.crypto_wipe!`),
  and explicit backup exclusions (`data_policy backup: false | :live_only`, `exclude_from_backup`, `backup_exclusions`,
  `pg_dump_exclusions`, `backup_audit`), plus `catalog`, `sweep!` and `report`.
- `Retcon::Redaction`: `Redaction.nullify`, `Redaction.sentinel` (static or `->(record)` sentinel replacements), and
  full record deletion (`Redaction.record`, `Redaction.records`, `#retcon_purge!`) scrubbing every version and
  tombstone snapshot in place or deleting history rows outright (`history: :delete` / `data_policy purge_history:
  :delete`), cascading through sidecar tables, incident `Retcon::Edge` rows and `Retcon::Shred` keys; `Redaction.erase`
  now accepts `scope:`.
- `Retcon::Shred`: crypto-shredding with one AES-256-GCM key per owner, scope and optional `purpose:`
  (`create_retcon_shred_keys`, `compose_scope`, `shred_blobs`), key wrapping with rotation
  (`previous_key_encryption_keys`, `rewrap!`), `cached`/`preload` for decrypt-and-match, `shred_backfill!` for existing
  rows.
- Types: RBS signatures in `sig/` (validated, and checked at runtime across the whole spec suite) and a Sorbet RBI in
  `rbi/retcon.rbi` generated from them (`bin/generate-rbi`), both shipped in the gem. CI runs `bin/check-types`;
  coverage minimums are now 97% of lines and 75% of branches.

## 0.1.0 (unreleased)

The first working release.

- Field-level history tables (`version_table`), with live tables kept as a projection in the same transaction.
- Changesets with actors (records, named systems, agents acting on behalf of someone) and a global order of application.
- Per-field conflict checks against the loaded or explicit base version: raise, or skip and report.
- Proposals: update, create and destroy recorded against base versions; apply, reject, withdraw, amend. `Retcon.edit`
  with a commit/propose/deny policy. `:set_union` merges for array fields.
- Reverts of changesets or of everything an actor authored, keeping later work and sending same-field overlaps to a
  review proposal. Revive and rebuild single records.
- Drift: a trigger marks rows written outside retcon; catch-up on write, sweeps, full digest sweeps, deletes outside
  retcon, genesis for pre-retcon rows. `Retcon.bypass` and `Retcon::Bulk.upsert`.
- Redaction of field values with salted commitments, editor pseudonyms, and deletion requests (`erase`).
- Versioned edges (`Retcon::Edge`) that revive by triple.
- Schema versions with upcasters (`rename_field`, `upcast`).
- ActiveSupport::Notifications events and the guide at https://lwm-luminx.github.io/retcon/.

## 0.0.1 (2026-11-25)

Reserves the name. No functionality yet; the design is in review.
