# Privacy, backups and right to be forgotten

Declare what personal data a model holds, how its rows tie to a person, and whether its tables belong in backups next
to the model. Backups, retention sweeps, crypto-shredding, Right to be Forgotten and privacy notices then all read the
same declarations, instead of hand-kept lists that drift from the schema.

```ruby
class SafetyAlert < ApplicationRecord
  include Retcon::Privacy::Model

  personal_data :description, :staff_note, kind: :health, shred: { owner: :itself },
                                           retain: 'Emptied a minute after the alert closes'
  data_subject :reporter_id, action: :delete, scope: :audience_id
end

class TribeMembership < ApplicationRecord
  include Retcon::Privacy::Model

  data_policy backup: false, note: 'Lost in a disaster restore, by design'
  personal_data :tag_ref, kind: :health, shred: { owner: -> { ['User', user_id] }, scope: :audience_id }
  data_subject :user_id, action: :delete, scope: :audience_id, shred_scope: ->(s) { "tribes:#{s}" }
end

class Venue < ApplicationRecord
  include Retcon::Privacy::Model
  include Retcon::Model

  data_policy backup: :live_only, allow_unshredded_backup: true
  data_subject :owner_id, :announcer_id, action: :nullify, scope: :audience_id
end

class LoginEvent < ApplicationRecord
  include Retcon::Privacy::Model

  personal_data :ip_address, kind: :network, retain: 90.days               # sweep! empties it after 90 days
  personal_data :row, kind: :network, retain: 1.year, expire: :row          # and deletes the row after a year
end
```

`personal_data` takes:

- `kind:` one of `Retcon::Privacy.kinds` (`personal contact location network health sexual_life biometric financial
  government_id children content`). Add your own with `Retcon::Privacy.kinds << :kind`.
- `shred:` `{ owner:, scope: }` to encrypt the field under its owner's key (below). `owner` is `:itself`, a method
  name, or a proc returning a record or `[type, id]`; `scope` is a method name or proc, and is optional.
- `retain:` a Duration, which `Retcon::Privacy.sweep!` enforces, or a String saying how the app removes the data.
  `from:` the timestamp it counts from (`created_at`). `expire: :row` deletes the row instead of emptying the field
  (declare it on the pseudo-field `:row`).
- `note:` shown in the catalog.

## Right to be forgotten

`data_subject` declares how rows reference a person (or other subject) and what `Retcon::Privacy.forget!` does when
they delete their account, in one tenant (`scope:`) or everywhere:

- **Targets:** column names (`:user_id`, `:owner_id`) or `belongs_to` association names (`:user`, `:reporter`,
  polymorphic `:subject`). `subject:` defaults to `'User'` (or the association's class); pass `polymorphic: :type_col`
  when naming a polymorphic id column directly.
- **`action:`**
  - `:delete` (or `:purge`): bulk-deletes matching live rows, shreds keys owned by those rows, and redacts (or with
    `history: :delete`, hard-deletes) their `retcon_<table>` version history and already-deleted tombstones.
  - `:destroy`: runs Active Record `destroy!` callbacks (file cleanup, `dependent: :destroy`) before redacting history
    and shredding keys.
  - `:nullify`: keeps the row (which belongs to someone else), sets the column to `remedy:` (`nil` by default), and
    scrubs the subject's value from `retcon_<table>` versions and tombstones.
  - `:keep`: leaves rows alone (billing, legal holds, bans), documenting why via `note:` so foreign-key coverage audits
    know it was deliberate.
  - `:custom`: calls `handler: ->(relation, subject:, scope:) { ... }`.
- **`scope:` and `scoped:`** how rows belong to a tenant — a column (`:audience_id`) or a proc evaluated on
  `model.unscoped` (`->(s) { joins(:venue).where(venues: { audience_id: s }) }`). Rules without `scope:` represent
  global records and default to `scoped: :keep` during a scoped forget; rules with `scope:` can also set
  `scoped: :keep` (for example, keeping a venue ban when someone leaves one audience while deleting it when the whole
  account goes).
- **`shred_scope:`** extra `Retcon::Shred` key scope(s) to shred on a scoped forget (`->(s) { "tribes:#{s}" }`).
- **`before:`** optional `->(relation, subject:, scope:) { ... }` hook run inside the transaction before rows are erased
  (for example, preserving moderation evidence).

```ruby
# Scoped to one tenant (authored edits left alone unless authored: :erase is passed):
result = Retcon::Privacy.forget!(user, actor: staff, scope: audience.id)

# Global (everywhere), pseudonymizing their Retcon::Actor (and agent actors) and purging the User row itself:
result = Retcon::Privacy.forget!(user, actor: deletion_job, authored: :pseudonymize, delete_subject: true)
```

`forget!` sorts models by foreign-key dependencies (children before parents) inside one transaction, fires the
`forgotten` event, and returns a `ForgetResult` (`deleted`, `nullified`, `custom`, `shredded_keys`, `changeset`,
`authored`, `subject_deleted`).

To make sure no new foreign key to `users` lands without a declaration, assert coverage in your specs:

```ruby
expect(Retcon::Privacy.unaccounted_subject_columns('users')).to be_empty
# or raise Retcon::Error listing missing table.column pairs:
Retcon::Privacy.verify_subject_coverage!(User)
```

## Backup exclusions and audits

Data removed by redaction or row deletion can still sit in old database dumps unless it was crypto-shredded or its
table's data was kept out of dumps. `data_policy` controls backup exclusions explicitly:

- `data_policy backup: false` excludes the live table **and**, when the model includes `Retcon::Model`, its
  `retcon_<table>` history table.
- `data_policy backup: :live_only` keeps live rows in backups (so a disaster restore recovers current records) while
  excluding `retcon_<table>` so past redacted versions and tombstones never enter dumps.
- `data_policy purge_history: :delete` sets the model's default history mode when purging records (`:redact` by
  default).
- `Retcon::Privacy.exclude_from_backup(:retcon_actors, 'xmpp_outbox_fallbacks', note: 'Redacted in place')` excludes
  standalone or internal tables without a `Privacy::Model`.

```ruby
Retcon::Privacy.backup_exclusions         # [BackupExclusion(table, source, note), ...]
Retcon::Privacy.backup_excluded_tables    # ["retcon_shred_keys", "tribe_memberships", "retcon_venues", ...]
Retcon::Privacy.pg_dump_exclusions        # ["--exclude-table-data=public.retcon_shred_keys", ...]
Retcon::Privacy.backup_audit              # [BackupExposure(table, kind, fields, reason), ...]
```

In Rails, eager load (`Rails.application.eager_load!`) before reading declarations, so every model has registered. Pass
`pg_dump_exclusions` to your backup job's `pg_dump`; `retcon_shred_keys` is always in it.

`Retcon::Privacy.backup_audit` flags backed-up tables that still hold unshredded `personal_data`, active
`data_subject` erasure rules, redactable `retcon_<table>` history, or `retcon_actors` (whose editor identities are
pseudonymized in place; pass `include_actors: false` or `exclude_from_backup :retcon_actors`). Models whose short
provider backup window is accepted for plaintext live data can silence their findings with
`data_policy allow_unshredded_backup: true`.

## Reading the catalog and sweeping retention

```ruby
Retcon::Privacy.catalog(kind: :health)    # [Entry(model, field, kind, shred, retain, from, expire, note), ...]
Retcon::Privacy.subject_rules(subject: 'User')
Retcon::Privacy.sweep!                    # {"login_events.ip_address" => 12, "login_events.row" => 3}
Retcon::Privacy.report(kind: :health)     # a Markdown table for a privacy notice or a review
```

## Crypto-shredding

A shredded field is encrypted under a key that belongs to its owner: one key per owner and scope, in
`retcon_shred_keys`. Deleting the key makes every copy of the values unreadable at once, including copies in backups
and in retcon history, as long as the keys table itself stays out of backups.

```ruby
note.body                                 # decrypts; nil once the key is gone
Retcon::Shred.shred(user, scope: audience.id)   # deletes one key; scope: :all (default) deletes all of the owner's
note.shred!                               # deletes a record's own key (owner: :itself)
note.destroy!                             # does too
```

Values are AES-256-GCM with a random IV, so the same value never encrypts to the same ciphertext twice, for two
people or for one. The key id and `table.field` are bound in as associated data, so a ciphertext can't be moved to
another field. Values are JSON inside: strings, numbers and ids round-trip.

Set `Retcon::Shred.key_encryption_key` (32 bytes; in Rails,
`Rails.application.key_generator.generate_key('retcon shred', 32)`) to wrap the stored keys, so the keys table alone
can't decrypt anything.

The key encryption key only wraps the stored keys; it never encrypts data. Rotating the secret it comes from loses
nothing as long as the old one is still given for a while:

```ruby
Retcon::Shred.key_encryption_key = new_kek
Retcon::Shred.previous_key_encryption_keys = [old_kek]   # still unwraps keys wrapped under it
Retcon::Shred.rewrap!                                     # => { rewrapped: 1234, unreadable: 0 }
```

`rewrap!` rewrites every key under the current key encryption key (and wraps keys stored before one was set). Once it
reports nothing left, drop the old one.

### Matching shredded values

Shredded values can't be compared in SQL. Load the rows, preload their keys, and compare in memory:

```ruby
Retcon::Shred.cached do
  picks = TribeMembership.shred_preload(TribeMembership.where(audience_id:).to_a)
  picks.group_by(&:tag_ref)
end
```

`shred_preload` reads every key the rows need in one query, kept for the `cached` block. Outside a block each
decrypt reads its key, so a shred is seen at once.

### Moving an existing field

Rows written before a field was shredded read as plaintext until rewritten. `Model.shred_backfill!` encrypts them in
batches, without callbacks. Writes that skip Active Record (`update_all`, `insert_all`, SQL) aren't encrypted;
encrypt those values yourself with `Retcon::Shred.encrypt(value, Retcon::Shred.key_for(owner, scope:), context:)`.

### With versioning

Include `Retcon::Privacy::Model` before `Retcon::Model`: encryption runs first, so history keeps only ciphertext, and
shredding the key shreds history too.

### Schema

```ruby
class AddShredKeys < ActiveRecord::Migration[8.0]
  include Retcon::Schema

  def change = create_retcon_shred_keys
end
```

Shredded fields need a `text` column.
