# Privacy and crypto-shredding

Declare what personal data a model holds next to the model. Backups, retention sweeps, shredding and privacy notices
then all read the same declarations, instead of lists kept by hand that drift from the code.

```ruby
class SafetyAlert < ApplicationRecord
  include Retcon::Privacy::Model

  personal_data :description, :staff_note, kind: :health, shred: { owner: :itself },
                                           retain: 'Emptied a minute after the alert closes'
end

class TribeMembership < ApplicationRecord
  include Retcon::Privacy::Model

  data_policy backup: false, note: 'Lost in a disaster restore, by design'
  personal_data :tag_ref, kind: :health, shred: { owner: -> { ['User', user_id] }, scope: :audience_id }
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

`data_policy backup: false` keeps the table's rows out of backups.

## Reading the declarations

```ruby
Retcon::Privacy.catalog(kind: :health)    # [Entry(model, field, kind, shred, retain, from, expire, note), ...]
Retcon::Privacy.pg_dump_exclusions        # ["--exclude-table-data=public.retcon_shred_keys", "...tribe_memberships"]
Retcon::Privacy.sweep!                    # {"login_events.ip_address" => 12, "login_events.row" => 3}
Retcon::Privacy.report(kind: :health)     # a Markdown table for a privacy notice or a review
```

In Rails, eager load (`Rails.application.eager_load!`) before reading them, so every model has registered. Pass
`pg_dump_exclusions` to your backup job's `pg_dump`; the shred keys table is always in it.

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
