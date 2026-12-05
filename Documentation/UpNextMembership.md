# Playlist and Up Next membership (#542)

Status: current architecture as of December 2026. Supersedes the dual
`QueueEntrySync` / `PlaylistEntrySync` resolution and the snapshot-merge writer.

## One authority

- **Authoritative membership** is `PlaylistEntrySync` in `UserState.sqlite`
  (the only CloudKit store). One record per `(playlistID, feedURL, episodeID)`.
- **Playlist settings** are `PlaylistSync` headers. Writing settings never
  touches membership records.
- **SharedDatabase `Playlist` / `PlaylistEntry` rows are a derived projection.**
  They are rebuilt from the authority by `StoreSplitUserStateImporter`. Launch,
  RSS refresh, hydration, download-policy and settings changes never publish
  membership.
- **Up Next** is a built-in manual playlist with the stable sync ID
  `Playlist.upNextMembershipID` (a fixed UUID). Its header carries the
  default-queue title, so released 2026.35/36 clients alias it to their own
  queue by title.

## Retired legacy records

The following are legacy migration inputs only. New code never writes them and
reads them only inside the one-time seed (`UpNextMembershipSeed`):

- `QueueEntrySync` (all records)
- `PlaylistEntrySync` whose `playlistID` belongs to any other Up Next header
  (`Playlist.defaultQueueSyncID` or older per-device UUIDs)

Their schema declarations stay because the CloudKit record types are deployed.
Released clients still write them; new clients ignore those writes (see Risks).

## Resolution rule

For one playlist ID, records are grouped by the normalized identity key
`PlaylistMembershipResolver.identityKey(feedURL:episodeID:)` (feed URL spelling
variants collapse). The newest record wins (`updatedAt` descending, record `id`
ascending as the deterministic tie-breaker). An active winner is a member; a
tombstone winner is not. Nothing is inferred from absence. Effective order is
`(sortIndex, addedAt, identityKey)` ascending.

## Explicit mutations

`StoreSplitPlaylistSyncWriter.apply(_ change: PlaylistMembershipChange)` is the
only membership write. A change carries:

- `playlistID`: the sync ID (`Playlist.storeSplitSyncID`).
- `order`: this device's projected order *after* the mutation. It may omit
  members that are not resolved on this device; they keep their positions.
- `upserts`: identities explicitly added, re-added or moved, with `addedAt`
  (now for an add or re-add, the existing value for a move).
- `removals`: identities explicitly removed (user removal, completion dequeue,
  pruner).
- `date`: the user-intent time. A removal or upsert is written only when it is
  not older than the current winner for that identity, so a delayed retry never
  overrides a newer decision.

Placement: an upserted identity goes directly after its nearest preceding
member in `order` that is a current authoritative member. With no predecessor
it goes to the front; when it is last in `order` it goes to the end of the
authoritative list (after unresolved members). Sort indices are assigned
between unchanged neighbours, renumbering only when there is no gap. Only the
changed records are written.

Callers commit the authoritative change first and save the local projection
afterwards. If UserState is unavailable or the commit fails, the change goes to
`PlaylistMembershipPendingChanges` (device-local, durable, bounded) and the
local projection is still saved; pending changes are replayed idempotently
before every playlist import. A replayed change keeps its original `date`.

Settings: `StoreSplitPlaylistSyncCoordinator.publishSettings(_:)` writes the
`PlaylistSync` header only. Deleting a playlist tombstones its header and
entries (`tombstonePlaylist`).

## One-time seed (legacy boundary)

Before any playlist import, if no canonical Up Next membership exists yet
(no `PlaylistSync` and no `PlaylistEntrySync` with `upNextMembershipID`):

- An **upgraded install** (`StoreLibraryOrigin` is `.legacy`) seeds from its own
  local Up Next projection: every local member becomes an active canonical
  record (timestamp now, local order), and every identity that is active in the
  legacy streams but not local gets a canonical tombstone (timestamp now). Its
  local library is complete, so its visible queue is the truth.
- **Any other install** seeds from the legacy effective membership (the old
  resolver over legacy aliases plus `QueueEntrySync`), keeping each record's
  own timestamps so a later local seed on an upgraded device always wins. It waits until at least one legacy record has arrived, so a fresh install
  never marks an empty queue as authoritative before iCloud delivers it.

The seed writes the canonical Up Next header. It runs once per account, not on
every launch. DEBUG builds add a repair action to replace canonical Up Next with
this device's visible queue (same as the upgraded-install seed, forced).

## Restore and hydration

Restore readiness, hydration priority and progress counts read only canonical
membership: members of the playlist ID, resolved by the rule above. Unresolved
members keep their position and are hydrated by feed; they never change
membership. A fully projected queue shows no restore UI.

## Risks

- A device still running a released build (2026.35/36) keeps writing legacy
  records, which new builds ignore. Its edits do not reach updated devices
  until it updates. Updated devices' edits still reach it, because it aliases
  the canonical header by title and newer playlist records outrank its queue
  records.
- If a fresh install seeds from legacy data before an upgraded install has run
  the new build, the upgraded install adopts that seed. Use the DEBUG repair (or
  any explicit edit) on the device whose queue is correct.
