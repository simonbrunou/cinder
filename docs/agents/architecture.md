# Architecture invariants

## Stack

- One self-hosted instance per household: low concurrency, a single admin who approves, a handful
  of requesters. Design and defaults target that scale, not multi-tenant SaaS.
- Ecto with `ecto_sqlite3` is the only database engine. Cinder uses SQLite on purpose, not
  Postgres.
- The UI is Phoenix LiveView (HEEx) with Tailwind v4, daisyUI (the Phoenix 1.8 default) and
  heroicons. There is no React, so shadcn does not apply. State renders through the shared
  `status_badge` primitive: icon, text and color, never color alone.

## External services go through behaviours

Every external service (TMDB, Prowlarr, torrent and Usenet clients, Jellyfin/Plex,
Audiobookshelf, Booklore, the Prowlarr/Indexers definitions on GitHub) is reached only through a
behaviour, never directly from a context: `Cinder.Catalog.TMDB`,
`Cinder.Acquisition.IndexerSource`, `Cinder.Acquisition.Indexer` (one native adapter per indexer
type), `Cinder.Download.Client`, `Cinder.Library.MediaServer`, `Cinder.Books.Metadata`,
`Cinder.Library.AudiobookServer`, `Cinder.Indexers.Definitions.Source`,
`Cinder.Indexers.ProwlarrApi` (Prowlarr's own API, which the Prowlarr import reads).

- Resolve the implementation at runtime with `Application.fetch_env!/2`, never `compile_env!/2`.
  The Mox mock is defined at runtime, so compile-time resolution breaks
  `compile --warnings-as-errors`.
- Req is the HTTP client. It belongs inside an adapter that implements one of these behaviours,
  not in a context module.
- An adapter's `health/0` backs the `/settings` Test button; its timeout rule is in
  [configuration.md](configuration.md).
- The mailer switches to SMTP only once an admin sets the SMTP host in `/settings`, which no env
  var sets. Until then prod keeps `Swoosh.Adapters.Local` with its mailbox unstarted
  (`config :swoosh, local: false`), so a delivery there exits `:noproc`. A caller of the mailer
  catches exits, as `Cinder.Accounts.UserNotifier` and `Cinder.Notifier.Email` do. Before #1545
  an email change that sent its confirmation crashed the settings page on prod (#1535).
  A user-facing flow that needs a mail to arrive checks `Cinder.Mailer.deliverable?/0` first. A
  test reaches that no-SMTP state with `Cinder.Test.StoppedMailbox.stop!/0`, whose moduledoc
  says why setting `local: false` at runtime does not. A test of a delivery exit past that check
  uses the `Cinder.Test.UnstartedMailbox` storage driver, which leaves the mailbox running. On
  #1551 (for #1546) the triage brief's `local: false` recipe still delivered `{:ok, ...}` in the
  Spec reviewer's probe.
- An adapter that reads a service's body into a list that admits or refuses someone, such as the
  plex.tv share list, refuses the whole answer with `{:error, :unexpected_response}` when a name
  it reads is missing or renamed, as the comment above `share_user_ids/1` in
  `Cinder.Accounts.PlexAuth.HTTP` says. A dropped entry reads as someone refused, and the caller
  acts on it (#1407).
- Search a standard movie by IMDb id. `Catalog.get_movie/1` carries `imdb_id` through for
  this. For a movie with an IMDb id, the Built-in source sends the `"Title Year"` text only to an
  indexer whose movie-search takes no `imdbid`, and `Cinder.Acquisition.judge_movie/3` judges
  each row by the title rule of the query that found it (#1632).

## Status writes go through the choke-points

A movie's `:status` and an episode's derived state (`file_path`, `part_file_paths`, `grab_id`)
are written only by the catalog's concept modules under `lib/cinder/catalog/`:

- `Cinder.Catalog.MovieLifecycle` for every movie status write, upgrades and adoption included.
  Each event is a named verb (`attach/2`, `import_staged/2`, `record_failure/2`, `cancel/2`, ...)
  whose write is a compare-and-swap on the struct the caller read: that is the race-safe poller
  write. `record_submission_failure/3` and `adopt/3` read their own row inside their transaction
  instead. `MovieLifecycle.transitions/0` lists every legal movie edge.
- `Cinder.Catalog.Episodes.transition/3` (`Catalog.transition_episode/3` outside the catalog).
  Its `expect:` form is the race-safe poller write.
- Audited siblings that each own one lifecycle: TV grabs and their verification holds
  (`Cinder.Catalog.Grabs`), episode adoption (`Cinder.Catalog.Adoption`), deletion
  (`Cinder.Catalog.TitleDeletion`), TMDB refresh (`Cinder.Catalog.MetadataRefresh`).

Books and audiobooks follow the same rule through `Cinder.Books.transition_target/3`, plus
their audited siblings: `hold_target/5`, `hold_target_in_frame/3`, `hold_target_on_claim/4`,
`pause_target/1`, `monitor_target/3`, `import_resolution/1`, `Files.record_import/3` and
`record_import_set/3`. Every `book_grabs` mutation lives in `Cinder.Books.Grabs`, except the
download-metrics write: `Books.Grabs.track/2` calls `Cinder.Catalog.GrabMetrics.write/3`,
which TV grabs share. A request's status (an admin's approval or denial) is written only by
`Cinder.Requests`.

## Guarded writes have one contract

The compare-and-swap status write on movies, episodes, book targets, requests and TV grabs is
`Cinder.GuardedWrite.write/4`. Each table has one adapter, named only by its owner (the
`MovieLifecycle` verbs, `Episodes.transition/3`, `transition_target/3`, `Cinder.Requests` and
`Cinder.Catalog.Grabs`; `test/code_health/guarded_write_adapters_test.exs` fences it). The
audited siblings above write an episode's pipeline fields through `Episodes.transition/3` too,
and every request status change, a reopen included, goes through the request adapter. Two
kinds of write of an episode's pipeline fields (`file_path`, `part_file_paths`, `grab_id`,
`search_attempts`) stay outside `transition/3`, and so do the `monitored` writes. The
`Cinder.Catalog.Episodes` moduledoc lists all three too. A new write of those fields goes through
`transition/3` or joins this list with its reason:

- The bulk `search_attempts` writes: `EpisodeSearch.increment_search_attempts/1`,
  `rehunt_parked_episodes/1` and the reset in `MediaProfiles.set_series_language_in_transaction/2`.
  Each is one `update_all` over a set a query chose, outside any grab. The two resets leave
  `updated_at` alone so the sweep's own bump restarts the backoff clock, and a guarded write
  always stamps it.
- The `grab_id` the `episodes.grab_id` foreign key clears (`ON DELETE SET NULL`) when
  `Grabs.cancel_grab/1`, `cancel_mapping_grab/1`, `reject_grab_release/2`,
  `TitleDeletion.cancel_series/2` or `delete_series/3` deletes a grab. Those paths write no other
  pipeline field of those rows. A finish, park or reap writes those rows anyway, so it releases
  them with a guarded write.
- `monitored`, which is not a pipeline field: `Episode.transition_changeset/2` does not cast it,
  so a `monitored` key in `transition/3`'s attrs writes the caller's struct value back.

The residual-file decision claim in `Grabs.decide_grab_file/4` and `discard_grab_file/1` writes
the `grab_files` table, which has no adapter, so it stays a hand-rolled `update_all`.

- A miss is `{:error, :stale_status}`. An owner may rename it at its public boundary
  (`:not_pending` for `/api/v1`, `:not_cancellable`, ...).
- A write with no attrs is a claim: it bumps only `updated_at`, so the frame's other writes act
  on the row the caller read, and it dooms the frame on a miss like any write. It publishes
  nothing: the frame's other guarded writes, or the owner after commit, announce what the frame
  changed.
- `update_all` skips Ecto's `to_constraints`, so a trigger abort arrives as a raw
  `Exqlite.Error`. The adapter's `refusal/2` names it by the constraint's message; anything else
  re-raises, a transient busy included.
- A guarded write inside a transaction must run in `GuardedWrite.transaction/2`; it raises in a raw
  `Repo.transaction`. A refused write rolls that transaction back, even if the caller carries on,
  so nothing commits around it.
- Callers never publish. A write publishes after its own statement outside a transaction, or after
  the outermost `GuardedWrite.transaction/2` commits inside one.

Each transition emits exactly one broadcast, after commit, never inside the enclosing
transaction.

Direct `Repo` writes are not banned. Creation, deletion, monitor flags, language, counters and
the TMDB/metadata refresh are sanctioned direct writes inside `Catalog` and `Books`. Find the
current write sites by searching for `Repo\.(insert|update|delete|update_all)` across
`lib/cinder/catalog/` rather than recalling them; `catalog.ex` itself only delegates.

Callers hold no `Repo` mutations of their own: `lib/cinder/download/*` (including
`Cinder.Download.BookPoller`), `acquisition.ex` and `lib/cinder/library/*`. The sanctioned
exceptions each own the tables named here and nothing derived:

- `lib/cinder/library/import_stage.ex` owns `import_stages`.
- `lib/cinder/library/sidecar_quarantine.ex` owns `sidecar_quarantines`.
- `lib/cinder/download.ex` writes only its own `download_intents` tables.
- `lib/cinder/download/intent_completion.ex` (`Cinder.Download.IntentCompletion`) deletes
  `download_intents` rows for `Download` and is the one writer of `download_grab_records`, also
  inside `Grabs.create_grab_from_intent/1`'s transaction (#1981).
- `lib/cinder/indexers.ex` (`Cinder.Indexers`) is the one writer of `configured_indexers`.
- `lib/cinder/acquisition/indexer_source/native/` (`Cinder.Acquisition.IndexerSource.Native`'s
  modules) is the one writer of Native's runtime tables: `native_indexer_caps`
  (`Native.IndexerCaps`), `native_indexer_status` (`Native.IndexerStatus`),
  `native_indexer_cookies` (`Native.IndexerCookies`), `native_indexer_clearances`
  (`Native.IndexerClearances`) and `native_indexer_captchas` (`Native.IndexerCaptchas`).
- `lib/cinder/indexers/definitions.ex` (`Cinder.Indexers.Definitions`) is the one writer of the
  `indexer_definition_*` tables.
- `lib/cinder/indexers/definitions/updater.ex` (`Cinder.Indexers.Definitions.Updater`) is the one
  writer of `definitions_update_run`, its runs' outcome.
- `lib/cinder/subtitles/sweep_run.ex` (`Cinder.Subtitles.SweepRun`) is the one writer of
  `subtitle_sweep_run`, the subtitle sweep's last pass, for `Cinder.Subtitles.Sweeper` (#2115).
- `lib/cinder/subtitles/download_rejection.ex` (`Cinder.Subtitles.DownloadRejection`) is the one
  writer of `subtitle_download_rejections`, the downloads that failed the timing check (#2232).
- `lib/cinder/subtitles/coverage_rejection.ex` (`Cinder.Subtitles.CoverageRejection`) is the one
  writer of `subtitle_coverage_rejections`, the ID matches refused for incomplete coverage of a
  shared file (#2236) or a title card naming another episode (#2312).

A new exception is legitimate only when a plan calls it out. When it lands, add it to this list.

The reason: SQLite runs WAL with `busy_timeout: 5_000` (`config/config.exs`; `config/test.exs`
raises it to `10_000`), so a web write racing the poller waits instead of failing with "database
busy". That holds only while writes go through the choke-points.

## The catalog is split by concept

Code outside `lib/cinder/catalog/` reaches most of the catalog through `Cinder.Catalog`, which
only delegates. Some modules it names directly: every movie status write is a `MovieLifecycle`
verb, a caller announcing a change after its own commit uses `Events`' announcements, and
modules with an interface of their own (`Attention`, `AnimeResolver`, `EpisodeNumbering`,
`Genres`, `Grabs.get_grab_file/1`, ...) have no facade name. Inside the catalog, a concept module
calls the modules it needs directly and never the facade.
`test/code_health_test.exs` fences that the facade only delegates and that nothing under
`lib/cinder/catalog/` calls it. A new catalog function goes in the concept that owns it; it gets
a `defdelegate` in the facade only when a caller outside the catalog needs it.

- The kernel is called by every concept and calls none of them: `Cinder.Catalog.Events` (every
  announcement on the `"movies"` and `"series"` topics, and `[:cinder, :transition]`) and
  `Cinder.Catalog.Episodes` (an episode's derived state, its search budget and its guarded
  write).
- The concepts:
  - `MovieLifecycle`: every movie status write.
  - `MovieCatalog`, `SeriesCatalog`: movie and series rows, the series tree and monitoring.
  - `EpisodeSearch`: what the TV sweep and the manual season panel search for.
  - `Grabs`: the TV grab lifecycle, verification holds included.
  - `GrabMetrics`: the guarded download-metrics write of a TV grab and a book grab.
  - `ManualGrab`: a release the operator picked.
  - `BlockedReleases`: the release blocklist.
  - `Profiles`: named profiles and the profile a title points at. Three paths switch a title's
    profile, each in its own transaction: the detail pages' picker (`assign_profile/3`, which
    publishes), request approval (`assign_profile/3` with `publish: false`, published by its
    `Cinder.Requests.Approval` adapter) and series adoption (`assign_in_transaction/3`). A change
    that must follow every switch hooks each path after its commit, as the anime hold does (#791).
    Movie adoption writes the profile in `MovieLifecycle.adopt/3` instead and leaves the movie
    `:available`, where an anime hold does not count and the next search decides it again.
  - `MediaProfiles`: a title's Audio pick, its anime hold and its acquisition context.
  - `TitleDeletion`: deleting and cancelling titles, and their audit.
  - `MetadataRefresh`: TMDB metadata and probed media info.
  - `Discovery`: TMDB reads.
  - `Identity`: aliases and episode coordinates, for any provider.
  - `SeriesIdentitySync`: a series' TMDB identity, fetched before the caller's transaction and
    written inside it. Series creation, `MetadataRefresh` and `SceneNumbering` call it, and it
    calls none of them (`test/code_health/series_identity_sync_calls_test.exs`).
  - `SceneNumbering`: the operator's alternate-season pickers.

The facade stays, and callers keep going through it (the maintainer's decision on #829):

- It is a plain delegate list under the fences above. What it costs is one lookup per name to
  find the owning concept, and one more `defdelegate` per catalog function an outside caller
  needs.
- Retiring it means re-pointing about 1,650 calls in 145 files under `lib/` and `test/` (counted
  on 2026-11-17). That diff conflicts with any open branch that edits a line holding one of those
  calls, and it changes no behaviour.
- It keeps the Phoenix convention of one public name for a context.

## TV search results are deduped per link and indexer

Up to two functions collapse the copies of one release link that a TV search returns. The first
is `merge_query_origins/1` in `Cinder.Acquisition.IndexerSource.Prowlarr`, which runs only when both
of `search_tv/3`'s queries, the TVDB-scoped and the free-text one, succeed, and also merges one
indexer's copies that carry one guid under its first copy's link. The second is
`deduplicate_tv_releases/1` in `Cinder.Acquisition` for a standard series, or `deduplicate/2` in
`Cinder.Acquisition.Anime` for anime. Each builds its own link key and its own merge of a link's
copies, which the comment above it describes, and hands both to `Release.per_indexer_rows/3`, the
one place that picks the rows per link and indexer. A change to a release field that decides
whether a result is picked or skipped, such as a blocklist key or a score input, reads
`per_indexer_rows/3` and each caller's merge, and tests one link that two indexers return through
each caller. On #1515 (PR #1582) the per-indexer block of a refused TV release first missed these
functions, and review found the gaps one function and one merged field at a time: five fix
commits, 33 minutes from the first finding to the clean re-check.

These functions run before `ReleaseJudge`, so a copy they drop never reaches the blocklist match.
`per_indexer_rows/3` drops a copy in two places. The `uniq_by` key,
`{link, indexer_source, indexer_id}`, holds each indexer field that match reads. The `named` set,
`{link, indexer_source}`, holds each of them but the id, and drops a copy with no indexer id when
the set holds its entry. Prowlarr's rows all carry the source `"prowlarr"`, so the source in those
keys changes nothing there. A change that makes the match read another indexer field adds that
field to both, and its tests give two pairs of copies of one link: two that differ only in that
field, and one with no id beside a named copy whose field differs.

On #1645 the match gained the indexer source while the key stayed `{link, indexer_id}` and the
set held only the link: a Prowlarr copy hid a native copy with the same indexer id, an id-less
native copy folded into a named Prowlarr copy, and blocking the Prowlarr one left no candidate.
The release-parser review found it.

## Imports go through the staged import

Every file an import places in a library goes through `Cinder.Library.StagedImport`. The stager
(`Cinder.Library`, `EbookImport`, `AudiobookImport`) places the files. `commit/2` hands the
caller's Catalog or Books write the stage ids, and that write marks them committed inside its own
transaction. The journal then settles each file: a committed one runs its post-commit effects, and
everything else rolls back. Callers never look inside the handle; the one value they read is its
record.

The pollers hold the household import lock (`StagedImport.run/1`) from an import's first placement
until it settles, and `StagedImport.reconcile/0` takes the same lock. `Cinder.Download.Cleaner`
takes it for its ownership check and removals, because an import releases its owner before it
settles. The lock is not re-entrant through `:global` itself, so take it only through `run/1`.
The residual-file Part decision from `/activity` runs without it, since it places one stage
(#783). `StageEngine.stage/5` copies that stage under the stage's destination and operation
locks, which `reconcile/0` takes too, so a reconcile that arrives mid-copy waits for the copy.
The stage's handoff deadline starts only once the copy lands. A stall past that deadline before
the catalog write still lets a reconcile roll the part back, and the write then returns
`{:error, :stale_import_stage}` and records nothing.

## Most library writes go through the rooted helper

For a path inside a library root, `Cinder.Library.Filesystem.Disk` runs these operations in a
bounded subprocess, `priv/rooted_fs_main.py`, whose code is in `priv/rooted_fs.py`: `hold` (the
open descriptor a write goes through), `mkdir`, `mkdir_near`, `rename`, `rename_exclusive`,
`exchange`, `unlink`, `rmdir`, `chmod`, `reconcile_duplicates` and `sync_parent`. Each one opens
the path's directories from the configured root through `open_beneath`, so a symlink swapped into
a directory fails the call instead of redirecting it. `mkdir_p`, `ln`, `cp` and `cp_exclusive`
run in the VM instead, through `Cinder.RawFile` or a raw open, guarded only by the caller's
`PathPolicy` checks. A path outside every root falls back to `Cinder.RawFile` calls, raw opens or
`mv --exchange`.

On a `fuse.mergerfs` mount, the creating operations (`hold` of a new file, `rename_exclusive`,
`mkdir_near`) work on a backing branch, and so does an `exchange` the union refuses. The helper
reads the branch from mergerfs's own `user.mergerfs.*` xattrs (`mergerfs_backing_location_fd`).
A creating operation then proves that the union shows its file under the new name
(`wait_for_unique_path`). When the union shows another branch's container there too,
`rename_exclusive` moves its file back to the source (`move_back_shadowed`). It reports a plain
`EEXIST` once the identity it held before the rename proves the file at the source is still
Cinder's and both directories are synced; otherwise it reports the rename as committed.
`mkdir_near` and the file create keep theirs: the new directory or zero-byte file stays on its
branch, and the caller gets a post-effect `EEXIST`:
`{:error, {:effect_committed, "mkdir_near", _}}` or `{:error, {:effect_committed, "hold", _}}`.
That is accepted because every name they create is one only Cinder writes: a random token, a
`System.unique_integer/1` name, or a deterministic name under the per-video lock
`{{Cinder.Subtitles, video_path}, self()}` (a `Cinder.Subtitles.SidecarTransaction.AtomicFile`
`write/3,4` workspace, its staged file and the fresh tombstone
`.cinder-subtitle-sync-write-tombstone` it renames over a shared staged file (#860), the sync
backup `.<sidecar>.cinder-sync-original`). A
second Cinder call on one name resolves the same branch while the anchor or parent stays put: the
anchor's for `mkdir_near` (`mergerfs_near_relative`), the parent directory's for the file create.
So it collides there instead of on another branch. A `mkdir_near` that loses there fails to rename
its private `.<name>.cinder-create-<hex>` directory onto the name, removes that directory, and
still reports the post-effect `EEXIST` (#996). It removes the directory after any failed rename,
but only while the private name still holds the one it created and the directory is empty.
`Disk.write/2` on a missing file creates the same way; nothing in `lib/` calls it today. A
caller that creates a name another writer may also create (a sidecar's own name, an NFO)
publishes through `rename_exclusive/2`, or first adds an undo that clears its container from the
name, as `move_back_shadowed` does for `rename_exclusive`. A second Cinder instance on the pool is
also such a writer: its `System.unique_integer/1` values and its per-video lock are its own
(#905). The other operations act on the union path, and the mergerfs opens never cross into a
nested mount.

A library root may sit below the mount, as in prod, where the pool is at `/media` and each root is
a folder in it. Take a path's place on a branch from the backing path of its directory or of the
root, as `mergerfs_near_relative` does. Deriving it from the mount point breaks under a bind of a
pool subdirectory. `reconcile_duplicates` derives it so, and it needs the control file, which
sits at the pool root, out of reach through such a bind. So it refuses a mount whose mount root
(mountinfo's root field, which `mergerfs_mount_fields` returns with the mount point) is not `/`,
before it reads the control file or touches a container, and
`Disk.reconcile_duplicate_containers/2` returns
`{:error, {:mergerfs_subdirectory_bind, mount_root}}` (#884).

Tests have no mergerfs. In `test/cinder/library/filesystem/disk_rooted_test.exs`,
`mergerfs_rename_shim!` and `mergerfs_shim!` (reached through `duplicate_tombstones!`) fake the
mount check and the xattrs around the real helper. The `branch:` option of
`mergerfs_rename_shim!` and the `mount_above_root:` option of `duplicate_tombstones!` put the
mount above the library root.

The helper reads mergerfs's config (`branches`, `inodecalc`) from `<mount>/.mergerfs`, which
mergerfs refuses to open for reading. `mergerfs_control_xattr` opens it with `O_PATH` and reads
through `/proc/self/fd/<n>` (#972). The `duplicate_tombstones!` shims in `disk_rooted_test.exs`
and `Cinder.Test.SidecarTransactionCase` splice in `Cinder.Test.MergerfsControl.python/3`, which
refuses the read open the same way. Both take `mount_root:`, the mount root their mount check
reports; any value but `/` also leaves no control file to reach. `mergerfs_rename_shim!` has no
control file, so its reads fail and its `hold` reports no union identity.

## The imported quality has one owner

What a movie or episode recorded about its file lives in its `imported_*` columns, and
`Cinder.Library.ImportedQuality` is the one list of them: a struct with one field per column.
Stagers record what `capture/3` and `for_outcome/4` return, a movie stacked in CD/part files what
`merge_parts/1` returns for its parts, and an arbitrated TV decline what `declined/3` returns.
Writers set the columns only through
`columns/2`, the schemas cast `column_names/2`, and the import and upgrade decisions read a row
through `of/1`; only display code and queries read a single column directly. Movies and episodes
have the same columns. A new column is one field in that module, plus a migration and a `field`
in each schema.

## Operator attention has one owner

Whether an item is in flight, needs attention or waits, which operator actions it offers and which
fix on another page clears it, come from `Cinder.Catalog.Attention.classify/1` (movies, TV grabs,
series on an anime hold) and `Cinder.Books.Attention.classify/2` (book targets). Views render
badges, buttons, fix links and counts from it; they never decide attention or an action from raw
status fields or status sets. Each anime hold reason maps to its phase and fix in one place in
`Attention`. Each operator function refuses an item that does not
offer its action, so a new operator action is one classification entry and its guard.

The exception is a residual-files grab's per-file decisions: they render from
`Grabs.unresolved_grab_files/1`, and `Cinder.Download.TvPoller` claims each file.

## A profile reference has two guards

A new table whose `profile_id` references `media_profiles` needs both halves in the same PR.
[ADR 0004](../adr/0004-seams-the-2026-10-19-architecture-review-judged-sound.md) item 5 says
what each one refuses.

- An arm in the `media_profiles_references_integrity_update` trigger, the guard for a writer
  that bypasses `Catalog`. A new migration drops and recreates the trigger, and its `down`
  restores the previous body, as `20260825094500_add_book_requests.exs` does.
  `Catalog.update_profile/2` refuses the change before the trigger sees it, so test the arm with
  a raw `Repo.query!` update, as `Cinder.Requests.BookRequestTest` "re-kinding a profile a book
  request points at aborts in the DB, not just the app" does.
- A clause in `Cinder.Catalog.Profiles`' private `referenced?/1`.

`book_author_policies.profile_id` has only the second half today: `referenced?/1` covers it, the
trigger has no arm for it.

## The approval gate lives in the data model

`Cinder.Requests` is the only path that creates a `:requested` movie or series row, or a book
target, from a user action, the API included. A non-admin request writes only a `:pending`
`Request` row until an admin approves it or `auto_approve_all` is on. `auto_approve_all` is a
live-read DB setting (`nil` means false) that an admin writes in `/settings`.

The gate sits upstream of row creation because the poller consumes any `:requested` or wanted
row with no further auth check. Once the row exists, the pipeline grabs it.

- Movie creation is a separate insert: `Catalog.add_movie/1`, and
  `Catalog.find_or_create_at_requested/2`, the only one reachable from a user action, gated by
  `Cinder.Requests`.
- Every approval, admin or automatic, runs through one transaction in `Cinder.Requests`
  (`approve_target/3`). Each target kind's part sits in an adapter under
  `Cinder.Requests.Approval.*`, and only `Cinder.Requests` calls it.
- The movie adapter announces creation after commit (`{:movie_created, movie}`) so open `/` views
  update. The Catalog insert never broadcasts mid-transaction.
- `/api/v1` request mutations route through `Cinder.Requests`. API actions never write request
  lifecycle state directly.

## Translation stays in the web layer

The domain (`lib/cinder/`) emits a code or an English msgid, and `CinderWeb` translates it at
render time: `CinderWeb.DomainLabels` for settings and health labels, `CinderWeb.LiveHelpers`
for reasons such as `book_hold_reason/1`. Beyond translation, a domain module references no
`CinderWeb` module at all. `@allowed_refs` in `test/code_health_test.exs` lists each exception
with its reason; the test fails on a reference it does not list, and on an entry nothing uses.

A notifier transport runs outside the caller's process in production and dev: under the default
`:async` dispatch, `Cinder.Notifier.Dispatcher` runs it in a `Task.Supervisor` child, so the
caller's Gettext locale never reaches it. A transport's own test calls it directly, in the test
process, where a locale the test sets does reach it. A transport that translates pins its locale
itself.

## Background work is supervised and bounded

Download polling, import and the book/audiobook pollers run under the supervision tree, not in
the request path. Crash recovery is a feature, and [testing.md](testing.md) "When a test is owed"
keeps a test of each recovery path.

A guard that keeps a worker alive catches a throw and an exit beside a raise, since `rescue` alone
lets both through, and its tests raise, throw and exit. A `Task.async_stream` child that raises,
throws or exits kills a caller that does not trap exits, whatever the caller rescues or catches, so
the child catches its own crash, as `run_check/2`, the stream child of
`Cinder.Indexers.Definitions.check_copies/2`, does. On #1669 a rescue-only guard passed its raise
test, and the Spec review found that a load check that exits skipped the boot fetch.

A poller's per-unit `isolate/2` (`Cinder.Download.PollerSkeleton`) only logs a raise: it counts
no attempt and parks nothing, so a path that raises runs again on every tick. An error path a
download poller reaches returns an error value instead, which that poller's failure handling
ends, holds or counts against its retry budget (for an import failure, the three paths below).

Every call a poller makes has a bound:

- Provider HTTP goes through `Cinder.HTTPPolicy.bounded_request/2`, which enforces a size ceiling
  and a total deadline: 60 s, or the request's own `receive_timeout` when that is longer. A client
  sets one `receive_timeout` and passes no deadline; the function's doc says which budget wins.
  `bounded_request/2` also decodes a body labelled JSON before the caller sees the status; its
  doc says when.
  A configured service URL reaches a request through `HTTPPolicy.without_fragment/1`
  (`test/code_health/service_base_url_fragment_test.exs`).
- A subprocess goes through `Cinder.BoundedCommand.run/4`: a supervised `Port` whose process
  group gets `SIGKILL` on timeout, so a child the command forked stops with it (#876). A
  descendant that leaves the group (`setsid`, `setpgid`) is not reached.
  `Task.shutdown(:brutal_kill)` kills only the Elixir task, so a child that never reads stdin
  (ffprobe, ffmpeg, unrar) keeps running and leaks one process per retry. A condition other than
  time, such as `BookArchive.Rar`'s expanded-size ceiling during `unrar x`, is a `check:` option
  on the same call, not a second receive loop. A port kept open across calls closes through
  `BoundedCommand.kill_and_close/1`, which kills the same way. The exceptions are
  `Cinder.Disk.CommandProbe`, a GenServer that owns its port across messages and kills the same
  way through `BoundedCommand.kill_os_process/1` (#976), the holder process of a
  `Cinder.Indexers.ParserWorker.open/3` worker, which owns its port across a page's rounds and
  runs that port's deadline, memory poll and output cap in its own receive loop (#1903), and
  `Subtitles.Sync.Ffsubsync`, which runs under coreutils `timeout --kill-after`, with `ionice`
  and `nice` between `timeout` and the interpreter (#954).
- A native indexer search (`Cinder.Acquisition.IndexerSource.Native`) searches each indexer it
  can ask in a task of its own, under one deadline for the whole search, and kills the tasks
  still running past it. Its moduledoc gives the deadline, the heap cap and which indexers it
  asks; `Cinder.Acquisition.Indexer.request/3` budgets each request inside. Each request waits
  for its indexer's slot (`Cinder.Acquisition.Indexer.leased/4`, whose `Native.Lease` moduledoc
  gives the spacing and the priority), and a wait that reaches the deadline sends nothing. The
  one retry `Cinder.Acquisition.Indexer.request/3` gives goes out inside the same hold, after
  the longer of `retry_delay_ms` and the indexer's own delay, not the lease's spacing.
- A child `erl` writes to its own stdout from C, so a protocol on a child VM's output reads
  another descriptor, as the `Cinder.Indexers.ParserWorker` moduledoc says. A host `mix release`
  runs nix's ERTS, which writes nothing there, so prove such a protocol in the image. Build and
  boot it as [ci.md](ci.md) "Browser scripts locally" steps 1 to 3 say, then run the call through
  `docker exec <name> /app/bin/cinder rpc`, as CI's step "Parser worker in the release image
  (#1665)" runs `.github/scripts/parser_worker_check.exs`. That check passes when the rpc exits 0
  and prints `PARSER_WORKER_CHECK:ok`. On #1665 (PR #1718) a host release passed and CI's image
  failed.
- Archive extraction carries entry-count and expanded-size ceilings.
- Seven directory walks go through `Cinder.Library.BoundedWalk.run/3`, a supervised task with a
  deadline that answers `{:error, :timeout}`: `Cinder.Library.safe_walk/1`, which every importer
  and the completion content check run (30 s); `Sidecars.files/1` (30 s); each library root's
  walk and identity snapshot in `Adoption.scan/0` (5 min: the walk's 100,000-entry cap at two
  reads of about 1 ms per entry); in `SeasonAdoption.check/2`, which the TV sweep runs before it
  first searches a requested season, each TV root's top-level listing and the walk of the show's
  folders under it, with each file's `source_file/4` check (30 s each, keyed by the TV root);
  and, in `Download.OrphanFolders`, each import root's listing
  (30 s: at most one read per entry with no entry cap, so some 30,000 entries) and each job
  folder's survey, which `clear/3` shares with its `lstat` of the folder (5 min: the survey's
  100,000-entry cap at two reads per entry). The adoption and orphan-folder scans run off the
  poller tick, but with no bound each reload of a page stuck scanning would pin one more dirty
  I/O scheduler thread (#944, #1113). A walk past its deadline is never killed, since its read
  may still hold such a thread. The guard counts it as stuck until it returns. It also counts a
  walk as stuck before its deadline once the walk's caller exits while the walk still runs, as a
  page's scan does when the page is closed or reloaded (#1168). While a walk is stuck, a new walk
  under its root is refused at once, as is any new walk under any root once two are stuck. The
  walks' reads, `Filesystem.Disk.ls/1`, `lstat/1` and `dir?/1`, are raw calls that skip the VM's
  one file server, so a read on a wedged mount blocks only its own process, not
  every `File` call in the app.
- The exception is a single-path read or write, such as `PathPolicy.source_file/4`,
  `destination/3` or a `Cinder.RawFile` call. It skips the file server too (#1114, #1146) but has
  no deadline, so one hung on a wedged mount still holds the poller tick it runs in (#779).
  `Sidecars.sweep_temps/2`, the walk on the import's sidecar copy fallback, stays unbounded
  because of them: `destination/3` reads the same folder with no deadline just before the sweep
  and just after it, so a deadline on the sweep alone frees nothing.

The reason: one unbounded call in a single-tick poller freezes every target sharing that tick,
not just the file or request in flight.

A subprocess that reads or decodes a whole video, in a poller or not, takes its command line from
`Cinder.LowPriority.command/2`. It runs under `nice -n 10` and at the idle I/O class, so
playback and imports get the disk and the CPU first (#862, #954). Its moduledoc lists where the
idle class has no effect.

An import failure in a download poller takes one of three paths, and each poller picks it:

- A fact about the release ends the item at once: a `@permanent_import_errors` entry
  (`MovieLifecycle`, `BookPoller`), a release-policy mismatch, a standard TV grab that imports
  nothing.
- A condition the release did not cause holds it without a strike: a library root under the
  free-space floor (checked before staging; a movie upgrade skips it), a walk timeout, and for
  movies and TV an unset download root or library path.
- Any other error spends the retry budget, whose end parks the item, so a transient error that
  keeps coming back still ends the download. The parks differ per pipeline, and a movie upgrade
  or an unavailable policy probe ends otherwise; the code says how.

The choice sits in `Poller.import_one/1` and `record_import/2` (then
`MovieLifecycle.record_failure/2`), in `TvPoller.import_grab/1`, `import_standard_grab/1`,
`import_grab_content/1`, `import_preflighted_grab/1` and `finalize_standard_staging/3`, and in
`BookPoller.import_one/1` and `handle_import_result/3`. Read them before giving a new error its
path.

A submission failure that drops the grab (`Cinder.Download.GrabFailure.drops?/1`)
reaches `Download.abandon_reserved/2` on each path that submits a reserved intent: the
grab call that reserved it, a grab or `Download.start/1` that finds a stored intent, and
`Download.reconcile_pending_intents/1`'s retry of one, which discards the result. A rule for
such a failure that must hold on every path goes in `abandon_reserved/2`, where the book hold
and the TV block live, not in a poller's grab call. `GrabFailure` sorts the reasons: `drops?/1`
picks those that drop a grab, `refused_release?/1` those on which `abandon_reserved/2` tries
to block a TV release (never for an operator-initiated intent), and `blocks_book_release?/1`
those on which the book hold in `abandon_reserved/2` also tries to block the release title. It
also holds the native provenance check (`check/1`) and the source-switch rule (`guard_fetch/2`)
that answer `:indexer_changed` (#1656). A failure of `add_decrypted_release/3` that `drops?/1`
keeps goes to `Download.retry_submission/3`, which retries it as `GrabFailure.retry_class/1`
sorts it and can drop the intent at the cap. Each path above reaches it there, and a cleanup
intent's removal never does (#1658). The movie park in `MovieLifecycle.record_failure/2` still
sits on the grab call only (#1491). On #1492 the TV block first went into the TV poller's grab
call, which the retry never reaches: about 23 minutes from the review finding to the fix.

The completion content check (`ContentPolicy.vet_completed/4`) holds on a walk timeout too. The
watch answers `:content_check_timeout`, and each poller's `advance/1` keeps the download in
transit without spending any budget, so the next tick checks it again. `:enotdir`, a single-file
download, is checked by its own name, and every other walk error has no opinion. The reason: the
pollers watch a download only until it is recorded as downloaded, so a download recorded while
its walk timed out reaches the importer without the check. A movie fake then parks
`:import_failed` on `:no_video_file` for an operator, where the check blocklists the release,
fences its client job for removal and re-queues the movie (#946). The hold costs two things.
A client that drops the finished job meanwhile answers `:download_not_found`, which spends the
download budget; at its end a movie or TV release is blocklisted and a book target held. And
nothing bounds the hold: the stall reaper reads only a client `:downloading` status, so a mount
that never answers holds the download, as it holds the import.

## The parser worker is not a security boundary

`Cinder.Indexers.ParserWorker` bounds a lexbor crash and the worker's memory, CPU time, output
and run time. It is not a security boundary: `start/3`, and the holder process of `open/3`, run
`env` with the arguments `command_args/1` builds, and none of them changes the user, so the
worker runs as the app's OS user.
Code that a crafted input runs inside the worker, through a lexbor memory bug, has that user's
reach:

- the app VM's environment, and with it the secrets the release reads from its environment,
  `SECRET_KEY_BASE` among them (`config/runtime.exs`). The VM's `/proc/<vm pid>/environ` holds
  it, and so does the `environ` of each program started with that environment. Runs on #1901
  found it, among others, in `erl_child_setup`, which is OTP's port spawner and the worker's own
  parent, and in `epmd` and `inet_gethost`;
- every file the app user can read or write: the database, which the app itself writes, and the
  release, which the image copies in owned by that user, `nobody` (`Dockerfile`). The stored
  secrets in the database are encrypted with a key derived from `SECRET_KEY_BASE`
  ([configuration.md](configuration.md) "Secrets"), so with the environment they are readable
  too.

Cinder accepts this risk (#1715). It covers each input the worker takes: the indexer pages and
the definition selectors that `run/3`, `open/3` and `query/2` are handed, and the selectors
`check_selectors/2` checks.
The reason: the image Cinder ships runs as one unprivileged user (`USER nobody` in the
`Dockerfile`), so the worker cannot switch to a second UID, and user namespaces and Landlock need
a privilege or a kernel feature that the container or the host has to grant. Two confinements
need no grant, and Cinder has neither. A seccomp filter, which a process may install once it sets
`no_new_privs` (seccomp(2)), filters system calls, not paths. A VM marked non-dumpable with
`prctl(PR_SET_DUMPABLE, 0)` closes only its own `/proc/<pid>/environ` to a process of the same
user. An `execve` of an ordinary program makes the process dumpable again. So the VM has to make
that call itself, and the flag reaches no program that holds the VM's environment: one the VM
started before the call never had it, and one started after the call drops it at that `execve`
when its parent had it. `erl_child_setup` stays readable. #1715 and #1901 record the runs.

Revisit the decision once the image or the deploy can grant a sandbox (a second UID, user
namespaces or an active Landlock), or once a memory-safety advisory names lexbor or lazy_html.

Two rules keep the accepted risk from growing:

- No secret goes into the worker's environment or arguments, and none goes into its input unless the
  site's page already holds it. The moduledoc's "The worker" lists what its environment holds, and
  `test/cinder/indexers/parser_worker_bounds_test.exs` asserts it. Before each worker run of a
  Cardigann search or grab, `Cinder.Acquisition.Indexer.Cardigann.Fetch.worker_secret?/3` is true
  for a page and plan that hold a secret value, in any case and in any form the secret check
  encodes, that the page as the site answered does not hold in one of those forms as the setting
  writes it. The search page or the grab then fails as a definition error. A new
  `Cinder.Indexers.ParserWorker.run/3`, `open/3` or `query/2` call takes this check first,
  unless its plan is a constant of Cinder's code that no setting renders and its input is the
  page alone, as in `Cinder.Download.Client.DownloadCheck`'s login sign (#1769).
- A worker serves one HTML document, that page's `.Result` rounds included, and is never reused
  for another document or shared between indexers, as the moduledoc says.
