defmodule Cinder.Download.PollerTest do
  @moduledoc """
  The movie poller's own job: mapping each `Cinder.Download.Watch` verdict, each
  `Cinder.Library.stage_movie/2` result and each `Cinder.Download.start/1` result onto the right
  `Cinder.Catalog.MovieLifecycle` verb, the holds it decides itself, and recovery.

  What a verb then does to the movie is pinned in `MovieLifecycleTest`, the verdicts in
  `WatchTest`, the staging in `StagedImportTest` and `LibraryTest`, and the search in
  `DownloadTest` and `AnimeMovieSearchTest`.
  """
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  # The poller logs warnings/errors on the import failure paths exercised below;
  # capture them so test output stays pristine (they print on failure).
  @moduletag :capture_log

  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, Movie, MovieLifecycle}
  alias Cinder.Download.{Intent, Poller, TvPoller}
  alias Cinder.Library.ImportStage
  alias Cinder.Repo

  import Cinder.BoundedWalkHelpers
  import Cinder.CatalogFixtures
  import Cinder.ConfigCase
  import Cinder.LibraryStubs
  import Cinder.PollerHelpers

  # The poller runs in its own process (and a fresh pid after a crash), so the
  # mock must be global. Shared Sandbox (async: false) lets those processes use
  # the test-owned DB connection.
  setup :set_mox_global

  # An `expect` the poller never reaches fails the test. An extra call still raises inside the
  # poller's `isolate/2`, which only logs it, so a test that must rule a call out spies on it
  # with `send` and `refute_received`.
  setup :verify_on_exit!

  # A poll stamps last-run into process-global :persistent_term (PollerSkeleton's `status/0`,
  # read by /healthz); erase it so a recorded run can't bleed into another test/suite.
  setup do
    on_exit(fn ->
      :persistent_term.erase({Poller, :last_run})
      :persistent_term.erase({TvPoller, :last_run})
    end)

    stub_clean_content()
  end

  defp downloading_movie(tmdb_id, download_id, extra \\ []) do
    movie_fixture(
      Enum.into(extra, %{
        tmdb_id: tmdb_id,
        title: "M",
        status: :downloading,
        download_id: download_id
      })
    )
  end

  defp downloaded_movie(tmdb_id, file_path) do
    movie_fixture(%{
      tmdb_id: tmdb_id,
      title: "Inception",
      year: 2010,
      status: :downloaded,
      file_path: file_path
    })
  end

  # One strike short of its failure budget. A test asserting that the poller takes no strike
  # starts here, so a verdict that leaked into `MovieLifecycle.record_failure/2` would park it
  # (or revert it, for an upgrade).
  defp last_strike(movie) do
    {:ok, movie} = seed_movie_state(movie, %{import_attempts: 9})
    movie
  end

  # The anime hold each `{:movie_updated, _}` received so far carried for `id`, in order, with
  # repeats collapsed: every change of the marker an open view saw.
  defp announced_holds(id) do
    fn ->
      receive do
        {:movie_updated, %Movie{id: ^id} = movie} -> {:ok, movie.anime_hold_reason}
      after
        0 -> :done
      end
    end
    |> Stream.repeatedly()
    |> Enum.take_while(&(&1 != :done))
    |> Enum.map(fn {:ok, reason} -> reason end)
    |> Enum.dedup()
  end

  # Drives the free-disk prober (Cinder.Test.StubDisk) for a test's duration: `result` is a
  # `{:ok, stats}` / `{:error, reason}` tuple returned for every path.
  defp set_disk_stub!(result), do: put_env(:disk_stats_stub, result)

  describe "download watch verdicts:" do
    # A slow or restarting client is no evidence about the download.
    test "a client that cannot answer costs no strike" do
      movie = last_strike(downloading_movie(7, "hash-7"))

      {:ok, movie} =
        MovieLifecycle.track(movie, %{download_progress: 0.42, download_speed: 1_000})

      start_supervised!({Poller, interval: 60_000})
      stub(Cinder.Download.ClientMock, :status, fn "hash-7" -> {:error, :timeout} end)

      assert :ok = Poller.poll()

      # The cleared speed shows the tick reached the watch.
      assert %Movie{status: :downloading, import_attempts: 9, download_speed: nil} =
               Repo.get!(Movie, movie.id)
    end

    # The disk check of a completed download can time out on a wedged mount. Marking the movie
    # downloaded then would import it unchecked, so it holds without a strike, and the first tick
    # whose walk runs checks it (#946). One strike short of the budget, so a leaked strike parks.
    test "a completed download whose content check walk is stuck holds without a strike" do
      put_env(:import_roots, ["/downloads"])
      walk = wedge_walks_under("/downloads")

      movie =
        last_strike(downloading_movie(91, "hash-wedged", release_title: "Movie.2024.1080p-FAKE"))

      stub(Cinder.Download.ClientMock, :status, fn "hash-wedged" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: "/downloads/Movie"}}
      end)

      stub(Cinder.Download.ClientMock, :remove, fn "hash-wedged", _opts -> :ok end)
      start_supervised!({Poller, interval: 60_000})

      log = capture_log(fn -> assert :ok = Poller.poll() end)
      assert :ok = Poller.poll()

      assert %Movie{status: :downloading, import_attempts: 9, content_path: nil} =
               Repo.get!(Movie, movie.id)

      assert Repo.all(BlockedRelease) == []
      assert log =~ "did not answer the content check"

      release_walk(walk)
      stub(Cinder.Library.FilesystemMock, :dir?, &(&1 == "/downloads/Movie"))

      stub(Cinder.Library.FilesystemMock, :find_files, fn "/downloads/Movie" ->
        {:ok, [{"/downloads/Movie/Movie.mkv.lnk", 1_024}, {"/downloads/Movie/readme.txt", 64}]}
      end)

      assert :ok = Poller.poll()

      assert %Movie{status: :requested, download_id: nil} = Repo.get!(Movie, movie.id)

      assert [%{release_title: "Movie.2024.1080p-FAKE", reason: "blocked_content"}] =
               Repo.all(BlockedRelease)
    end

    # The same hold for an upgrade, which `advance/1` watches too: a leaked strike at the end of
    # its budget would revert it to :available and drop the replacement (#946).
    test "a completed upgrade whose content check walk is stuck holds without a strike" do
      put_env(:import_roots, ["/downloads"])
      wedge_walks_under("/downloads")

      movie =
        last_strike(
          movie_fixture(%{
            tmdb_id: 93,
            status: :upgrading,
            download_id: "hash-up-wedged",
            download_protocol: :torrent,
            release_title: "Better.1080p-GRP",
            file_path: "/lib/M (2020)/M (2020).mkv",
            imported_resolution: "720p"
          })
        )

      stub(Cinder.Download.ClientMock, :status, fn "hash-up-wedged" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: "/downloads/Better.1080p"}}
      end)

      start_supervised!({Poller, interval: 60_000})

      log = capture_log(fn -> assert :ok = Poller.poll() end)
      assert :ok = Poller.poll()

      assert %Movie{
               status: :upgrading,
               import_attempts: 9,
               download_id: "hash-up-wedged",
               file_path: "/lib/M (2020)/M (2020).mkv"
             } = Repo.get!(Movie, movie.id)

      assert log =~ "holding completed upgrade download for movie #{movie.id}"
    end
  end

  describe "staged import results:" do
    test "a short preview attached without a policy is blocked and not probed on the next poll" do
      put_env(:media_info, Cinder.Library.MediaInfoMock)
      movie = movie_fixture(%{runtime: 103, imdb_id: "tt1234567"})
      source = "/downloads/Preview.mkv"
      title = "Movie.A.Special.Look.1080p"

      {:ok, downloading} =
        MovieLifecycle.attach(movie, %{
          download_id: "preview",
          download_protocol: :torrent,
          release_title: title,
          release_policy_snapshot: nil
        })

      {:ok, _downloaded} = MovieLifecycle.mark_downloaded(downloading, source)
      stub(Cinder.Library.FilesystemMock, :dir?, fn ^source -> false end)
      test_pid = self()

      stub(Cinder.Library.MediaInfoMock, :probe, fn ^source ->
        send(test_pid, :probed_preview)
        {:ok, %{duration: 291.808}}
      end)

      expect(Cinder.Download.ClientMock, :remove, fn "preview", delete_files: true -> :ok end)
      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _, _ -> {:ok, []} end)
      start_supervised!({Poller, interval: 60_000, search_retry_after: 0})

      assert :ok = Poller.poll()
      assert_received :probed_preview
      assert %Movie{status: :no_match, download_id: nil, content_path: nil} = Repo.reload!(movie)
      assert Catalog.blocked_release_titles(movie) == [title]

      assert :ok = Poller.poll()
      refute_received :probed_preview
    end

    test "a confirmed movie policy mismatch blocks only that title and grabs its sibling" do
      put_env(:media_info, Cinder.Library.MediaInfoMock)
      source = "/downloads/Anime.Movie.mkv"
      sibling_title = "[Group] Anime Movie v2 [1080p]"

      movie =
        movie_fixture(%{
          title: "Anime Movie",
          year: 2026,
          imdb_id: "tt-policy-mismatch",
          media_profile: :anime,
          original_language: "ja",
          status: :downloaded,
          download_id: "hash-policy-old",
          download_protocol: :torrent,
          release_title: "[Group] Anime Movie [1080p]",
          file_path: source
        })

      {:ok, movie} =
        seed_movie_state(movie, %{
          release_policy_snapshot: %{
            "version" => 1,
            "required_audio_languages" => ["ja", "fr"],
            "required_embedded_subtitle_languages" => [],
            "release_group" => "group",
            "release_title" => movie.release_title
          },
          search_attempts: 2,
          import_attempts: 3
        })

      expect(Cinder.Library.FilesystemMock, :dir?, fn ^source -> false end)

      expect(Cinder.Library.MediaInfoMock, :probe_policy, fn ^source ->
        {:ok, %{audio: ["ja"], subtitles: [], audio_unknown?: false, subtitle_unknown?: false}}
      end)

      expect(Cinder.Download.ClientMock, :remove, fn "hash-policy-old", delete_files: true ->
        :ok
      end)

      releases = [
        %{
          title: movie.release_title,
          size: 2_000_000_000,
          download_url: "magnet:?old"
        },
        %{title: sibling_title, size: 2_000_000_000, download_url: "magnet:?sibling"}
      ]

      stub(Cinder.Acquisition.IndexerMock, :search, fn _imdb_id -> {:ok, releases} end)

      stub(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, categories: [5070] ->
        {:ok, releases}
      end)

      selected = start_supervised!({Agent, fn -> nil end})

      expect(Cinder.Download.ClientMock, :add, fn release, _opts ->
        Agent.update(selected, fn _ -> release.title end)
        {:ok, "hash-policy-sibling"}
      end)

      # The rejected movie is re-searched in the same tick: search runs after import.
      start_supervised!({Poller, interval: 60_000, search_retry_after: 0})
      assert :ok = Poller.poll()

      assert Agent.get(selected, & &1) == sibling_title

      assert %Movie{
               status: :downloading,
               download_id: "hash-policy-sibling",
               release_title: ^sibling_title,
               search_attempts: 2,
               import_attempts: 0
             } = Repo.get!(Movie, movie.id)

      assert Catalog.blocked_release_titles(movie) == [movie.release_title]
      refute Repo.exists?(ImportStage)
    end

    # A walk past its deadline ends the tick instead of the poller waiting on the mount, and holds
    # the import without a strike: a wedged mount says nothing about the release (#779).
    @tag timeout: 10_000
    test "a walk a wedged mount never answers ends the tick and holds without a strike" do
      put_env(import_roots: ["/downloads"], walk_timeout_ms: 200)
      movie = last_strike(downloaded_movie(12, "/downloads/Inception.2010.1080p"))
      start_supervised!({Poller, interval: 60_000})
      stub_import_ok()
      stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)
      test = self()
      stub(Cinder.Library.FilesystemMock, :find_files, fn _dir -> hang_walk(test) end)

      log = capture_log(fn -> assert :ok = Poller.poll() end)

      assert_receive {:walking, walk}
      release_walk_on_exit(walk)
      assert %Movie{status: :downloaded, import_attempts: 9} = Repo.get!(Movie, movie.id)
      assert log =~ "did not answer"
    end
  end

  # A downloaded file waiting on something the operator can fix: the poller holds it without a
  # strike, rather than spending the import budget on a condition retrying cannot change.
  describe "holds:" do
    test "an unconfigured movies library holds a downloaded movie" do
      movie = last_strike(downloaded_movie(79, "/downloads/held.mkv"))
      put_env(:movies_library_path, nil)
      start_supervised!({Poller, interval: 60_000})

      log = capture_log(fn -> assert :ok = Poller.poll() end)

      assert %Movie{status: :downloaded, import_attempts: 9} = Repo.get!(Movie, movie.id)
      assert log =~ "movies_library_path not set"
    end

    test "missing download roots hold a completed upgrade without consuming attempts or metadata" do
      movie =
        last_strike(
          movie_fixture(%{
            tmdb_id: 69,
            status: :upgrading,
            download_id: "dl-roots",
            download_protocol: :torrent,
            release_title: "Better.1080p-GRP",
            file_path: "/lib/M (2020)/M (2020).mkv"
          })
        )

      assert {:ok, _movie} =
               MovieLifecycle.track(movie, %{
                 download_progress: 1.0,
                 download_speed: 0,
                 download_eta: 0
               })

      put_env(:import_roots, [])
      start_supervised!({Poller, interval: 60_000})

      stub(Cinder.Download.ClientMock, :status, fn "dl-roots" ->
        {:ok, %{state: :completed, content_path: "/downloads/Better.1080p.mkv"}}
      end)

      log = capture_log(fn -> assert :ok = Poller.poll() end)

      assert %Movie{
               status: :upgrading,
               import_attempts: 9,
               download_id: "dl-roots",
               download_protocol: :torrent,
               release_title: "Better.1080p-GRP",
               file_path: "/lib/M (2020)/M (2020).mkv",
               download_progress: 1.0,
               download_speed: 0,
               download_eta: 0
             } = Repo.get!(Movie, movie.id)

      assert log =~ "download import roots not configured"
      refute log =~ "/downloads/Better.1080p.mkv"
    end

    test "a nearly full movies library root holds the import before staging" do
      movie =
        movie_fixture(%{
          tmdb_id: 78,
          title: "M",
          status: :downloaded,
          content_path: "/downloads/M.mkv",
          download_id: "hash-hold"
        })

      set_disk_stub!({:ok, %{free_bytes: 500_000_000, total_bytes: 100_000_000_000}})

      # Staging's first filesystem call reports here: a held import must never reach it.
      test_pid = self()

      stub(Cinder.Library.FilesystemMock, :dir?, fn path ->
        send(test_pid, {:staging, path})
        false
      end)

      start_supervised!({Poller, interval: 60_000})

      log = capture_log(fn -> assert :ok = Poller.poll() end)

      assert %Movie{status: :downloaded, import_attempts: attempts} = Repo.get!(Movie, movie.id)
      assert (attempts || 0) == 0
      assert log =~ "nearly full"
      refute_received {:staging, _path}
    end
  end

  describe "the search pass:" do
    # #791: the Standard search used to clear the hold, then the anime fallback re-set it from the
    # struct read before the clear, a no-op, so the marker flipped on every tick.
    test "an Auto anime-fallback movie with invalid preferences keeps a steady hold" do
      put_config(:anime_preferences, embedded_subtitle_mode: :require)

      movie =
        movie_fixture(%{
          title: "Auto Anime",
          year: 2020,
          imdb_id: "tt-auto-anime",
          original_language: "ja",
          genres: ["Animation"]
        })

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _imdb_id, _query, _opts ->
        {:ok, []}
      end)

      stub(Cinder.Acquisition.IndexerMock, :search, fn _imdb_id -> {:ok, []} end)
      stub(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, _opts -> {:ok, []} end)

      Catalog.subscribe()
      start_supervised!({Poller, interval: 60_000, search_retry_after: 0})

      for _tick <- 1..2 do
        assert :ok = Poller.poll()
        assert Repo.get!(Movie, movie.id).anime_hold_reason == "subtitle_language_required"
      end

      # Set once and never unset in between, so the beacon toasts once.
      assert announced_holds(movie.id) == [nil, "subtitle_language_required"]
    end
  end

  describe "recovery:" do
    # #415: the lifecycle fences the post-import client removal, so a removal that fails survives
    # as a cleanup intent. Each tick reconciles the movie intents first, which drains it.
    test "a later tick drains the cleanup intent a failed post-import removal left" do
      put_env(:move_on_import, true)

      movie = downloading_movie(90, "nzo-90", download_protocol: :usenet)
      start_supervised!({Poller, interval: 60_000})

      stub(Cinder.Download.SabnzbdClientMock, :status, fn "nzo-90" ->
        {:ok, %{state: :completed, content_path: "/downloads/M90.mkv"}}
      end)

      stub_import_ok()

      # The immediate best-effort removal fails transiently (client restarting, an API timeout).
      expect(Cinder.Download.SabnzbdClientMock, :remove, fn "nzo-90", _opts ->
        {:error, :timeout}
      end)

      assert :ok = Poller.poll()

      # The movie imports and goes available, and its download_id survives untouched (issue
      # #415's secondary claim — see Cleaner's claimed_ids/2).
      reloaded = Repo.get!(Movie, movie.id)
      assert reloaded.status == :available
      assert reloaded.download_id == "nzo-90"

      intent = Repo.get_by!(Intent, kind: :movie, target_id: movie.id)
      assert intent.status == :cleanup_pending

      # Simulate the bounded retry becoming due: a failed attempt backs off rather than retrying
      # on the very next tick.
      intent |> Ecto.Changeset.change(next_attempt_at: nil) |> Repo.update!()

      test_pid = self()

      expect(Cinder.Download.SabnzbdClientMock, :remove, fn "nzo-90", _opts ->
        send(test_pid, :removed_again)
        :ok
      end)

      assert :ok = Poller.poll()

      assert_received :removed_again
      refute Repo.get(Intent, intent.id)
      # Draining the cleanup record is not itself a movie-state change.
      assert Repo.get!(Movie, movie.id).status == :available
    end
  end
end
