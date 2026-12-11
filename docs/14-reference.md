# Reference

## Retcon

| Method | Does |
| --- | --- |
| `Retcon.as(actor, on_behalf_of: nil) { }` | attributes every change in the block |
| `Retcon.actor` | the current actor, or nil |
| `Retcon.changeset(actor:, message:, scope:, kind:, metadata:) { }` | one applied changeset, one transaction; returns it |
| `Retcon.propose(actor:, message:, scope:, metadata:) { \|p\| }` | opens a proposal; returns it |
| `Retcon.edit(record, attributes, actor:, message:, base:)` | commits, proposes or denies through the policy |
| `Retcon.policy = ->(actor, record, changes) { }` | returns `:commit`, `:propose` or `:deny` |
| `Retcon.revert(changesets, actor:, message:)` | returns a `Revert::Result` |
| `Retcon.revert_actor(actor, actor:, since:, scope:, message:)` | reverts what an actor authored |
| `Retcon.bypass { }` | writes skip history (and are swept later) |
| `Retcon.verify(model, sample: 100)` | live rows that disagree with history |
| `Retcon.replaying?` | true while retcon writes live rows from history |
| `Retcon.on(event) { \|changeset\| }` | subscribes to an event |
| `Retcon.allow_unattributed = false` | saves with no actor raise |

## Retcon::Changeset

`versions`, `records`, `changes`, `apply!(committer:, on_conflict: :raise)`, `reject!(by:, reason:)`,
`withdraw!(by:)`, `amend!(by:, message:) { |p| }`, `revert!(actor:, message:)`. Scopes: `applied`, `proposed`.

## Retcon::Proposal::Builder

`update(record, fields, base: nil)`, `create(model, attributes)`, `destroy(record)`.

## Retcon::Actor

`Actor.resolve(thing, on_behalf_of: nil)`, `Actor.named(kind, name)`, `Actor.system`, `Actor.untracked`,
`Actor.kinds = {}`, `#record`, `#label`, `#redacted?`, `#pseudonymize!`.

## Retcon::Redaction

`field(record, field, actor:, reason:, value: KEEP, remedy: nil)`,
`nullify(record, *fields, actor:, reason:, value: KEEP)`,
`sentinel(record, field, sentinel:, actor:, reason:, value: KEEP)`,
`record(record, actor:, reason:, history: nil, destroy: false)`,
`records(targets, actor:, reason:, model: nil, history: nil, destroy: false)`,
`editor(actor, by:, reason:)`, `erase(actor, by:, reason:, scope: nil)`, and `#retcon_purge!` on versioned or privacy
models.

## Retcon::Bulk

`upsert(model, rows, unique_by:, actor:, message: nil)`.

## Retcon::Edge

`retcon_triple(subject:, predicate:, object:, discriminator: nil)`, `link!(subject, predicate, object, attributes)`,
`unlink!(subject, predicate, object)`, `retcon_identity(subject, predicate, object)`.

## Retcon::Privacy

`personal_data(*fields, kind:, shred: nil, retain: nil, from: :created_at, expire: :field, erase: nil, sentinel: nil, note: nil)`,
`sidecar_data(*fields, kind:, table: nil, retain: nil, from: :updated_at, expire: :field, note: nil)`,
`data_subject(*targets, action:, subject: nil, scope: nil, scoped: nil, polymorphic: nil, remedy: nil, sentinel: nil, history: nil, shred_scope: nil, before: nil, handler: nil, note: nil)`
and `data_policy(backup: true, purge_history: :redact, allow_unshredded_backup: false, note: nil)` in a model that
includes `Retcon::Privacy::Model`; `Model.shred_preload(records)`, `Model.shred_backfill!`,
`Model.sidecar_preload(records)`, `#shred!`, `#wipe_sidecar!`, `#privacy_scrub!`, `#retcon_purge!`,
`#plain_attributes`. `Privacy.forget!(subject, actor:, reason:, scope: nil, authored: nil, delete_subject: false, history: nil)`,
`Privacy.scrub_record!(record, actor:, reason:)`, `Privacy.scrub_records!(targets, actor:, reason:, model: nil, scope: nil)`,
`Privacy.crypto_wipe!(owner, scope: :all, purpose: nil)`, `Privacy.crypto_wipe_records!(model, ids, scope: :all)`,
`Privacy.subject_rules(subject: nil)`, `Privacy.unaccounted_subject_columns(target_table, subject: nil)`,
`Privacy.verify_subject_coverage!(target_table, subject: nil)`, `Privacy.catalog(kind: nil)`,
`Privacy.exclude_from_backup(*tables, note: nil)`, `Privacy.backup_exclusions`, `Privacy.backup_excluded_tables`,
`Privacy.pg_dump_exclusions(schema: 'public')`, `Privacy.backup_audit(include_actors: true)`, `Privacy.sweep!(now:)`,
`Privacy.report(kind: nil)`, `Privacy.kinds`.

## Retcon::Shred

`key_for(owner, scope: nil, purpose: nil, create: true)`, `compose_scope(scope, purpose: nil)`,
`shred(owner, scope: :all, purpose: nil)`, `shred_blobs(blobs)`, `encrypt(value, key, context:)`,
`decrypt(blob, context:)`, `shredded?(blob)`, `preload(blobs)`, `cached { }`, `key_encryption_key=`,
`previous_key_encryption_keys=`, `rewrap!(batch_size: 500)`.

## Retcon::Projection

`Projection.pause { }`, `Projection.catch_up_all!(limit: nil)`, `Projection.rebuild_all!(batch_size: 500)`,
`Projection.models`, `Projection.computed_models`. In a model that includes `Retcon::Projection::Model`:
`projection(mode: :sync, key: nil, backup: true, allow_unshredded_backup: false, note: nil, scopes: nil) { watches ...; compute ... }`,
`Model.refresh!(keys, seq: nil)`, `Model.catch_up!(limit: nil)`, `Model.lag`, `Model.cursor_seq`,
`Model.rebuild!(batch_size: 500)`, `Model.verify(sample: 100)`. In a `Retcon::Model`:
`computed(column, watches: nil) { |record| ... }`, `Model.retcon_recompute!(ids = nil, batch_size: 500)`,
`Model.retcon_verify_computed(sample: 100)`.

## Retcon::Schema (migrations)

`create_retcon_shred_keys`, `create_retcon_sidecar(table, id_type: nil, table_name: nil, unlogged: false) { |t| }`,
`create_retcon_projections`, `create_retcon_projection(table, id: :bigint, unlogged: false) { |t| }`,
`create_retcon_tables`, `version_table(table, id_type: nil)`, `add_retcon_dirty_trigger(table)`.

## Errors

| Error | Raised when |
| --- | --- |
| `Retcon::Conflict` | fields changed since the base; `#conflicts` lists `FieldConflict`s |
| `Retcon::Invalid` | a record would be invalid after applying history to it; `#record` |
| `Retcon::InvalidState` | a changeset can't move to the state asked for |
| `Retcon::Denied` | the policy refused an edit |
| `Retcon::NotVersioned` | a model or table isn't set up for retcon |
| `Retcon::Error` | the base class, and other misuse |

`Retcon::FieldConflict` has `model`, `record_id`, `field`, `base_seq`, `head_seq`, `current` and `proposed`.
