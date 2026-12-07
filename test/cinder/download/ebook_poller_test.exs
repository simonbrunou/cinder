defmodule Cinder.Download.EbookPollerTest do
  @moduledoc """
  The B4b vertical slice: an approved e-book target with an in-flight grab is tracked to completion,
  validated, published, and shown as available — and the races that could double-grab or
  double-import it are fenced.

  Real filesystem and real `PathPolicy` on purpose: publication is a filesystem effect, and the
  guarantees worth testing (the file lands under the library root, an existing file is never
  overwritten, a rejected payload leaves nothing behind) are only meaningful against real disk.
  """
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Cinder.BoundedWalkHelpers

  alias Cinder.Books
  alias Cinder.Books.{BookFile, BookGrab}
  alias Cinder.Catalog
  alias Cinder.Download.{BookPoller, Intent}
  alias Cinder.Library.BookArchive
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    # The content gate asks the client what files the job will deliver, both in flight and on
    # completion. Default to a clean payload; the blocked-content tests override this stub.
    stub(Cinder.Download.ClientMock, :files, fn _id -> {:ok, ["The Dispossessed.epub"]} end)
    :persistent_term.erase({BookPoller, :audiobookshelf_scan_failed})
    on_exit(fn -> :persistent_term.erase({BookPoller, :audiobookshelf_scan_failed}) end)
    :ok
  end

  @moduletag :tmp_dir

  describe "advance_downloading" do
    # #536: a concurrent re-grab reserving a NEW intent for this same target between commit and
    # this post-import fence must never be hijacked (flipped to :cleanup_pending, its own
    # remote_id discarded) — the same `expect_remote_id` guard `fence_movie_cleanup/2`/
    # `fence_episode_cleanup/3` already apply, now closing the gap `fence_book_cleanup/1` had.
    test "finish/3's post-import fence never hijacks a concurrently reserved intent", ctx do
      %{downloads: downloads, books: books} = real_book_library(ctx.tmp_dir)

      saved = Application.get_env(:cinder, :move_on_import, false)
      Application.put_env(:cinder, :move_on_import, true)
      on_exit(fn -> Application.put_env(:cinder, :move_on_import, saved) end)

      release_dir = Path.join(downloads, "release-nzo-book")
      File.mkdir_p!(release_dir)
      File.write!(Path.join(release_dir, "The Dispossessed.epub"), epub_bytes())

      profile = ebook_profile(books)
      work = work_fixture("The Dispossessed", "Ursula K. Le Guin")
      {:ok, target} = Books.monitor_target(work, :ebook, profile)
      {:ok, _grab} = Books.Grabs.create(target.id, "nzo-book", :usenet, "The Dispossessed EPUB")

      # Simulate the race directly: a concurrent re-grab already reserved a brand-new intent for
      # this same target between the import commit and the post-import fence about to run.
      race_intent =
        %Intent{}
        |> Intent.changeset(%{
          operation_key: Ecto.UUID.generate(),
          kind: :book_target,
          target_id: target.id,
          episode_ids: [],
          protocol: :usenet,
          release: %{"title" => "The Dispossessed"},
          status: :submitted,
          remote_id: "nzo-new"
        })
        |> Repo.insert!()

      stub(Cinder.Download.SabnzbdClientMock, :files, fn _id ->
        {:ok, ["The Dispossessed.epub"]}
      end)

      expect(Cinder.Download.SabnzbdClientMock, :status, fn "nzo-book" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: release_dir}}
      end)

      # `stub`, not `expect`: the race intent itself is also swept by this same tick's normal
      # `reconcile_pending_intents/1` pass (an ordinary, unrelated `:submitted` book_target
      # intent gets reconciled every tick regardless of this bug) and may call `remove/2` for
      # its OWN remote_id too — an `expect` pinned to a call COUNT would then reject the fence's
      # own removal as "called too many times" for reasons having nothing to do with this fix.
      # The old download still gets removed — one-shot, undurable, but not silently dropped.
      parent = self()

      stub(Cinder.Download.SabnzbdClientMock, :remove, fn
        "nzo-book", _opts ->
          send(parent, {:removed, "nzo-book"})
          :ok

        _other_id, _opts ->
          :ok
      end)

      poll!()

      assert_receive {:removed, "nzo-book"}

      target = Repo.reload!(target)
      assert target.status == :available
      assert Repo.all(BookGrab) == []

      # The race-winning intent was never hijacked into carrying the OLD download's id — whether
      # this same tick's own unrelated reconcile-pending-intents sweep has since drained it
      # (a natural, correct outcome for an otherwise-unbacked :submitted intent) or not.
      case Repo.get(Intent, race_intent.id) do
        nil -> :ok
        %Intent{remote_id: remote_id} -> assert remote_id == "nzo-new"
      end

      # No second, corrupted intent was created for the old download either.
      refute Repo.get_by(Intent, kind: :book_target, target_id: target.id, remote_id: "nzo-book")
    end

    # Whether the payload is caught in flight or first seen `:completed` (#731: an e-book is small
    # enough to finish between two ticks) is `Download.Watch`'s rule, pinned in `WatchTest`; this
    # pins what the blocked-content verdict does to a book target.
    test "a payload carrying blocked content is refused", ctx do
      %{target: target} = downloading(ctx, "book.epub")

      # The client reports the job will deliver an executable dressed as the book and nothing that
      # could be the book. Vetting it here, in flight, holds the target on the first tick with the
      # file named and the release blocklisted, rather than after the whole payload has landed.
      stub(Cinder.Download.ClientMock, :files, fn _id ->
        {:ok, ["The Dispossessed.epub.exe", "readme.txt"]}
      end)

      expect(Cinder.Download.ClientMock, :status, fn "remote-1" ->
        {:ok, %{state: :downloading, progress: 0.5, speed: 1_000}}
      end)

      expect(Cinder.Download.ClientMock, :remove, fn "remote-1", _opts -> :ok end)

      poll!()

      target = Repo.reload!(target)
      assert target.status == :held
      # The verdict's detail names the offending file. `ContentPolicy.detail/1` sanitizes it for
      # exactly this surface, and without it an operator is told "blocked_content" about a payload
      # they cannot inspect — the grab that carried the download id is deleted by the same hold.
      assert target.hold_reason ==
               "blocked_content: download contains The Dispossessed.epub.exe"

      # Deterministic, so not worth an unattended re-look, and never re-picked.
      refute target.hold_transient
      assert Books.blocked_release_titles(target.id) == ["The Dispossessed EPUB"]
      assert Repo.all(BookFile) == []
      assert Repo.all(BookGrab) == []
    end

    # PR #411 review: `hold_orphaned_target/2`'s catch-all clause for a vanished target was
    # accidentally deleted alongside the dead `remove_from_client/1` it sat next to, so
    # `fail_download/2` raised `FunctionClauseError` for a `nil` `book_target` instead of the
    # no-op it used to be — aborting BEFORE `fence_book_cleanup/1` ever ran and re-opening the
    # exact leaked-remote-job bug this PR closes, just via a different trigger.
    #
    # `grab.book_target` is `nil` only when the target row is gone by the time
    # `Books.Grabs.list_downloading/0`'s SEPARATE follow-up preload query runs (it is not a
    # same-statement join) — reachable in production via a concurrent target deletion landing in
    # that gap. `book_grabs.book_target_id` cascades on delete
    # (`references(:book_targets, on_delete: :delete_all)`), so under the Sandbox's single
    # wrapping transaction (`foreign_keys: :on` is pinned for every env, and toggling the pragma
    # mid-transaction is a documented SQLite no-op) a plain delete of the target takes the grab
    # with it — there is no way to leave the grab behind sandboxed.
    #
    # A Sandbox-safe alternative was ruled out, not skipped: `hold_orphaned_target/2` and
    # `fail_download/2` are `defp` — Elixir does not export private functions, so no test can call
    # them directly — and `advance_downloading/0`'s only route to them is its own internal
    # `Books.Grabs.list_downloading/0` call, which cannot be stubbed (it is a plain context
    # function, not a Mox-mocked behaviour, deliberately per AGENTS.md) or fed a pre-built struct.
    # The OTHER half of this regression — that the durable record still gets fenced regardless of
    # `book_target` — needs no real connection (`Download.fence_book_cleanup/1` never reads
    # `book_target` at all); this test's job is narrowed to the one claim that genuinely needs a
    # real connection: the dispatch doesn't raise.
    #
    # `@tag :unboxed` (`Cinder.DataCase.setup_sandbox/1`) checks out a REAL, non-sandboxed
    # connection whose writes are actual commits, visible to any other test reading the same
    # tables — unlike every other (Sandboxed, rolled-back) test in this suite. What makes that
    # safe here, and the INVARIANT a future reader must preserve before touching any of it:
    #
    #   `async: false` on THIS module is load-bearing, not incidental. ExUnit runs every
    #   `async: true` module to full completion, concurrently among themselves, BEFORE starting
    #   ANY `async: false` module — which then run one at a time, serially, with no overlap with
    #   each other or with the (already-finished) `async: true` phase. Because this module is
    #   `async: false`, this test's real, committed rows can never be visible while an
    #   `async: true` test (e.g. anything asserting a global `Repo.aggregate(Work/BookGrab/
    #   BookTarget/.., :count)`) is running — that phase is already over by the time this one
    #   starts. Flip this module to `async: true` for speed and that guarantee is gone: this
    #   test's rows would then be a real, live commit visible to whichever `async: true` tests
    #   happen to be running at the same moment, on a shared on-disk SQLite file.
    #
    #   `config/test.exs`'s `pool_size: 1` for `Cinder.Repo` is a second, independent guard — one
    #   physical connection for the whole suite serializes every write regardless of process
    #   count — but do not rely on it alone; it says nothing about which ROWS are visible to a
    #   concurrently-scheduled reader, only that writes cannot literally collide mid-statement.
    #
    #   Cleanup runs in a `try/after` INSIDE this test's own process, not `on_exit/1` — `on_exit/1`
    #   runs in a separate `ExUnit.OnExitHandler` process, and by the time it fires this
    #   connection's owner (the test process) has already exited, so its queries silently no-op
    #   with a `DBConnection.OwnershipError` (verified empirically). `try/after` was checked
    #   reliable on both the pass and the forced-failure path. A unique download id (not the
    #   file's shared `"remote-1"` default) avoids colliding with concurrently-scheduled tests
    #   before that cleanup runs.
    @tag :unboxed
    test "a target that vanished out from under its grab does not raise, and still fences a durable cleanup record",
         ctx do
      # Unique id, not the file's shared "remote-1" default — see the invariant comment above.
      remote_id = "remote-vanished-target-#{System.unique_integer([:positive])}"
      %{grab: grab, target: target, work: work} = downloading(ctx, "book.epub", remote_id)
      profile_id = target.profile_id

      # try/after, not on_exit/1 — see the invariant comment above.
      try do
        Repo.query!("PRAGMA foreign_keys = OFF")
        Repo.delete_all(from t in Cinder.Books.BookTarget, where: t.id == ^target.id)
        Repo.query!("PRAGMA foreign_keys = ON")

        # Sanity check the fixture actually reproduces the race's end state before exercising it
        # (scoped to our own id — an unboxed connection sees every real row, not just ours).
        assert %BookGrab{book_target: nil} =
                 Enum.find(Books.Grabs.list_downloading(), &(&1.id == grab.id))

        stub(Cinder.Download.ClientMock, :files, fn _id ->
          {:ok, ["setup.exe", "readme.txt"]}
        end)

        expect(Cinder.Download.ClientMock, :status, fn ^remote_id ->
          {:ok, %{state: :downloading, progress: 0.5, speed: 1_000}}
        end)

        expect(Cinder.Download.ClientMock, :remove, fn ^remote_id, _opts -> {:error, :timeout} end)

        # `poll!()` starts BookPoller via `start_supervised!`, a SEPARATE process. Shared Sandbox
        # mode (`Cinder.DataCase.setup_sandbox/1`'s `shared: true` for `async: false` tests) is
        # what lets every other test's `poll!()` call skip this — `sandbox: false` here checks out
        # a raw connection tied ONLY to this process, so the GenServer needs explicit `allow/3`.
        pid = start_supervised!({BookPoller, interval: 60_000})
        Sandbox.allow(Repo, self(), pid)
        log = capture_log(fn -> assert :ok = BookPoller.poll() end)
        stop_supervised!(BookPoller)

        # `isolate/2` would have swallowed a raise and logged "skipped" — its absence is direct
        # proof `fail_download/2` ran to completion rather than aborting mid-way.
        refute log =~ "skipped"

        refute Repo.get(BookGrab, grab.id)

        intent = Repo.get_by!(Intent, kind: :book_target, target_id: target.id)
        assert intent.status == :cleanup_pending
        assert intent.remote_id == remote_id
        assert intent.protocol == :torrent
      after
        # `work_fixture/2` (via `downloading/2`) also creates a `book_authors` row and a
        # `book_credits` link — neither owned by the work, so deleting the work alone would not
        # cascade them away. Capture the author before the work (and its credit) are gone.
        author_ids =
          Repo.all(
            from c in Cinder.Books.Credit, where: c.work_id == ^work.id, select: c.author_id
          )

        Repo.delete_all(from g in BookGrab, where: g.id == ^grab.id)
        Repo.delete_all(from t in Cinder.Books.BookTarget, where: t.id == ^target.id)

        Repo.delete_all(
          from i in Intent, where: i.kind == :book_target and i.target_id == ^target.id
        )

        Repo.delete_all(from w in Books.Work, where: w.id == ^work.id)
        Repo.delete_all(from a in Cinder.Books.Author, where: a.id in ^author_ids)
        if profile_id, do: Repo.delete_all(from p in Catalog.Profile, where: p.id == ^profile_id)
      end
    end

    # Same race, exercised through `fail_download/2`'s call site: the dead download's own grab
    # must still be cleaned up (via the one-shot fallback), just without touching the race
    # winner's intent.
    test "a dead download's fence never hijacks a concurrently reserved intent", ctx do
      %{grab: grab, target: target} = downloading(ctx, "book.epub", "remote-old")

      race_intent =
        %Intent{}
        |> Intent.changeset(%{
          operation_key: Ecto.UUID.generate(),
          kind: :book_target,
          target_id: target.id,
          episode_ids: [],
          protocol: :usenet,
          release: %{"title" => "The Dispossessed"},
          status: :submitted,
          remote_id: "remote-new"
        })
        |> Repo.insert!()

      stub(Cinder.Download.ClientMock, :status, fn "remote-old" -> {:error, :not_found} end)

      # `stub`, not `expect`: the race intent itself is also swept by this same tick's normal
      # `reconcile_pending_intents/1` pass and may call `remove/2` for its OWN remote_id too —
      # see the identical note on the `finish/3` mismatch test above.
      parent = self()

      stub(Cinder.Download.ClientMock, :remove, fn
        "remote-old", _opts ->
          send(parent, {:removed, "remote-old"})
          :ok

        _other_id, _opts ->
          :ok
      end)

      capture_log(fn -> for _tick <- 1..10, do: poll!() end)

      assert_receive {:removed, "remote-old"}

      target = Repo.reload!(target)
      assert target.status == :held
      refute Repo.get(BookGrab, grab.id)

      # The race-winning intent was never hijacked into carrying the dead download's id — whether
      # this same tick's own unrelated reconcile-pending-intents sweep has since drained it or not.
      case Repo.get(Intent, race_intent.id) do
        nil -> :ok
        %Intent{remote_id: remote_id} -> assert remote_id == "remote-new"
      end
    end

    test "a transient status error leaves the grab alone to retry", ctx do
      %{grab: grab, target: target} = downloading(ctx, "book.epub")

      expect(Cinder.Download.ClientMock, :status, fn "remote-1" -> {:error, :timeout} end)

      capture_log(fn -> poll!() end)

      # No park, no import: an unreachable client is not evidence about the download.
      assert Repo.reload!(target).status == :monitored
      assert Repo.get(BookGrab, grab.id)
    end
  end

  describe "validation refusals" do
    test "a zipped release is extracted and published, end to end", ctx do
      %{target: target, release_dir: release_dir, books: books} =
        downloading(ctx, "book.epub")

      File.rm!(Path.join(release_dir, "book.epub"))

      :zip.create(String.to_charlist(Path.join(release_dir, "release.zip")), [
        {~c"The Dispossessed.epub", epub_bytes()}
      ])

      complete_download(release_dir)
      poll!()

      target = Repo.reload!(target)
      assert target.status == :available

      file = Repo.get_by!(BookFile, book_target_id: target.id)

      expected =
        Path.join([books, "Ursula K. Le Guin", "The Dispossessed", "The Dispossessed.epub"])

      assert file.path == expected
      assert file.format == :epub
      assert File.read!(expected) == epub_bytes()
    end

    test "import holds (no attempt bump, no park) when the books root is nearly full", ctx do
      %{grab: grab, target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      # A full disk is fixable and the download is already sitting there, so this must NOT burn the
      # import budget: ten ticks of it would park the target `:held` and turn "free some space"
      # into "notice the hold and re-grab". Both video pollers gate their import the same way.
      complete_download(release_dir)
      set_disk_stub!({:ok, %{free_bytes: 500_000_000, total_bytes: 100_000_000_000}})

      log = capture_log(fn -> poll!() end)

      assert log =~ "nearly full"
      assert Repo.reload!(target).status == :monitored

      grab = Repo.reload!(grab)
      assert grab.import_attempts == 0
      assert grab.content_path == release_dir

      assert Repo.all(BookFile) == []
      assert File.ls!(books) == []
    end

    # One attempt short of the hold, so an attempt here would hold the target and delete the grab:
    # a wedged mount says nothing about the release (#779). The download is recorded before the
    # wedge: a completion tick under a wedged mount holds before it records anything (#946).
    test "import holds (no attempt bump, no park) while a wedged mount keeps the walk stuck",
         ctx do
      %{grab: grab, target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      {:ok, grab} = Books.Grabs.mark_downloaded(grab, release_dir)
      grab |> Ecto.Changeset.change(import_attempts: 9) |> Repo.update!()
      wedge_walks_under(Path.dirname(release_dir))

      assert capture_log(fn -> poll!() end) =~ "did not answer in time"

      assert Repo.reload!(target).status == :monitored
      assert Repo.reload!(grab).import_attempts == 9
      assert Repo.all(BookFile) == []
      assert File.ls!(books) == []
    end

    # The disk check of a completed download can time out on a wedged mount. Recording the grab
    # as downloaded then would import it unchecked, so it holds without spending the download
    # budget, and the first tick whose walk runs checks it (#946). One attempt short of the hold,
    # so a spent attempt would hold the target.
    test "a completed download whose content check walk is stuck holds without an attempt",
         ctx do
      %{grab: grab, target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      walk = wedge_walks_under(Path.dirname(release_dir))
      grab |> Ecto.Changeset.change(import_attempts: 9) |> Repo.update!()

      stub(Cinder.Download.ClientMock, :status, fn "remote-1" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: release_dir}}
      end)

      for _tick <- 1..2 do
        assert capture_log(fn -> poll!() end) =~ "did not answer the content check"
      end

      grab = Repo.reload!(grab)
      assert grab.content_path == nil
      assert grab.import_attempts == 9
      assert Repo.reload!(target).status == :monitored
      assert Repo.all(BookFile) == []
      assert File.ls!(books) == []

      release_walk(walk)
      capture_log(fn -> poll!() end)

      assert Repo.reload!(target).status == :available
    end

    # #973: the refused removal raised `WithClauseError`, which `isolate/2` logged without
    # touching the grab, so the target retried forever and never held. The attempt count is the
    # proof the import result was handled: a missing log line would also fit the swallowed raise.
    test "a leftover scratch directory that cannot be removed spends the budget, then holds",
         ctx do
      %{grab: grab, target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "book.epub")

      File.rm!(Path.join(release_dir, "book.epub"))

      :zip.create(String.to_charlist(Path.join(release_dir, "release.zip")), [
        {~c"The Dispossessed.epub", epub_bytes()}
      ])

      File.mkdir_p!(Path.join(release_dir, BookArchive.scratch_dir_name()))
      refuse_scratch_removal()

      complete_download(release_dir)
      capture_log(fn -> poll!() end)

      assert_received {:scratch_removal_refused, _path}
      assert Repo.reload!(target).status == :monitored
      assert Repo.reload!(grab).import_attempts == 1

      grab |> Repo.reload!() |> Ecto.Changeset.change(import_attempts: 9) |> Repo.update!()
      capture_log(fn -> poll!() end)

      assert_received {:scratch_removal_refused, _path}
      target = Repo.reload!(target)
      assert target.status == :held
      assert target.hold_reason =~ "eacces"
      refute Repo.get(BookGrab, grab.id)
      assert Repo.all(BookFile) == []
      assert File.ls!(books) == []
    end
  end

  describe "idempotency" do
    test "an existing file at the destination is kept, never overwritten", ctx do
      %{target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      dest_dir = Path.join([books, "Ursula K. Le Guin", "The Dispossessed"])
      File.mkdir_p!(dest_dir)
      dest = Path.join(dest_dir, "The Dispossessed.epub")
      File.write!(dest, epub_bytes() <> "operator")

      complete_download(release_dir)

      poll!()

      # Automatic upgrades and conversion are parked for the first release: the existing bytes win.
      assert File.read!(dest) == epub_bytes() <> "operator"
      assert Repo.reload!(target).status == :available

      file = Repo.get_by!(BookFile, book_target_id: target.id)
      assert file.path == dest

      # The recorded size describes the file that is ACTUALLY at the destination, not the source
      # that was refused. Recording the source's size here would have the catalog claim a size
      # the published file does not have.
      assert file.size == byte_size(epub_bytes() <> "operator")
    end

    test "a directory at the destination is refused, not recorded as a book", ctx do
      %{target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      # Something already occupies the exact destination path, but it is a DIRECTORY. Adopting it
      # would publish an `:available` target whose file row points at something the consumer
      # cannot read.
      dest_dir = Path.join([books, "Ursula K. Le Guin", "The Dispossessed"])
      File.mkdir_p!(Path.join(dest_dir, "The Dispossessed.epub"))

      complete_download(release_dir)
      poll!()

      assert Repo.all(BookFile) == []
      assert File.dir?(Path.join(dest_dir, "The Dispossessed.epub"))
      assert Repo.reload!(target).status == :monitored

      # Ten more ticks: the attempt budget runs out and the target must HOLD with a readable
      # reason. Regression — the refusal reason is a TUPLE, and formatting it with `to_string/1`
      # raised `Protocol.UndefinedError` inside the hold. `isolate/2` swallowed that raise, so the
      # grab neither held nor cleared and every later tick re-raised forever. A single-tick
      # assertion cannot see this: an isolated raise leaves exactly the same state as a refusal.
      #
      # `stub`, not `expect`: once the hold lands the grab is deleted, so the remaining ticks find
      # no work and never reach the client. Counting calls would assert the loop's shape rather
      # than its outcome.
      stub(Cinder.Download.ClientMock, :status, fn "remote-1" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: release_dir}}
      end)

      for _tick <- 1..10, do: poll!()

      target = Repo.reload!(target)
      assert target.status == :held
      assert target.hold_reason =~ "unexpected_destination_type"
      assert Repo.all(BookGrab) == []
    end

    test "a path another target already claims is refused without destroying the file", ctx do
      # Two distinct works whose author/title fold to the SAME destination path. The second
      # import must lose the `book_files.path` unique index and roll its stage back — and that
      # rollback must not delete the first target's published file.
      %{target: first, books: books, release_dir: first_dir} =
        downloading(ctx, "The Dispossessed.epub")

      complete_download(first_dir)
      poll!()

      dest =
        Path.join([books, "Ursula K. Le Guin", "The Dispossessed", "The Dispossessed.epub"])

      assert File.read!(dest) == epub_bytes()
      assert Repo.reload!(first).status == :available

      # A second target for an identically-named work by the same author.
      %{target: second, release_dir: second_dir} =
        downloading(ctx, "The Dispossessed.epub", "remote-2")

      File.write!(Path.join(second_dir, "The Dispossessed.epub"), epub_bytes())
      complete_download(second_dir, "remote-2")
      poll!()

      # The first target's file is untouched, and still the only row for that path.
      assert File.read!(dest) == epub_bytes()
      assert [%BookFile{book_target_id: owner}] = Repo.all(BookFile)
      assert owner == first.id

      # The second target parked visibly rather than silently reporting success.
      second = Repo.reload!(second)
      assert second.status == :held
      assert second.hold_reason == "book_file_exists"
    end
  end

  describe "\"Find a better match\": replace" do
    # The replay-safety property, driven end-to-end through the real poller/filesystem: a naive
    # unconditional delete-then-insert on every replace-flagged import would delete the target's
    # CURRENT, correct file on a crash-and-retry, since by the replay it is the only row present.
    test "replaying an already-committed replace import is a true no-op — nothing unlinked from disk",
         ctx do
      %{target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      complete_download(release_dir)
      poll!()

      new_release_dir = Path.join(ctx.tmp_dir, "downloads/release-remote-2")
      File.mkdir_p!(new_release_dir)

      File.write!(
        Path.join(new_release_dir, "The Dispossessed (Retail).epub"),
        epub_bytes() <> "better"
      )

      {:ok, replace_grab} =
        Books.Grabs.create(target.id, "remote-2", :torrent, "The Dispossessed Retail EPUB",
          replace: true
        )

      complete_download(new_release_dir, "remote-2")
      poll!()

      new_dest =
        Path.join([
          books,
          "Ursula K. Le Guin",
          "The Dispossessed",
          "The Dispossessed (Retail).epub"
        ])

      assert [%BookFile{id: file_id, path: ^new_dest}] = Repo.all(BookFile)

      # Simulate the crash: the same remote download is re-grabbed (a fresh grab row, since the
      # first was already deleted post-commit) with the SAME content, exactly as a replayed
      # import tick would re-derive it.
      {:ok, _replayed} =
        Books.Grabs.create(
          target.id,
          replace_grab.download_id,
          :torrent,
          replace_grab.release_title,
          replace: true
        )

      complete_download(new_release_dir, "remote-2")
      poll!()

      assert [%BookFile{id: ^file_id, path: ^new_dest}] = Repo.all(BookFile)
      assert File.exists?(new_dest)
      assert File.read!(new_dest) == epub_bytes() <> "better"
    end

    test "replaying a same-filename replace is a true no-op — row and file stay on the replaced bytes",
         ctx do
      %{target: target, books: books, release_dir: release_dir} =
        downloading(ctx, "The Dispossessed.epub")

      complete_download(release_dir)
      poll!()

      dest =
        Path.join([books, "Ursula K. Le Guin", "The Dispossessed", "The Dispossessed.epub"])

      new_bytes = epub_bytes() <> "a genuinely different replacement payload"
      new_release_dir = Path.join(ctx.tmp_dir, "downloads/release-remote-2")
      File.mkdir_p!(new_release_dir)
      File.write!(Path.join(new_release_dir, "The Dispossessed.epub"), new_bytes)

      {:ok, replace_grab} =
        Books.Grabs.create(target.id, "remote-2", :torrent, "The Dispossessed EPUB Retail",
          replace: true
        )

      complete_download(new_release_dir, "remote-2")
      poll!()

      assert [%BookFile{id: file_id, size: replaced_size}] = Repo.all(BookFile)
      assert File.read!(dest) == new_bytes

      # Simulate the crash-and-retry: the same remote download is re-grabbed (a fresh grab row,
      # since the first was already deleted post-commit) with the same content, exactly as a
      # replayed import tick would re-derive it.
      {:ok, _replayed} =
        Books.Grabs.create(
          target.id,
          replace_grab.download_id,
          :torrent,
          replace_grab.release_title,
          replace: true
        )

      complete_download(new_release_dir, "remote-2")
      poll!()

      assert [%BookFile{id: ^file_id, path: ^dest, size: ^replaced_size}] = Repo.all(BookFile)
      assert File.read!(dest) == new_bytes
      assert Repo.all(BookGrab) == []
    end
  end

  # Drives the free-disk prober (`Cinder.Test.StubDisk`) for a test's duration; restored on exit.
  defp set_disk_stub!(result) do
    saved = Application.get_env(:cinder, :disk_stats_stub)
    Application.put_env(:cinder, :disk_stats_stub, result)

    on_exit(fn ->
      if is_nil(saved),
        do: Application.delete_env(:cinder, :disk_stats_stub),
        else: Application.put_env(:cinder, :disk_stats_stub, saved)
    end)
  end

  # --- fixtures ---

  defp poll! do
    start_supervised!({BookPoller, interval: 60_000})
    assert :ok = BookPoller.poll()
    stop_supervised!(BookPoller)
  end

  # Refuses the removal of every book-archive scratch directory with `eacces`, the way
  # `File.rm_rf/1` reports it, and tells the test process it fired. Every other call reaches the
  # real disk. Call it after `downloading/2`, whose library setup selects `Disk` itself.
  defp refuse_scratch_removal do
    parent = self()
    Cinder.ConfigCase.put_env(:filesystem, Cinder.Library.FilesystemMock)
    stub_with(Cinder.Library.FilesystemMock, Disk)

    stub(Cinder.Library.FilesystemMock, :rm_rf, fn path ->
      if Path.basename(path) == BookArchive.scratch_dir_name() do
        send(parent, {:scratch_removal_refused, path})
        {:error, :eacces, path}
      else
        Disk.rm_rf(path)
      end
    end)
  end

  defp complete_download(release_dir, remote_id \\ "remote-1") do
    expect(Cinder.Download.ClientMock, :status, fn ^remote_id ->
      {:ok, %{state: :completed, progress: 1.0, content_path: release_dir}}
    end)
  end

  defp downloading(ctx, filename, remote_id \\ "remote-1")

  defp downloading(%{tmp_dir: tmp} = ctx, filename, "remote-1") do
    build_target(real_book_library(tmp), ctx, filename, "remote-1")
  end

  # A second target in an ALREADY-configured library: `real_book_library/1` rewrites the app env
  # and registers its own `on_exit`, so calling it twice in one test would stack restores. The
  # roots are re-derived from the same tmp_dir, and the existing profile is reused — a library
  # path is unique across profiles, and two targets sharing one root is the case under test.
  defp downloading(%{tmp_dir: tmp} = ctx, filename, remote_id) do
    roots = %{downloads: Path.join(tmp, "downloads"), books: Path.join(tmp, "books")}
    build_target(roots, ctx, filename, remote_id)
  end

  defp build_target(%{downloads: downloads, books: books}, _ctx, filename, remote_id) do
    release_dir = Path.join(downloads, "release-#{remote_id}")
    File.mkdir_p!(release_dir)
    File.write!(Path.join(release_dir, filename), epub_bytes())

    profile = ebook_profile(books)

    work = work_fixture("The Dispossessed", "Ursula K. Le Guin")
    {:ok, target} = Books.monitor_target(work, :ebook, profile)
    {:ok, grab} = Books.Grabs.create(target.id, remote_id, :torrent, "The Dispossessed EPUB")

    %{
      grab: grab,
      target: target,
      work: work,
      books: books,
      downloads: downloads,
      release_dir: release_dir
    }
  end

  # One `:ebook` profile per library root: `media_profiles.library_path` is unique, so a second
  # target in the same test reuses the first profile rather than creating a colliding one.
  defp ebook_profile(books) do
    case Enum.find(Catalog.list_profiles(:ebook), &(&1.library_path == books)) do
      %Catalog.Profile{} = existing ->
        existing

      nil ->
        {:ok, profile} =
          Catalog.create_profile(%{
            name: "Ebooks #{System.unique_integer([:positive])}",
            kind: :ebook,
            handling: :standard,
            library_path: books
          })

        profile
    end
  end

  # A conforming EPUB OCF container prefix — what `EbookSources`' signature check requires: a
  # 30-byte stored-entry local file header, then the mandatory `mimetype` entry and its content.
  defp epub_bytes do
    <<"PK", 3, 4, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 20, 0, 0, 0, 8, 0, 0,
      0>> <> "mimetype" <> "application/epub+zip"
  end

  defp real_book_library(tmp) do
    downloads = Path.join(tmp, "downloads")
    books = Path.join(tmp, "books")
    File.mkdir_p!(downloads)
    File.mkdir_p!(books)

    keys = [
      :filesystem,
      :path_policy,
      :import_roots,
      :explicit_import_roots,
      :books_library_path,
      :move_on_import
    ]

    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    Application.put_env(:cinder, :filesystem, Cinder.Library.Filesystem.Disk)
    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :import_roots, [downloads])
    Application.put_env(:cinder, :explicit_import_roots, [downloads])
    Application.put_env(:cinder, :books_library_path, books)
    Application.put_env(:cinder, :move_on_import, false)

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    %{downloads: downloads, books: books}
  end

  defp work_fixture(title, author_name) do
    id = Integer.to_string(System.unique_integer([:positive]))

    {:ok, work} =
      Books.upsert_work(%{
        title: title,
        identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
      })

    {:ok, author} =
      Books.upsert_author(%{
        name: author_name,
        identifier: %{provider: "openlibrary", kind: "author", foreign_id: "a#{id}"}
      })

    {:ok, _credit} = Books.put_credit(work, %{author_id: author.id, role: "author", position: 0})

    Books.get_work(work.id)
  end
end
