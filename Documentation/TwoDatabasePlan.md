# Two Databases on Every Device

Status: the target is approved; implementation is in progress. Fresh installs now build their
durable local library directly at `SharedDatabase.sqlite`. Older split-only installs with
`LibraryRuntime.sqlite` retain a checkpointed promotion path. Cache compatibility and migration
work still prevent full convergence; do not treat this document as an assertion that #394 is
done.

## Target

Every installation uses the same two active durable stores:

| Store | Permanent responsibility | CloudKit |
| --- | --- | --- |
| `UserState.sqlite` | Portable user state: subscriptions and tombstones, podcast preferences, playback/progress, queue and playlists, bookmarks, and portable listening history/baselines/summaries | Yes; the only CloudKit-backed store |
| `SharedDatabase.sqlite` | The local podcast library used directly by feeds, player, downloads, search and other features: podcast/episode metadata, chapters, show notes, local transcripts/AI content, artwork references and device-local information | Never |

`PodcastCache.sqlite` and `LibraryRuntime.sqlite` are historical implementation files, not
parts of the target runtime. Preserve existing files. Do not delete either file as part of
this work; disk reclamation requires a separate decision after replacement paths are proven.

An existing populated `SharedDatabase.sqlite` stays in place and opens locally with CloudKit
disabled. Do not copy the whole library, reattach its legacy CloudKit mirror, or overwrite it
with cache data.

## Current implementation status

- Upgraded installs open their existing `SharedDatabase.sqlite` directly with CloudKit off.
- `libraryOrigin` distinguishes legacy and built libraries. A `SharedDatabase.sqlite` with no
  origin marker is treated as legacy. Only legacy libraries run the legacy UserState copy.
- A fresh install writes the `built` origin before creating `SharedDatabase.sqlite` and builds
  the durable library there. It may open `PodcastCache.sqlite` for first-build compatibility
  hydration and migration; the UI still uses the durable SharedDatabase library.
- An older split-only install with `LibraryRuntime.sqlite` keeps using that durable file until
  its ready state is recorded. At a later launch, promotion checkpoints the SQLite WAL and
  closes WAL mode and holds an exclusive SQLite transaction through the rename to
  `SharedDatabase.sqlite`. It leaves an old shared-memory sidecar in place if SQLite retains
  it. If promotion cannot complete safely, the runtime remains available for retry. Normal
  WAL maintenance targets SharedDatabase only. An obsolete build marker or an open error
  cannot discard the runtime or an interrupted built library.
- Feed refresh, local edits and playback analytics no longer write normal cache mirrors.
  Cache-backed compatibility hydration, one-time migration and deletion cleanup remain.
- Cache-only alignment/jobs, missing-episode references, settings/bookmark details,
  transcription history and AI transcripts/chapters migrate idempotently into the local
  library. Older AI rows without revision manifests are included, with chapter progress and
  play state retained. Cache rows remain intact as historical recovery data.
- Once cache-local migrations, AI recovery and library backfill complete, direct-library
  startup skips opening `PodcastCache.sqlite`
  (`StoreCacheOpenDecision`). Startup never creates a missing cache file: when it is absent,
  the cache-only migrations are recorded complete (nothing to copy) and the first build,
  feed fill and reconciliation run from UserState and RSS alone. A cache that exists but
  fails to open never blocks the library and leaves its migrations pending. It is retried once per launch until
  three consecutive launches fail with readable file bytes (a protected/unavailable file does
  not count); then it is not opened again until its size, modification date or the app build
  changes (`StoreCacheOpenBackoff`). The app preserves the database file.
- Legacy UserState copy checkpoints and listening baseline scratch rows now live in
  SharedDatabase. A pending copy from an earlier build replays once through stable
  identity and timestamp merges, with first-writer baselines. Subsequent interruptions
  resume from the local checkpoint. If the live history changes during verification,
  the history copy and verification replay without altering confirmed account records.
  Published baselines keep their original values. Completed copies stay complete. The copy leaves raw
  sessions and generated transcripts and chapters in SharedDatabase without mirroring them
  to the cache. Portable reconciliation still waits until the copy completes.
- The legacy subscription cutoff still filters unfamiliar pre-cutover rows locally on
  established legacy devices. The app does not write subscription tombstones based on a
  missing library row. Built libraries restore active subscriptions without that cutoff.
- Cache-only rows that can never resolve (#394): the cache-local and AI-content migrations
  give up after three launches without progress, and only after the library has finished
  its first build and feed fill. The migration is then recorded complete and the number of
  abandoned rows is kept; the rows stay in the cache file. An invalid AI revision is now
  skipped rather than aborting the pass, so valid rows from the same pass are saved. A
  cache that has been given up on no longer keeps the library backfill pending.
  Support Diagnostics shows "Historical cache" (counts and flags only).
- Portable reconciliation (`applySyncedUserStateIfPossible`, `reconcileSplitRuntimePlaylists`,
  `importRemotePlaybackState`) no longer requires a cache container; the importer receives it
  only as an optional migration fallback while it is still open.
- Resume positions (Dec 2026): Core Data uploads `PlaybackSessionSync` only while the app is open, so
  a pause from the lock screen stayed on the device. Each device therefore also writes its last
  session to the iCloud key-value store (`PlaybackSessionBeacon`, public feeds only). It is a hint for
  the player, not a third store; UserState stays authoritative for episode state.
  `PlaybackPositionPolicy` decides between two positions of one episode: a device that knew the other
  position wins with the later one, otherwise the furthest wins. The importer applies the same rule
  through `maxPlayPosition`. Apple TV still writes and reads only the synced rows.
- Direct restore fetch (Dec 2026): the CloudKit zone still holds the records of the former
  full-library sync, because clients can't delete records of entities they no longer model. A new
  device's first Core Data import pages through all of them before it is done. `CloudUserStateFetch`
  therefore queries `CD_SubscriptionSync`, `CD_PlaylistSync`, `CD_PlaylistEntrySync` and
  `CD_EpisodeStateSync` directly (`CD_entityName` must be queryable), keeps them in memory and
  projects them additively. They are never written to UserState, which would export duplicates.
  The restore settles once they are applied and feeds are loaded; Core Data's import continues
  and stays authoritative, and also brings bookmarks, preferences and listening history. If the
  query fails, the restore falls back to the arriving rows below. A restore that finished this way
  settles without waiting for the import; the restore stays pending until the import's own pass has
  been applied. That pass steps aside for uploads and the background, so the restore watch repeats
  it (30 s, backing off to 5 min) while the app is open, and playback does not interrupt it.
  Podcasts are counted by what was applied, because several records can name one podcast. A record
  that can never be read is skipped and does not hold back the others. Deleting the old records from
  the zone remains a separate, unscheduled decision.
- Second-device restore (Dec 2026): Core Data reports the first CloudKit import only when it is
  complete, which can take many minutes. While it runs, `ModelContainerManager` counts the rows
  that have reached UserState and projects subscriptions, playlists and playlist entries
  (`applyArrivingMembership`): additive, no seeding, no saved cursors. Import passes that start
  before the first import is complete drop their cursors, because CloudKit does not deliver records
  in `updatedAt` order and a saved cursor would hide older records that arrive later. The complete
  pass after the import stays authoritative. Established devices publish `LibraryRestoreSnapshot`
  (first 60 public Up Next entries and totals) to the iCloud key-value store next to the
  subscription manifest. It is display data: it never creates entries, subscriptions or episodes.
- `runtimeProjectsFromCache` / `usesInMemoryRuntimeProjection` are replaced by
  `isFirstLibraryBuildRuntime`, which depends only on the bootstrap mode and the
  direct-build pending marker. Every install uses a durable on-disk library; this flag gates
  only the one-time first build of a split-install library. The first build seeds from the
  cache when one is present (older split-only installs) and otherwise from UserState plus the
  checkpointed feed fill.
- Launch critical path (#518, Nov 2026): for an existing local library only local work runs
  before the first usable UI: App Group/lineage read, promotion, UserState open, the
  historical cache open while its migrations are unfinished, the one-time index backfill,
  the SharedDatabase open and any locally known pending reset cleanup. The remote reset
  fence is fetched concurrently and awaited for at most 1.5 s before UserState opens; a
  check that misses the deadline keeps running, persists any fence it finds, and until it
  resolves (bounded at 30 s, after which the launch counts as offline exactly as before)
  portable write drains, reconciliation and imports wait for it. Our own pending fence is
  re-saved in the background after local cleanup. The cache-local and AI-content migrations
  now run once per process right after the library is shown (foreground only), and
  reconciliation, imports and the library backfill await that pass. Each phase is timed in
  Support Diagnostics ("Last completed store opening", "Store opening in progress", "Last
  unfinished store opening", "First usable library after process start", "Deferred launch
  maintenance"). Residual: the UserState CloudKit mirror can start exporting before a slow
  fence check resolves; that was already true for offline launches. 4245e89b did not add
  work to this path (it only skips a missing cache); no device timing has proven which phase
  caused the reported wait.
- A prolonged startup wait is an opening/update status, not a progress estimate. Launch
  diagnostics now record the local store filename and its initial SQLite/WAL sizes so a slow
  `SharedDatabase.sqlite` or older `LibraryRuntime.sqlite` open can be distinguished.
- Transcript alignment/jobs, unresolved episode retry records, and the cache mirrors for local
  settings/bookmark details now migrate idempotently to the local library; production callers
  use the library. Feed-alias mirroring and unused raw extension-element writes are retired.
  The runtime projection and migration-only cache readers still prevent full convergence.

The promotion step does not complete the epic by itself. The live cache dependencies below
must be migrated before normal app and extension paths can stop opening or modifying the
cache. `LibraryRuntime.sqlite` must remain usable until promotion succeeds; neither historical
file may be discarded as a shortcut.

## Remaining implementation checklist

### Bootstrap and promotion

- [x] Preserve existing `SharedDatabase.sqlite` as the local library and keep CloudKit off.
- [x] Persist a `legacy` or `built` library origin; treat an unmarked existing library as
  `legacy`.
- [x] Add checkpointed, exclusive runtime-file promotion after the projection is ready, with
  retry on a later launch if a safe checkpoint or rename is not possible.
- [x] Confirm origin checks cover crash/relaunch and every app/extension entry point. A built
  library must never trigger old-library-to-UserState copying or
  `tombstoneSubscriptionsMissingFromLibrary` based on incomplete feed data.
- [ ] Validate every starting state: populated legacy library; older split-only runtime;
  UserState plus cache; UserState only; cache only; clean install; and missing/inaccessible
  known library. Code paths: UserState-only, cache-only and UserState+cache classify as a
  split install and build a `built` library (cache optional since Nov 2026); covered by unit
  tests, not yet run on a device.
  Preserve the existing fail-closed recovery choice when prior library evidence exists.
- [ ] Confirm a completed promotion resumes any unfinished feed-fill cursor and preserves
  queue, playlist, bookmark, playback and history references through interruption/relaunch.

### Move live cache-only data and callers

Audit each model and its production readers/writers before changing schemas or deleting code.
Move required device-local data into `SharedDatabase.sqlite` or an appropriate local record,
then switch all callers before stopping cache writes:

- [x] `CachedTranscriptAlignment` and `CachedTranscriptSynchronizationJob`: transcript
  alignment and its durable sync work.
- [x] `CachedMissingEpisodeReference`: unresolved queue and playlist episode references.
- [x] `FeedAlias`: redirected feed identity has no product reader; endpoint changes persist
  directly on the local Podcast and publish the current subscription manifest.
- [x] `CachedPodcastLocalSettings` and `CachedBookmarkDetail`: missing device-local fields
  are backfilled, and a receipt is recorded in the migration scratch store after the
  `SharedDatabase` save. Historical source rows remain in place.
- [x] `CachedFeedExtensionElement`: no product reader consumes raw extensions; typed namespace
  fields are already stored on the canonical podcast/episode models, so normal projection no
  longer writes duplicate raw rows.
- [x] Migrate existing AI transcripts, AI chapters and their progress to the local library,
  including older materialized rows without revision manifests. The migration does not write
  this content to UserState/CloudKit; cache source rows remain intact until separate cleanup.
- [x] Stop normal feed/edit/playback flows from mirroring podcasts, episodes, chapters,
  transcripts and analytics into cache. Cache projection is retained only for compatibility
  hydration, migration and recovery.
- [x] Move the legacy copy's checkpoints into SharedDatabase. Resume partial copies without a
  cache file or duplicate portable history.
- [ ] Audit RSS refresh, chapters, transcripts, downloads, search, playback, widgets, Watch,
  CarPlay, App Intents and share extension reads/writes against the permanent library.

Any necessary SwiftData schema change must be checked on a copy of a large real
`SharedDatabase.sqlite` first. Avoid an unexpected multi-gigabyte migration or first-launch
stall. Tests should use anonymized fixtures, never a user's database or private feed data.

### Retire obsolete infrastructure after the caller audit

- [x] Route normal feed parsing/refresh and local chapter, transcript and download metadata
  through the active durable library. Portable user changes continue to commit durably to
  `UserState.sqlite` and reconcile by stable identity.
- [ ] Remove cache mirroring/backfill/rebuild tasks, `StoreSplitFeedCacheWriter`,
  `PodcastCacheRepository`, obsolete cache-only migration slices and projection flags only
  after their callers and retained data are handled.
- [ ] Stop opening `PodcastCache.sqlite` and `LibraryRuntime.sqlite` in ordinary app or
  extension startup after their first-build, migration and old-install recovery roles are
  retired. Missing or corrupt obsolete files must not block a usable library.
  Partial: a missing cache is never opened or created, and a completed install skips it. A
  corrupt cache stops being opened after three failed launches, and unresolvable migration
  rows stop retrying after three passes on a complete library. Legacy UserState copy no
  longer needs cache. The older split-only build readers and `LibraryRuntime.sqlite`
  promotion continue to serve interrupted historical installs.
- Before a separate cleanup can delete the cache readers/writers (`StoreSplitFeedCacheWriter`
  (`PodcastCacheRepository` no longer exists), `StoreSplitCompatibilityProjectionService` cache seeding,
  `StoreSplitAIContentSyncWriter` cache tombstones in `EpisodeActor`, the cache-backed
  deletion cleanup in `PodcastModelActor`, the cache-local/AI-content migrations and the
  `StoreSplitMigrationDiagnostics` cache readouts):
  - older split-only (`LibraryRuntime.sqlite`) installs must have built and promoted;
  - built libraries seeded from a cache (first build, transcript backfill, cache recovery)
    must have finished;
  - the cache-local and AI-content migrations must be complete or abandoned on the devices
    that still have a cache;
  - deletion cleanup and AI-transcript tombstones that write into the cache while those
    migrations are pending must be removed together with the migrations.
  Not done in this change; the files stay intact.
  An unreadable cache on a UserState+cache install with no other evidence still classifies as
  possible legacy loss and shows the existing fail-closed recovery choice.
- [x] Update `AGENTS.md`, user help, diagnostics and architecture/release documentation to
  describe the shipped two-store behavior. Mark older `PodcastCache`/`LibraryRuntime`
  end-state proposals as superseded history.

### Subscription bootstrap (#441)

- [x] A subscribed library podcast with no episodes stays eligible for its first fetch until a
  fetch succeeds. `SubscriptionHydrationScheduler.dueFeeds` derives this from the durable
  local Podcast/metadata rows, with backoff taken from the failure fields the fetch records.
  No new store and no in-memory timestamps.
- [x] Hydration runs at launch, on foreground and after an import that changed the
  subscriptions stream, not on every CloudKit event. Concurrent triggers join one in-flight
  pass; same-feed refreshes are deduplicated by `FeedRefreshCoordinator`. The scheduler
  never tombstones or deletes.
- [ ] Bounded concurrency, queue-priority latency and readiness UI belong to #483 and #443.

## Validation before calling #394 complete

- [ ] Existing populated upgrade preserves subscriptions, library/episodes, playlist order,
  playback progress, bookmarks, downloads, transcripts and listening totals, with no whole-
  library copy and no legacy CloudKit reattachment.
- [ ] Existing split-only and fresh installs converge to the same two active stores. A second
  device receives UserState changes and rebuilds local feed data without empty or stale
  tombstones.
- [ ] Interrupt promotion/backfill, relaunch and retry; verify SQLite/WAL consistency, origin,
  late-arriving references and exactly-once portable history totals.
- [ ] Cover background/foreground transitions and player, widget, Watch, CarPlay, App Intent
  and share-extension entry points with focused tests.
- [ ] Confirm ordinary launch remains usable and does not repeatedly scan or copy the whole
  library. The under-two-second target in this plan is aspirational, not a release assertion.
- [ ] Confirm normal app/extension paths no longer open or modify `PodcastCache.sqlite` or
  `LibraryRuntime.sqlite` once first-build, migration and older split-only recovery are
  complete. Preserve their files pending a separate cleanup decision.
- [ ] Record physical-device and two-device checks tracked separately by #402; do not claim
  those checks passed without evidence.

## Safety constraints and separate work

- Never reattach `SharedDatabase.sqlite` to CloudKit, purge CloudKit metadata, reset a user's
  library, or copy an unverified cache over newer local/user state.
- Preserve queue/playlist identities, deletion tombstones, listen history and downloaded-file
  paths. Missing or late episodes must not delete queued or synced intent.
- Do not add a third persistent authority, a generic persistence framework, or a blocking
  foreground migration screen. A usable local library opens promptly.
- Keep obsolete database files intact. Stop using them first; any later file deletion needs a
  separate explicit decision and validated recovery.
- #395 (UserState CloudKit export evidence) and #359 (portable playlist identity) remain
  separate issues. This plan does not close them or claim their work is complete.

## Playlist membership authority (#542, December 2026)

Playlist and Up Next membership has exactly one authority: `PlaylistEntrySync` in
`UserState.sqlite`, with Up Next under `Playlist.upNextMembershipID`. It changes only
through explicit `PlaylistMembershipChange` commits (add, remove, move, completion
dequeue, re-add), with a durable device-local pending queue when UserState is
unavailable. Settings publishes write the `PlaylistSync` header only. `QueueEntrySync`
and older Up Next playlist IDs are legacy inputs read only by the one-time
`UpNextMembershipSeed`. Details: [UpNextMembership.md](UpNextMembership.md).

## Migration scratch store and frozen library schema (17 December 2026)

Adding the four copy-ledger tables to `SharedDatabase.sqlite` (#394), and a stored
`PodcastSettings` toggle, each made Core Data copy the whole library on the next
launch. Copy checkpoints, baseline scratch rows, verification records and
cache-detail receipts now live in `LibraryMigration-<store UUID>.sqlite` next to
the library, and the toggle is stored in `UserDefaults`, so the library schema
matches v2026.43 again. Receipts are saved directly after the library values
rather than atomically with them; an interruption between the two only re-runs a
fill of still-empty fields. `LibrarySchemaFreezeTests` guards the schema.
