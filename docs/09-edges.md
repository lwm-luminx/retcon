# Edges

Relationships between records (an episode recorded at an event, a person hosting a night) are often rows in a link
table whose identity is the triple **subject, predicate, object**. `Retcon::Edge` versions them like any record and
adds two rules: linking the same triple again revives the row it had, and removed edges leave the live table.

```ruby
class EntityLink < ApplicationRecord
  include Retcon::Edge

  retcon_triple subject: %i[item_type item_id], predicate: :predicate, object: %i[target_type target_id]
end
```

A polymorphic end is `[type_column, id_column]`; a plain end is one id column. Give the table a unique index on the
triple. `discriminator:` names one more identifying column, for a triple that may appear more than once (two slots
on the same night, say).

## Linking and unlinking

```ruby
EntityLink.link!(episode, :recorded_at, event, status: 'linked')   # creates, updates or revives
EntityLink.unlink!(episode, :recorded_at, event)                   # tombstones; nil when there was no edge
```

`link!` updates a live edge in place, writing a version only for attributes that changed. If the triple was linked
before and removed, it revives that row, keeping its id and its whole history, instead of starting a new one. It
finds the old row through the tombstone snapshots, with a jsonb containment query on the history table's GIN index.

## Editing outgoing edges as a set

`link!` adds one target and `unlink!` subtracts one. Their aliases are `add_edge!` and `remove_edge!`.
Only the named triple is affected. To specify the entire membership, use `set_edges!` or `replace!`.

```ruby
venues = EntityLink.edges(episode, :recorded_at, to: Venue)
Retcon.as(editor) do
  venues.add!(hall)
  venues.remove!(studio)
  venues.replace!([hall, studio])                 # exactly these two
  venues.union!([annex])                          # keep both and add the annex
  venues.intersection!([hall, annex])             # drop the studio
  venues.difference!([annex])                     # leave the hall
  venues.symmetric_difference!([hall, studio])   # toggle both, leaving the studio
end

venues.include?(studio)                           # true
venues.subset?([hall, studio])                    # true
venues.same_members?([studio])                    # true
```

A set reads current membership on each call. Its scope is one subject, predicate and discriminator (default
`nil`). For polymorphic targets, omitting `to:` includes **all target types**. Supply a model class to narrow it.
The following clears only venues, keeping any events linked by the same predicate.

```ruby
Retcon.as(editor) { EntityLink.set_edges!(episode, :recorded_at, [], to: Venue) }
```

Set operations accept a collection of targets or another edge set on the same link model. Plain ends also accept
IDs. Duplicate targets count once. Comparisons include `proper_subset?`, `superset?`, `proper_superset?`,
`intersect?` and `disjoint?`. They compare target identities, ignoring link attributes, and require no actor.

Each collection edit returns the resulting live link rows. It writes only the membership changes in one changeset.
Kept links retain their attributes and history. An unchanged set writes no changeset. `clear!` is shorthand for
`replace!([])`. Pass an explicit empty collection to clear a set. A missing collection raises an error.

Edits through these methods share a PostgreSQL transaction advisory lock per link table, subject, predicate and
discriminator, including when the set starts empty. Direct SQL writers do not participate in this lock.

## Walking the graph

Removed edges leave the live table, so anything that reads the live table, including
[graph_query](https://lwm-luminx.github.io/graph_query/), walks only live edges with no extra filter:

```ruby
class MediaEpisode < ApplicationRecord
  graph_edge :recorded_at, to: Event, through: EntityLink, source: :item_id, target: :target_id,
                           where: { item_type: 'MediaEpisode', predicate: 'recorded_at', target_type: 'Event' }
end
```

graph_query sees only the links that exist now. Who linked or unlinked an edge, and when, is in its history like any other record.
