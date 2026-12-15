# Privacy, sidecars, backups and right to be forgotten

Declare what personal data a model holds, how each column is wiped (`NULL`, a sentinel, scoped crypto-wiping, or a
non-durable sidecar table), how rows tie to a person, and whether tables belong in backups next to the model. Backups,
retention sweeps, crypto-shredding, Right to be Forgotten and privacy notices then all read the same declarations.

```ruby
class Member < ApplicationRecord
  include Retcon::Privacy::Model
  include Retcon::Model

  # Columns on the durable table, wiped in place when the row must stay for foreign keys:
  personal_data :handle, kind: :personal, erase: :sentinel, sentinel: '[deleted]'
  personal_data :email, kind: :contact, sentinel: ->(m) { "deleted-#{m.id}@deleted.invalid" }
  personal_data :phone, kind: :contact, erase: :nullify
  personal_data :health_note, kind: :health, shred: { owner: :itself, scope: :region, purpose: :health }

  # Non-durable fields kept in retcon_sidecar_members (never in backups or retcon_members history):
  sidecar_data :ip_address, :device_token, kind: :network, retain: 30.days

  data_subject :id, subject: 'Member', action: :scrub
end

class TribeMembership < ApplicationRecord
  include Retcon::Privacy::Model

  data_policy backup: false, note: 'Lost in a disaster restore, by design'
  personal_data :tag_ref, kind: :health, shred: { owner: -> { ['Member', member_id] }, scope: :audience_id,
                                                  purpose: :tribes }
  data_subject :member_id, subject: 'Member', action: :delete, scope: :audience_id
end
```

`personal_data` takes:

- `kind:` one of `Retcon::Privacy.kinds` (`personal contact location network health sexual_life biometric financial
  government_id children content`). Add your own with `Retcon::Privacy.kinds << :kind`.
- `erase:` how in-place scrubbing (`record.privacy_scrub!`, `Retcon::Privacy.scrub_record!`, or `data_subject`
  `action: :scrub`) wipes the column:
  - `:nullify` (default for unshredded columns): sets the column to `NULL` and scrubs its history and tombstones.
  - `:sentinel` (default when `sentinel:` is given): replaces the column with `sentinel:` — a static value
    (`'[deleted]'`) or a proc (`->(record) { ... }` for `UNIQUE` / `NOT NULL` columns) — and scrubs prior history.
  - `:shred` (default when `shred:` is set): crypto-wipes the column by deleting its scoped keys.
  - `:none`: leaves the column as it is during an in-place scrub.
- `shred:` `{ owner:, scope:, purpose: }` to encrypt the field under its owner's scoped key (below).
- `retain:` a Duration, which `Retcon::Privacy.sweep!` enforces, or a String saying how the app removes the data.
  `from:` the timestamp it counts from (`created_at`). `expire: :row` deletes the row instead of emptying the field
  (declare it on the pseudo-field `:row`).
- `note:` shown in the catalog.

## Non-durable sidecar tables

`pg_dump` excludes data at the table level, not the column level: putting a plaintext, searchable or ephemeral column
on a durable table like `members` or `venues` forces it into backups where redaction cannot reach old dumps.
`sidecar_data` stores those columns in a 1-to-1 companion table (`retcon_sidecar_<table>` by default, or `table:`):

```ruby
class CreateMemberSidecar < ActiveRecord::Migration[8.0]
  include Retcon::Schema

  def change
    create_retcon_sidecar :members do |t|
      t.string :ip_address
      t.string :device_token
    end

    # With unlogged: true, PostgreSQL marks the table UNLOGGED so writes skip WAL and physical replicas too:
    create_retcon_sidecar :venues, table_name: :venue_ephemera, unlogged: true do |t|
      t.string :door_notes
    end
  end
end
```

- **Transparent access:** `member.ip_address` and `member.update!(ip_address: '10.0.0.1')` read and write the sidecar;
  setting all sidecar fields on a record to `nil` deletes its sidecar row. Preload with `Member.sidecar_preload(rows)`
  or `Member.includes(:retcon_sidecar)`, or wipe with `member.wipe_sidecar!`.
- **Never in backups or history:** `Retcon::Privacy.pg_dump_exclusions` excludes every sidecar table automatically
  (after a disaster restore from `pg_dump`, sidecar getters simply return `nil`), `Retcon::Model` never writes sidecar
  fields to `retcon_<table>` versions or tombstone snapshots, `Retcon::Privacy.backup_audit` treats them as clean, and
  `Retcon::Privacy.sweep!`, `retcon_purge!` and `forget!` sweep and delete them.

## Right to be forgotten

`data_subject` declares how rows reference a person (or other subject) and what `Retcon::Privacy.forget!` does when
they delete their account, in one tenant (`scope:`) or everywhere:

- **Targets:** column names (`:user_id`, `:owner_id`, `:id`) or `belongs_to` association names (`:user`, `:reporter`,
  polymorphic `:subject`). `subject:` defaults to `'User'` (or the association's class); pass `polymorphic: :type_col`
  when naming a polymorphic id column directly.
- **`action:`**
  - `:delete` (or `:purge`): bulk-deletes matching live rows (and their sidecar rows), shreds keys owned by those rows,
    and redacts (or with `history: :delete`, hard-deletes) their `retcon_<table>` history and tombstones.
  - `:destroy`: runs Active Record `destroy!` callbacks before redacting history and shredding keys.
  - `:nullify`: keeps the row, sets the column to `NULL` (or `remedy:`), and scrubs the subject's value from history.
  - `:sentinel`: keeps the row, replaces the column with `sentinel:` (value or `->(record)`), and scrubs history.
  - `:scrub`: keeps the row (so foreign keys to it stay valid) and wipes every `personal_data` and `sidecar_data` field
    on it according to each field's `erase:` rule (`:nullify`, `:sentinel`, `:shred`, `:sidecar`).
  - `:shred`: keeps the structural row, deletes any sidecar rows, and crypto-wipes the keys embedded in or owned by the
    matched live and historical rows.
  - `:keep`: leaves rows alone (billing, legal holds, bans), documented via `note:` for foreign-key coverage audits.
  - `:custom`: calls `handler: ->(relation, subject:, scope:) { ... }`.
- **`scope:` and `scoped:`** how rows belong to a tenant — a column (`:audience_id`) or a proc evaluated on
  `model.unscoped` (`->(s) { joins(:venue).where(venues: { audience_id: s }) }`). Rules without `scope:` represent
  global records and default to `scoped: :keep` during a scoped forget.
- **`shred_scope:`** extra `Retcon::Shred` key scope(s) to shred on a scoped forget (`->(s) { "custom:#{s}" }`);
  `purpose:` prefixes declared in `personal_data ..., shred: { ..., purpose: :tribes }` are wiped automatically.
- **`before:`** optional `->(relation, subject:, scope:) { ... }` hook run before rows are erased.

```ruby
result = Retcon::Privacy.forget!(user, actor: staff, scope: audience.id)
result = Retcon::Privacy.forget!(user, actor: deletion_job, authored: :pseudonymize, delete_subject: true)

# Assert in specs that every foreign key to users has a data_subject declaration:
expect(Retcon::Privacy.unaccounted_subject_columns('users')).to be_empty
Retcon::Privacy.verify_subject_coverage!(User)
```

## Backup exclusions and audits

- `data_policy backup: false` excludes the live table **and**, when versioned, its `retcon_<table>` history table.
- `data_policy backup: :live_only` keeps live rows in backups while excluding `retcon_<table>` history and tombstones.
- `sidecar_data` tables and `retcon_shred_keys` are always excluded automatically.
- `Retcon::Privacy.exclude_from_backup(:retcon_actors, 'outbox_events', note: 'Redacted in place')` excludes standalone
  tables without a `Privacy::Model`.

```ruby
Retcon::Privacy.backup_exclusions         # [BackupExclusion(table, source, note), ...]
Retcon::Privacy.pg_dump_exclusions        # ["--exclude-table-data=public.retcon_shred_keys", ...]
Retcon::Privacy.backup_audit              # [BackupExposure(table, kind, fields, reason), ...]
```

`Retcon::Privacy.backup_audit` flags backed-up tables that still hold unshredded `personal_data`, plaintext-erasing
`data_subject` rules, redactable `retcon_<table>` history, or `retcon_actors` (unless opted in with
`data_policy allow_unshredded_backup: true`).

## Crypto-shredding and scoped crypto-wiping

A shredded field is AES-256-GCM under a key in `retcon_shred_keys`: one key per owner, scope and optional `purpose:`
(`"tribes:aud_1"`). Deleting the key makes every copy unreadable at once — live rows, `retcon_<table>` history and old
backups alike — as long as `retcon_shred_keys` stays out of backups.

```ruby
# Wipe one purpose in one scope (withdrawing consent for tribes in one audience, leaving chat alone):
Retcon::Privacy.crypto_wipe!(user, scope: audience.id, purpose: :tribes)

# Wipe one purpose across every scope, every purpose in one scope, or every key the owner has:
Retcon::Privacy.crypto_wipe!(user, purpose: :tribes)
Retcon::Privacy.crypto_wipe!(user, scope: audience.id)
Retcon::Privacy.crypto_wipe!(user)

note.shred!                               # deletes a record's own keys (owner: :itself)
```

### Shredding keys for related records

When an alert and its replies share the alert's key, select the alerts while their rows still exist.
Run this in the same transaction as account deletion, before removing the alerts or clearing the reporter ID.

```ruby
alerts = SafetyAlert.where(reporter_id: user.id, audience_id: audience.id)
deleted_keys = Retcon::Shred.shred_owners(alerts)
```

This deletes only keys, leaving the alerts and replies in place. It uses the relation's primary keys in a
subquery on the same database. The model must have a single primary key. By default all keys for matching owners
are deleted. Use `scope:` and `purpose:` as with `Shred.shred` to narrow the key selection. A positive count clears
the current `Shred.cached` key cache and emits one `shredded.retcon` event with the owner type, scope, purpose and
key count. Separate requests retain their own caches until their blocks end.

### Key rotation

Set `Retcon::Shred.key_encryption_key` (32 bytes; in Rails,
`Rails.application.key_generator.generate_key('retcon shred', 32)`) to wrap stored keys. Rotate the secret it comes
from without losing data through `Retcon::Shred.previous_key_encryption_keys` and `Retcon::Shred.rewrap!`.

### Matching shredded values and backfilling

```ruby
Retcon::Shred.cached do
  picks = TribeMembership.shred_preload(TribeMembership.where(audience_id:).to_a)
  picks.group_by(&:tag_ref)
end

TribeMembership.shred_backfill!           # encrypts pre-existing plaintext rows in batches
```

Include `Retcon::Privacy::Model` before `Retcon::Model` so encryption runs before versioning and history stores only
ciphertext. Shredded fields need a `text` column, and `create_retcon_shred_keys` creates `retcon_shred_keys`.
