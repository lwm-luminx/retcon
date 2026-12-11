# Changelog

## 0.2.0 (unreleased)

- `Retcon::Privacy`: declare personal data in models (`personal_data` with a kind, shred, retention and note;
  `data_policy backup: false`), and read it back: `catalog`, `pg_dump_exclusions`, `sweep!` for Duration retentions,
  `report` as Markdown.
- `Retcon::Shred`: crypto-shredding with one AES-256-GCM key per owner and scope (`create_retcon_shred_keys`),
  key wrapping with rotation (`previous_key_encryption_keys`, `rewrap!`), `cached`/`preload` for decrypt-and-match, `shred_backfill!` for existing rows.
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
