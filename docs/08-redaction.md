# Redaction

Some things history must not keep: a phone number posted by mistake, a privacy or right-to-be-forgotten request, a
takedown. Redaction is the one place retcon changes history rows, and it changes them only to delete data.

## Commitments

Every version row holds its value, a random salt, and a **commitment**: SHA-256 over the salt and the value's
canonical JSON. Redaction deletes the value and the salt and keeps the commitment. History still verifies (each row
proves a value existed, and which changeset wrote it), but the value is gone, and because the salt is gone too, a short
value like a phone number can't be guessed back by hashing candidates.

```ruby
row.verified?   # the commitment matches the value (true once redacted: nothing left to check)
```

## Scrubbing a field

```ruby
Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'privacy request')
```

This scrubs the field from every version of the record, applied or proposed, and removes it from the record's
tombstone snapshots. Options:

- `value:` scrub only versions (and tombstone snapshots) holding this value, leaving the field's other history alone.
- `remedy:` the live value afterwards (nil by default), written as a new version so a rebuild lands on it. Pass
  `Retcon::Redaction::KEEP` to leave the live value alone when it is already clean.

```ruby
Retcon::Redaction.field(venue, :phone, actor: staff, reason: 'posted by mistake', value: '555-0100',
                                       remedy: Retcon::Redaction::KEEP)
Retcon::Redaction.nullify(member, :phone, :bio, actor: staff, reason: 'privacy request')
Retcon::Redaction.sentinel(member, :email, sentinel: ->(m) { "deleted-#{m.id}@deleted.invalid" },
                                           actor: staff, reason: 'privacy request')
```

`nullify` sets one or more columns to `NULL` and scrubs their prior versions and tombstones; `sentinel` replaces a
column (such as a `NOT NULL` or `UNIQUE` column) with a static value or a `->(record)` proc and records the sentinel as
the new head version so live rows and history agree.

Every redaction is a changeset of kind `redaction` recording who, when, why and which version rows, never what was
removed. It fires the `redacted` event.

## Purging a record

Normal `destroy!` writes a tombstone snapshot so `retcon_revive!` can bring the record back. When a record and its
entire history must be deleted for good:

```ruby
venue.retcon_purge!(actor: staff, reason: 'takedown')
# or in bulk (a Relation, an Array of records, or ids with model:):
Retcon::Redaction.records(Venue.where(audience: 'retired'), actor: staff, reason: 'retired')
```

By default (`history: :redact`, or whatever `data_policy purge_history:` sets on the model), purging deletes the live
row, scrubs every version's value and salt while keeping commitments, strips every tombstone snapshot and marks the
record purged (`Model.retcon_history.purged?(id)`), shreds any `Retcon::Shred` keys the record owns, and purges any
`Retcon::Edge` rows pointing to or from it. Revives, unapplied proposals targeting the record, and reverts of older
changesets leave purged records dead.

- `history: :delete` deletes every history row for the record outright (and withdraws proposals left empty), omitting
  its id from the redaction changeset's metadata when even the record's past existence is sensitive.
- `destroy: true` runs Active Record `destroy!` callbacks (file cleanup, `dependent: :destroy`) without writing an
  intermediate plaintext tombstone snapshot.

## Pseudonymizing an editor

```ruby
Retcon::Redaction.editor(user, by: staff, reason: 'account deleted')
```

History stores actor ids, so this rewrites one actor row: their identity is replaced with a stable pseudonym such as
`editor-3f9a1c2b`. Their edits stay, grouped under the pseudonym, so they can still be audited and reverted.

## Deletion requests

```ruby
result = Retcon::Redaction.erase(user, by: deletion_job, reason: 'deletion request')
result = Retcon::Redaction.erase(user, by: deletion_job, reason: 'left audience', scope: audience.id)
```

For an automated personal deletion request over shared versioned records, `erase` does three things in one transaction:

1. reverts everything the person authored (in `scope:` when given; see [Reverts](#reverts));
2. scrubs every value they wrote from history;
3. pseudonymizes them (when unscoped).

Later edits by other people to the same fields are not touched: they come back in `result[:review]` as a proposal,
because a deletion request can't wipe other people's work. The result is `{ revert:, review:, flagged:, redaction: }`.
For full model-driven Right to be Forgotten across owned rows, references and shred keys, see [Privacy](#privacy).
