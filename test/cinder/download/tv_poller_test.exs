defmodule Cinder.Download.TvPollerTest do
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  # The poller logs warnings/errors on the park/retry paths exercised below; capture them so
  # test output stays pristine (they print on failure).
  @moduletag :capture_log

  import Cinder.IndexerStubs, only: [anime_sweep_pick: 4]

  alias Cinder.Acquisition.{AnimePreferences, Release}
  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, Episode, Grab, GrabFile, Identity, Series}
  alias Cinder.Download
  alias Cinder.Download.Intent
  alias Cinder.Download.{Poller, TvPoller}
  alias Cinder.Library.{ImportedQuality, ImportStage}
  alias Cinder.Repo
  alias Cinder.Test.DiskTask

  import Cinder.BoundedWalkHelpers
  import Cinder.CatalogFixtures
  import Cinder.ConfigCase, only: [put_config: 2, put_env: 1, put_env: 2, restore_env_on_exit: 1]
  import Cinder.LibraryStubs
  import Cinder.PollerHelpers

  # The poller runs in its own process (and a fresh pid after a crash), so the mock must be
  # global. Shared Sandbox (async: false) lets those processes use the test-owned DB connection.
  setup :set_mox_global

  # A poll stamps last-run into process-global :persistent_term (PollerSkeleton's `status/0`,
  # read by /healthz); erase it so a recorded run can't bleed into another test/suite.
  setup do
    on_exit(fn ->
      :persistent_term.erase({Poller, :last_run})
      :persistent_term.erase({TvPoller, :last_run})
    end)

    stub_clean_content()
  end

  defp series_tree do
    series = series_fixture(%{tvdb_id: 99, monitor_strategy: :all})
    season = season_fixture(series)
    {series, season}
  end

  defp episode(season, ep_num, attrs \\ %{}) do
    episode_fixture(season, Map.merge(%{episode_number: ep_num}, Map.new(attrs)))
  end

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  # Anime preferences are global-only (no per-title override) — a test needing a non-default
  # policy overrides the global settings env for its duration and restores it on exit.
  # `put_config/2` also refuses groups given otherwise than `Cinder.Settings` stores them.
  defp set_anime_defaults!(overrides), do: put_config(:anime_preferences, overrides)

  # Drives the free-disk prober (Cinder.Test.StubDisk) for a test's duration; restored on exit.
  defp set_disk_stub!(result) do
    saved = Application.get_env(:cinder, :disk_stats_stub)
    Application.put_env(:cinder, :disk_stats_stub, result)

    on_exit(fn ->
      if is_nil(saved),
        do: Application.delete_env(:cinder, :disk_stats_stub),
        else: Application.put_env(:cinder, :disk_stats_stub, saved)
    end)
  end

  defp set_anime_subtitle_languages!(csv) do
    saved = Application.get_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, [])

    Application.put_env(
      :cinder,
      Cinder.Subtitles.Provider.OpenSubtitles,
      Keyword.put(saved, :languages, csv)
    )

    on_exit(fn ->
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, saved)
    end)
  end

  # A successful single-file import (content_path is the file itself). Episodes use a realistic
  # per-episode size so any size-band logic behaves as in production.
  defp stub_single_file_import, do: stub_import_ok(3_000_000_000)

  defp use_real_tv_library(tmp) do
    downloads = Path.join(tmp, "downloads")
    tv = Path.join(tmp, "tv")
    File.mkdir_p!(downloads)
    File.mkdir_p!(tv)

    # The tests set the barrier keys with raw writes.
    restore_env_on_exit([:filesystem_barrier, :filesystem_failure])

    put_env(
      filesystem: Cinder.Test.BarrierFilesystem,
      path_policy: Cinder.Library.PathPolicy,
      import_roots: [downloads],
      tv_library_path: tv
    )

    %{downloads: downloads, tv: tv}
  end

  defp enable_policy_probe do
    saved_media_info = Application.get_env(:cinder, :media_info)
    saved_import_roots = Application.get_env(:cinder, :import_roots)
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
    Application.put_env(:cinder, :import_roots, ["/downloads"])

    on_exit(fn ->
      if saved_media_info,
        do: Application.put_env(:cinder, :media_info, saved_media_info),
        else: Application.delete_env(:cinder, :media_info)

      if saved_import_roots,
        do: Application.put_env(:cinder, :import_roots, saved_import_roots),
        else: Application.delete_env(:cinder, :import_roots)
    end)
  end

  defp stub_policy_inventory(source) do
    stat = %File.Stat{
      type: :regular,
      size: 2_000_000_000,
      major_device: 1,
      inode: 116,
      mtime: {{2026, 7, 13}, {12, 0, 0}}
    }

    stub(Cinder.Library.FilesystemMock, :dir?, fn ^source -> false end)
    stub(Cinder.Library.FilesystemMock, :lstat, fn ^source -> {:ok, stat} end)
  end

  defp policy_snapshot(release_title) do
    %{
      "version" => 1,
      "required_audio_languages" => ["ja", "fr"],
      "required_embedded_subtitle_languages" => [],
      "release_group" => "group",
      "release_title" => release_title
    }
  end

  defp cleanup_pending_for?(remote_id) do
    Repo.exists?(
      from i in Intent, where: i.remote_id == ^remote_id and i.status == :cleanup_pending
    )
  end

  test "search skips the grab (no attempt bump) when the download root can't hold the release" do
    {_series, season} = series_tree()
    ep = episode(season, 1)

    set_disk_stub!({:ok, %{free_bytes: 1_000_000_000, total_bytes: 100_000_000_000}})

    release = %{
      title: "Show.S01E01.1080p.WEB.x264-GRP",
      size: 8_000_000_000,
      download_url: "big-one"
    }

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, "Show", 1 -> {:ok, [release]} end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts ->
      {:ok, [release]}
    end)

    # ClientMock.add is intentionally NOT stubbed — a disk-blocked grab must never reach the client.
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert %Episode{grab_id: nil, search_attempts: 0} = Repo.get!(Episode, ep.id)
    assert log =~ "insufficient free disk space"
    assert Repo.aggregate(Grab, :count) == 0
  end

  test "import holds (no attempt bump, no park) when the tv library root is nearly full" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-full", :torrent, [e1.id])
    {:ok, _} = Catalog.mark_grab_downloaded(grab, "/dl/pack")

    set_disk_stub!({:ok, %{free_bytes: 500_000_000, total_bytes: 100_000_000_000}})

    # No filesystem stubs: a held import must never reach Library.stage_episodes.
    start_supervised!({TvPoller, interval: 60_000})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert %Grab{download_attempts: attempts} = Repo.get!(Grab, grab.id)
    assert (attempts || 0) == 0
    assert Repo.get!(Episode, e1.id).file_path == nil
    assert log =~ "nearly full"
  end

  # One strike short of parking, so a strike here would delete the grab and re-search (#779).
  test "import holds (no attempt bump, no park) while a wedged mount keeps the walk stuck" do
    put_env(:import_roots, ["/wedged"])
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-wedged", :torrent, [e1.id])
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/wedged/pack")
    grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()
    wedge_walks_under("/wedged")
    start_supervised!({TvPoller, interval: 60_000})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert %Grab{download_attempts: 9} = Repo.get!(Grab, grab.id)
    assert %Episode{grab_id: grab_id, file_path: nil} = Repo.get!(Episode, e1.id)
    assert grab_id == grab.id
    assert log =~ "did not answer"
  end

  test "an anime preflight holds (no attempt bump, no park) while the walk is stuck" do
    put_env(:import_roots, ["/wedged"])
    {_series, season} = series_tree()
    episode = episode(season, 1)

    grab =
      downloaded_snapshot_grab(
        [episode],
        "/wedged/Show.S01E01.1080p.mkv",
        anime_standard_snapshot(episode)
      )

    grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()
    wedge_walks_under("/wedged")
    start_supervised!({TvPoller, interval: 60_000})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert %Grab{download_attempts: 9} = Repo.get!(Grab, grab.id)
    assert Repo.reload!(episode).grab_id == grab.id
    assert log =~ "did not answer"
  end

  # The preflight's walk answers, under a deadline with headroom for a loaded CI runner, and the
  # staging walk right after it sticks under a short one: `BoundedWalk.run/3` reads the deadline
  # as each walk starts.
  @tag timeout: 20_000
  test "an anime import holds (no attempt bump, no park) when the walk sticks after preflight" do
    put_env(:import_roots, ["/wedged"])
    put_env(:walk_timeout_ms, 10_000)
    {_series, season} = series_tree()
    episode = episode(season, 1)
    folder = "/wedged/Show.S01"
    source = Path.join(folder, "Show.S01E01.1080p.mkv")
    grab = downloaded_snapshot_grab([episode], folder, anime_standard_snapshot(episode))
    grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()

    stat = %File.Stat{
      type: :regular,
      size: 2_000_000_000,
      major_device: 1,
      inode: 117,
      mtime: {{2026, 7, 13}, {12, 0, 0}}
    }

    stub(Cinder.Library.FilesystemMock, :dir?, fn ^folder -> true end)
    stub(Cinder.Library.FilesystemMock, :lstat, fn ^source -> {:ok, stat} end)
    walks = :counters.new(1, [])
    test = self()

    stub(Cinder.Library.FilesystemMock, :find_files, fn ^folder ->
      :counters.add(walks, 1, 1)

      if :counters.get(walks, 1) == 1 do
        Application.put_env(:cinder, :walk_timeout_ms, 300)
        {:ok, [{source, stat.size}]}
      else
        hang_walk(test)
      end
    end)

    start_supervised!({TvPoller, interval: 60_000})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert_receive {:walking, walk}
    release_walk_on_exit(walk)
    assert %Grab{download_attempts: 9, mapping_status: :resolved} = Repo.get!(Grab, grab.id)
    assert Repo.reload!(episode).grab_id == grab.id
    assert log =~ "did not answer"
  end

  # #791: the Standard search used to clear the hold, then the anime fallback re-set it from the
  # struct read before the clear, a no-op, so the marker flipped on every tick.
  test "an Auto anime-fallback series with invalid preferences keeps a steady hold" do
    set_anime_defaults!(embedded_subtitle_mode: :require)

    series =
      series_fixture(%{
        tvdb_id: 99,
        monitor_strategy: :all,
        original_language: "ja",
        genres: ["Animation"]
      })

    wanted = episode(season_fixture(series), 1)

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season -> {:ok, []} end)
    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts -> {:ok, []} end)

    Catalog.subscribe_series()
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    for _tick <- 1..2 do
      assert :ok = TvPoller.poll()
      assert Repo.get!(Series, series.id).anime_hold_reason == "subtitle_language_required"
    end

    # The hold kept the episode wanted, so the second tick visited the series again.
    assert %Episode{grab_id: nil, search_attempts: 0} = Repo.get!(Episode, wanted.id)

    # One announcement, the set, so the beacon toasts once: a lift in between would be a second.
    id = series.id
    assert_received {:series_updated, ^id}
    refute_received {:series_updated, ^id}
  end

  test "restart reconciliation creates one snapshot grab with every reserved episode" do
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    first = episode(season_fixture(series, %{season_number: 1}), 25)
    second = episode(season_fixture(series, %{season_number: 2}), 1)
    assignment = anime_assignment(series, [first, second])

    assert {:ok, intent} =
             Download.reserve_intent(%{
               kind: :season_pack,
               target_id: first.id,
               episode_ids: assignment.episode_ids,
               protocol: :torrent,
               release: assignment.release,
               mapping_snapshot: assignment.mapping_snapshot,
               release_policy_snapshot: assignment.release.release_policy_snapshot
             })

    intent =
      intent
      |> Intent.changeset(%{status: :submitted, remote_id: "hash-anime-restart"})
      |> Repo.update!()

    frozen_policy = assignment.release.release_policy_snapshot
    assert intent.release_policy_snapshot == frozen_policy

    set_anime_defaults!(embedded_subtitle_mode: :require)
    set_anime_subtitle_languages!("fr")

    {:ok, current_policy} =
      AnimePreferences.resolve(Repo.get!(Series, series.id), Cinder.Settings.anime_defaults())

    current_snapshot = AnimePreferences.snapshot(current_policy, assignment.release)
    refute current_snapshot == frozen_policy

    stub(Cinder.Download.ClientMock, :status, fn "hash-anime-restart" ->
      {:ok, %{state: :downloading, progress: 0.0}}
    end)

    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    assert :ok = TvPoller.poll()

    assert %Grab{mapping_snapshot: snapshot} = grab = Repo.one!(Grab)
    assert snapshot == assignment.mapping_snapshot
    assert grab.release_policy_snapshot == frozen_policy
    refute grab.release_policy_snapshot == current_snapshot

    assert grab
           |> Repo.preload(:episodes)
           |> Map.fetch!(:episodes)
           |> Enum.map(& &1.id)
           |> Enum.sort() ==
             Enum.sort(intent.episode_ids)

    refute Repo.get(Intent, intent.id)
  end

  @tag :tmp_dir
  test "restart import keeps the reserved parser context after provider aliases refresh", %{
    tmp_dir: tmp
  } do
    %{downloads: downloads} = use_real_tv_library(tmp)
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    episode = episode(season_fixture(series), 1)

    episode_coordinate_fixture(
      series,
      %{
        source: "manual",
        scheme: "absolute",
        namespace: "manual",
        canonical_value: "1",
        precedence: :manual
      },
      [episode.id]
    )

    assert {:ok, [_alias]} =
             Identity.replace_provider_aliases(
               series,
               "tmdb",
               "alternative_titles",
               :inferred,
               [%{title: "Frozen Alias", kind: :alternative}]
             )

    assignment =
      anime_assignment(series, [episode], "[Group] Frozen Alias - 1 [1080p]")

    assert assignment.mapping_snapshot["parser_context"]["aliases"] == ["Frozen Alias"]

    assert {:ok, intent} =
             Download.reserve_intent(%{
               kind: :episode,
               target_id: episode.id,
               episode_ids: [episode.id],
               protocol: :torrent,
               release: assignment.release,
               mapping_snapshot: assignment.mapping_snapshot,
               release_policy_snapshot: assignment.release.release_policy_snapshot
             })

    intent =
      intent
      |> Intent.changeset(%{status: :submitted, remote_id: "hash-frozen-context"})
      |> Repo.update!()

    assert {:ok, [_alias]} =
             Identity.replace_provider_aliases(
               series,
               "tmdb",
               "alternative_titles",
               :inferred,
               [%{title: "Replacement Alias", kind: :alternative}]
             )

    refute Enum.any?(Catalog.anime_series_acquisition_context(series).aliases, fn alias_record ->
             alias_record.title == "Frozen Alias"
           end)

    source = Path.join(downloads, "Frozen Alias - 1.mkv")
    File.write!(source, "candidate")

    stub(Cinder.Download.ClientMock, :status, fn "hash-frozen-context" ->
      {:ok, %{state: :completed, content_path: source}}
    end)

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    start_supervised!({TvPoller, interval: 60_000})

    assert :ok = TvPoller.poll()

    refute Repo.get(Intent, intent.id)
    assert Repo.get!(Episode, episode.id).file_path =~ "S01E01"
    assert Repo.aggregate(Grab, :count) == 0
  end

  @tag :tmp_dir
  test "an arbitrated anime import keeps a better held file", %{tmp_dir: tmp} do
    %{downloads: downloads, tv: tv} = use_real_tv_library(tmp)
    {series, season} = series_tree()
    library = Path.join([tv, "Show (2008) {tmdb-#{series.tmdb_id}}", "Season 01"])
    File.mkdir_p!(library)

    held = Path.join(library, "Show (2008) {tmdb-#{series.tmdb_id}} - S01E01.mkv")
    part = Path.join(library, "Show (2008) {tmdb-#{series.tmdb_id}} - S01E01-part2.mkv")
    File.write!(held, "held")
    File.write!(part, "held-part")

    episode =
      episode(season, 1, %{
        file_path: held,
        part_file_paths: [part],
        imported_resolution: "1080p",
        imported_source: "BLURAY",
        imported_size: 9_000_000_000
      })

    source = Path.join(downloads, "Show.S01E01.720p.WEBDL.mkv")
    File.write!(source, "candidate")

    grab =
      [episode]
      |> downloaded_snapshot_grab(source, anime_standard_snapshot(episode))
      |> Ecto.Changeset.change(
        arbitrate_at_import: true,
        release_title: "Show.S01E01.720p.WEBDL"
      )
      |> Repo.update!()

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    start_supervised!({TvPoller, interval: 60_000})

    assert :ok = TvPoller.poll()
    refute Repo.get(Grab, grab.id)

    kept = Repo.reload!(episode)
    assert kept.file_path == held
    assert kept.part_file_paths == [part]
    assert kept.imported_resolution == "1080p"
    assert File.read!(held) == "held"
    assert File.read!(part) == "held-part"

    assert Catalog.blocked_release_titles_for_series(series.id, include_reasons: [:no_upgrade]) ==
             ["Show.S01E01.720p.WEBDL"]
  end

  test "an ambiguous snapshot grab is held once without attempts, stages, or client removal" do
    {_series, season} = series_tree()
    episodes = Enum.map(1..3, &episode(season, &1))
    source = "/downloads/Show - 11-12.mkv"
    snapshot = anime_ambiguous_snapshot(episodes)
    grab = downloaded_snapshot_grab(episodes, source, snapshot)

    saved_import_roots = Application.get_env(:cinder, :import_roots)
    Application.put_env(:cinder, :import_roots, ["/downloads"])
    on_exit(fn -> Application.put_env(:cinder, :import_roots, saved_import_roots) end)

    expect(Cinder.Library.FilesystemMock, :dir?, 1, fn ^source -> false end)

    expect(Cinder.Library.FilesystemMock, :lstat, 1, fn ^source ->
      {:ok,
       %File.Stat{
         type: :regular,
         size: 1016,
         major_device: 1,
         inode: 116,
         mtime: {{2026, 7, 13}, {12, 0, 0}}
       }}
    end)

    start_supervised!({TvPoller, interval: 60_000})

    assert :ok = TvPoller.poll()

    assert %Grab{
             mapping_status: :needs_mapping,
             download_attempts: 0,
             mapping_issue: %{"reason" => "unresolved_file"}
           } = Repo.get!(Grab, grab.id)

    assert Repo.aggregate(ImportStage, :count) == 0
    assert Enum.all?(episodes, &(Repo.get!(Episode, &1.id).grab_id == grab.id))
    assert Catalog.list_grabs_downloaded() == []

    assert :ok = TvPoller.poll()
    assert Repo.get!(Grab, grab.id).mapping_status == :needs_mapping
  end

  @tag :tmp_dir
  test "an operator rename resolves a held grab, and Retry import finishes it", %{tmp_dir: tmp} do
    %{downloads: downloads} = use_real_tv_library(tmp)
    {_series, season} = series_tree()
    # Two reserved episodes (not one) so the lone-file release-inference fallback (issue #123)
    # doesn't auto-resolve this on the first poll — it's this test's job to prove the manual
    # rename + retry path still works for a batch it can't safely infer.
    episode1 = episode(season, 1)
    episode2 = episode(season, 2)
    release_dir = Path.join(downloads, "Show.Batch")
    File.mkdir_p!(release_dir)
    bad_path = Path.join(release_dir, "Show.mkv")
    good_path = Path.join(release_dir, "Show.S01E01.mkv")
    File.write!(bad_path, "content")
    File.write!(Path.join(release_dir, "Show.S01E02.mkv"), "content")

    base_mappings = anime_standard_snapshot(episode1)["mappings"]
    other_mappings = anime_standard_snapshot(episode2)["mappings"]

    snapshot = %{
      anime_standard_snapshot(episode1)
      | "mappings" => base_mappings ++ other_mappings
    }

    grab = downloaded_snapshot_grab([episode1, episode2], release_dir, snapshot)

    start_supervised!({TvPoller, interval: 60_000})
    assert :ok = TvPoller.poll()

    held = Repo.get!(Grab, grab.id)
    assert held.mapping_status == :needs_mapping
    assert held.mapping_issue["reason"] == "unresolved_file"
    refute Repo.get!(Episode, episode1.id).file_path
    assert File.exists?(bad_path)

    # The operator fixes the release on disk, then asks for a retry.
    File.rename!(bad_path, good_path)
    assert {:ok, retried} = Catalog.retry_grab_mapping(held)
    assert retried.mapping_status == :resolved
    assert retried.download_attempts == 0

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    assert :ok = TvPoller.poll()

    refute Repo.get(Grab, grab.id)
    assert Repo.get!(Episode, episode1.id).file_path =~ "S01E01"
    assert Repo.get!(Episode, episode2.id).file_path =~ "S01E02"
  end

  # #2110: a batch such as `[YakuboEncodes] Cowboy Bebop - 01 ~ 26 + Movie` holds the film beside
  # the episodes. The preflight ignores the film file, the episodes import and the film stays in
  # the download folder.
  @tag :tmp_dir
  test "a batch of 26 episode files and a film file imports the episodes", %{tmp_dir: tmp} do
    %{downloads: downloads, tv: tv} = use_real_tv_library(tmp)
    {_series, season} = series_tree()
    episodes = Enum.map(1..26, &episode(season, &1))
    release_dir = Path.join(downloads, "Show.Batch")
    File.mkdir_p!(Path.join(release_dir, "Movie"))
    for n <- 1..26, do: File.write!(Path.join(release_dir, "Show.S01E#{pad2(n)}.mkv"), "ep")
    film = Path.join(release_dir, "Movie/Show.The.Movie.mkv")
    File.write!(film, "film")

    snapshot = %{
      anime_standard_snapshot(hd(episodes))
      | "mappings" => Enum.flat_map(episodes, &anime_standard_snapshot(&1)["mappings"])
    }

    grab = downloaded_snapshot_grab(episodes, release_dir, snapshot)
    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)

    start_supervised!({TvPoller, interval: 60_000})
    assert :ok = TvPoller.poll()

    assert get_in(Repo.get(Grab, grab.id), [Access.key(:mapping_issue)]) == nil
    refute Repo.get(Grab, grab.id)

    for episode <- episodes do
      assert Repo.get!(Episode, episode.id).file_path =~ "S01E#{pad2(episode.episode_number)}"
    end

    assert File.read!(film) == "film"
    imported = Path.wildcard(Path.join(tv, "**/*.mkv"))
    assert length(imported) == 26
    refute Enum.any?(imported, &(&1 =~ "Movie"))
  end

  test "an unavailable episodic policy probe holds the tenth attempt without losing evidence" do
    enable_policy_probe()
    Cinder.TestNotifier.subscribe()
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    episode = episode(season_fixture(series), 1, %{search_attempts: 4})
    source = "/downloads/Show.S01E01.Unavailable.mkv"
    grab = downloaded_policy_grab(episode, source, "[Group] Show S01E01 [1080p]")
    stub_policy_inventory(source)

    stub(Cinder.Library.MediaInfoMock, :probe_policy, fn ^source -> {:error, :timeout} end)

    start_supervised!({TvPoller, interval: 60_000})

    assert :ok = TvPoller.poll()
    first_attempt = Repo.get!(Grab, grab.id)
    assert first_attempt.mapping_status == :resolved
    assert first_attempt.download_attempts == 1

    for attempt <- 2..9 do
      assert :ok = TvPoller.poll()

      assert %Grab{mapping_status: :resolved, download_attempts: ^attempt} =
               Repo.get!(Grab, grab.id)
    end

    assert Enum.any?(Catalog.list_grabs_downloaded(), &(&1.id == grab.id))
    assert :ok = TvPoller.poll()

    assert %Grab{mapping_status: :verification_blocked, download_attempts: 10} =
             held =
             Repo.get!(Grab, grab.id)

    assert held.download_id == grab.download_id
    assert held.release_title == grab.release_title
    assert held.content_path == grab.content_path
    assert held.mapping_snapshot == grab.mapping_snapshot
    assert held.mapping_issue == grab.mapping_issue
    assert held.release_policy_snapshot == grab.release_policy_snapshot
    assert Repo.reload!(episode).grab_id == grab.id
    assert Repo.reload!(episode).search_attempts == episode.search_attempts
    assert Catalog.blocked_release_titles_for_series(series.id) == []
    refute Enum.any?(Catalog.list_grabs_downloaded(), &(&1.id == grab.id))
    assert Enum.any?(Catalog.list_grabs(), &(&1.id == grab.id))
    assert Catalog.get_grab(grab.id).mapping_status != :needs_mapping
    refute cleanup_pending_for?(grab.download_id)
    assert Repo.all(Intent) == []
    refute Repo.exists?(ImportStage)
    refute_receive {:notify, {:grab_failed, _, _}}

    assert {:ok, retried} = Catalog.retry_grab_verification(held)
    assert retried.mapping_status == :resolved
    assert retried.download_attempts == 0
    assert retried.content_path == held.content_path
    assert retried.download_id == held.download_id
    assert retried.mapping_snapshot == held.mapping_snapshot
    assert retried.release_policy_snapshot == held.release_policy_snapshot
    assert Repo.reload!(episode).grab_id == held.id

    assert {:error, :verification_not_held} =
             Catalog.retry_grab_verification(retried)
  end

  test "a stale episodic rejection is skipped without attempts, mapping issues, or cleanup" do
    enable_policy_probe()
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    episode = episode(season_fixture(series), 1)
    source = "/downloads/Show.S01E01.Stale.mkv"
    grab = downloaded_policy_grab(episode, source, "[Group] Show S01E01 [1080p]")
    stub_policy_inventory(source)

    expect(Cinder.Library.MediaInfoMock, :probe_policy, fn ^source ->
      Repo.update_all(from(g in Grab, where: g.id == ^grab.id),
        set: [release_title: "Concurrent.Release"]
      )

      {:ok, %{audio: ["ja"], subtitles: [], audio_unknown?: false, subtitle_unknown?: false}}
    end)

    start_supervised!({TvPoller, interval: 60_000})
    assert :ok = TvPoller.poll()

    assert %Grab{
             release_title: "Concurrent.Release",
             download_attempts: 0,
             mapping_status: :resolved,
             mapping_issue: nil
           } = Repo.get!(Grab, grab.id)

    assert Repo.reload!(episode).grab_id == grab.id
    assert Catalog.blocked_release_titles_for_series(series.id) == []
    assert Repo.all(Intent) == []
    refute Repo.exists?(ImportStage)
  end

  @tag :tmp_dir
  test "inventory mutation restarts a fresh preflight next tick without a retry bump", %{
    tmp_dir: tmp
  } do
    %{downloads: downloads} = use_real_tv_library(tmp)
    Application.put_env(:cinder, :path_policy, Cinder.Test.PermissivePathPolicy)
    {_series, season} = series_tree()
    episode = episode(season, 1)
    source = Path.join(downloads, "Show.S01E01.1080p.mkv")
    File.write!(source, "before")

    grab =
      downloaded_snapshot_grab(
        [episode],
        source,
        anime_standard_snapshot(episode)
      )

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :lstat,
      contains: Path.basename(source),
      once: true
    })

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    start_supervised!({TvPoller, interval: 60_000})

    poll = Task.async(fn -> TvPoller.poll() end)
    assert_receive {:filesystem_barrier, pid, ref, :lstat, ^source}, DiskTask.timeout_ms()
    File.write!(source, "after-mutation")
    send(pid, {ref, :continue})

    assert :ok = DiskTask.await(poll)

    assert %Grab{mapping_status: :resolved, download_attempts: 0} = Repo.get!(Grab, grab.id)
    assert Repo.aggregate(ImportStage, :count) == 0
    assert Repo.get!(Episode, episode.id).file_path == nil

    assert :ok = TvPoller.poll()
    refute Repo.get(Grab, grab.id)
    assert Repo.get!(Episode, episode.id).file_path =~ "S01E01"
  end

  # GitHub #630: a release whose only audio track carries no language tag can never pass the frozen
  # `ja` requirement (`{:unprobeable_audio, _}`), so Retry verification re-holds forever. "Import
  # anyway" waives the checks whose outcome is unknown for THAT grab only.
  defp use_media_info_mock do
    saved = Application.get_env(:cinder, :media_info)
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:cinder, :media_info, saved),
        else: Application.delete_env(:cinder, :media_info)
    end)
  end

  defp stub_probe(report) do
    stub(Cinder.Library.MediaInfoMock, :probe_policy, fn _path -> {:ok, report} end)

    stub(Cinder.Library.MediaInfoMock, :probe, fn _path ->
      {:ok, %{audio: report.audio, subtitles: report.subtitles}}
    end)
  end

  @untagged_audio %{audio: [], subtitles: ["eng"], audio_unknown?: true, subtitle_unknown?: false}

  defp held_ja_grab(episode, source, title) do
    grab = downloaded_policy_grab(episode, source, title)

    Repo.update_all(from(g in Grab, where: g.id == ^grab.id),
      set: [
        mapping_status: :verification_blocked,
        download_attempts: 10,
        release_policy_snapshot: %{
          policy_snapshot(title)
          | "required_audio_languages" => ["ja"]
        }
      ]
    )

    Repo.reload!(grab)
  end

  defp import_anyway_setup(tmp) do
    %{downloads: downloads} = use_real_tv_library(tmp)
    Application.put_env(:cinder, :path_policy, Cinder.Test.PermissivePathPolicy)
    use_media_info_mock()
    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    {series, season_fixture(series), downloads}
  end

  @tag :tmp_dir
  test "the Import anyway waiver does not carry over to another grab of the same release", %{
    tmp_dir: tmp
  } do
    {_series, season, downloads} = import_anyway_setup(tmp)
    admin = Cinder.AccountsFixtures.admin_fixture()
    title = "[Group] Show S01E0X [1080p]"
    waived_episode = episode(season, 1)
    other_episode = episode(season, 2)
    waived_source = Path.join(downloads, "Show.S01E01.1080p.mkv")
    other_source = Path.join(downloads, "Show.S01E02.1080p.mkv")
    File.write!(waived_source, "one")
    File.write!(other_source, "two")
    waived = held_ja_grab(waived_episode, waived_source, title)
    other = downloaded_policy_grab(other_episode, other_source, title)

    Repo.update_all(from(g in Grab, where: g.id == ^other.id),
      set: [
        release_policy_snapshot: %{
          policy_snapshot(title)
          | "required_audio_languages" => ["ja"]
        }
      ]
    )

    stub_probe(@untagged_audio)
    assert {:ok, _} = Catalog.import_grab_anyway(waived, admin)
    start_supervised!({TvPoller, interval: 60_000})

    assert :ok = TvPoller.poll()

    # The waived grab imported; the identical release on another grab was verified normally, so
    # the unverifiable audio is still retried (and would hold again), never waved through.
    refute Repo.get(Grab, waived.id)
    assert Repo.reload!(waived_episode).file_path =~ "S01E01"

    assert %Grab{verification_waived: false, mapping_status: :resolved, download_attempts: 1} =
             Repo.get!(Grab, other.id)

    assert Repo.reload!(other_episode).file_path == nil
  end

  @tag :tmp_dir
  test "Import anyway still rejects a file whose audio provably mismatches", %{tmp_dir: tmp} do
    {series, season, downloads} = import_anyway_setup(tmp)
    admin = Cinder.AccountsFixtures.admin_fixture()
    episode = episode(season, 1)
    source = Path.join(downloads, "Show.S01E01.1080p.mkv")
    File.write!(source, "english only")
    title = "[Group] Show S01E01 [1080p]"
    held = held_ja_grab(episode, source, title)
    stub_probe(%{audio: ["en"], subtitles: [], audio_unknown?: false, subtitle_unknown?: false})

    remote_id = held.download_id
    expect(Cinder.Download.ClientMock, :remove, fn ^remote_id, delete_files: true -> :ok end)
    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season -> {:ok, []} end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, categories: [5070] ->
      {:ok, []}
    end)

    assert {:ok, _} = Catalog.import_grab_anyway(held, admin)
    start_supervised!({TvPoller, interval: 60_000})
    assert :ok = TvPoller.poll()

    refute Repo.get(Grab, held.id)
    assert Repo.reload!(episode).file_path == nil
    assert Catalog.blocked_release_titles_for_series(series.id) == [title]
  end

  test "Import anyway on a grab that is not held changes nothing and writes no audit row" do
    admin = Cinder.AccountsFixtures.admin_fixture()
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    episode = episode(season_fixture(series), 1)
    grab = downloaded_policy_grab(episode, "/downloads/Show.S01E01.mkv", "[Group] Show S01E01")

    assert {:error, :verification_not_held} = Catalog.import_grab_anyway(grab, admin)

    assert %Grab{verification_waived: false, download_attempts: 0} = Repo.get!(Grab, grab.id)

    refute Repo.exists?(
             from a in Cinder.Audit.AdminAudit, where: a.action == "import_grab_anyway"
           )
  end

  defp anime_assignment(series, episodes, title \\ "[Group] Show S01E25-S02E01 [1080p]") do
    candidate = title |> raw_release("anime-assignment") |> Release.new()
    context = Catalog.anime_series_acquisition_context(series)
    {:ok, policy} = AnimePreferences.resolve(series, Cinder.Settings.anime_defaults())

    assert {:ok, %{assignments: [assignment]}} =
             anime_sweep_pick(
               [candidate],
               context,
               Enum.map(episodes, & &1.id),
               anime_policy: policy
             )

    assignment
  end

  defp raw_release(title, download_url) do
    %{title: title, size: 4_000_000_000, download_url: download_url, seeders: 10}
  end

  defp anime_standard_snapshot(episode) do
    canonical_value =
      "S01E#{episode.episode_number |> Integer.to_string() |> String.pad_leading(2, "0")}"

    %{
      "version" => 2,
      "parser_context" => %{"title" => "Show", "aliases" => [], "year" => 2008},
      "mappings" => [
        %{
          "identity" => %{
            "source" => "cinder",
            "scheme" => "standard",
            "namespace" => "canonical",
            "canonical_value" => canonical_value
          },
          "precedence" => "manual",
          "episode_ids" => [episode.id],
          "evidence" => nil
        }
      ]
    }
  end

  defp anime_ambiguous_snapshot([first, second, third]) do
    %{
      "version" => 2,
      "parser_context" => %{"title" => "Show", "aliases" => [], "year" => 2008},
      "mappings" => [
        anime_absolute_mapping("one", "11", [first.id]),
        anime_absolute_mapping("one", "12", [second.id]),
        anime_absolute_mapping("two", "12", [third.id])
      ]
    }
  end

  defp anime_absolute_mapping(source, value, episode_ids) do
    %{
      "identity" => %{
        "source" => source,
        "scheme" => "absolute",
        "namespace" => source,
        "canonical_value" => value
      },
      "precedence" => "manual",
      "episode_ids" => episode_ids,
      "evidence" => nil
    }
  end

  defp downloaded_snapshot_grab(episodes, content_path, snapshot) do
    ids = Enum.map(episodes, & &1.id)

    # Real v2 snapshots carry the complete frozen release and selected-resolution authority.
    snapshot = complete_snapshot_authority(snapshot, ids)

    grab =
      Repo.insert!(%Grab{
        download_id: "anime-#{System.unique_integer([:positive])}",
        download_protocol: :torrent,
        content_path: content_path,
        mapping_snapshot: snapshot
      })

    Repo.update_all(from(e in Episode, where: e.id in ^ids), set: [grab_id: grab.id])
    grab
  end

  defp downloaded_policy_grab(episode, content_path, release_title) do
    snapshot = anime_standard_snapshot(episode) |> complete_snapshot_authority([episode.id])

    grab =
      Repo.insert!(%Grab{
        download_id: "anime-policy-#{System.unique_integer([:positive])}",
        download_protocol: :torrent,
        release_title: release_title,
        content_path: content_path,
        mapping_snapshot: snapshot,
        release_policy_snapshot: policy_snapshot(release_title),
        mapping_status: :resolved
      })

    Repo.update_all(from(e in Episode, where: e.id == ^episode.id), set: [grab_id: grab.id])
    grab
  end

  defp complete_snapshot_authority(snapshot, episode_ids) do
    authority_mappings = Enum.map(episode_ids, &authority_mapping/1)
    values = Enum.map(authority_mappings, &authority_value/1)

    snapshot
    |> Map.put("reserved_episode_ids", episode_ids)
    |> Map.update!("mappings", &(&1 ++ authority_mappings))
    |> Map.put("release", %{
      "coordinates" =>
        Enum.map(values, &%{"scheme" => &1["scheme"], "values" => [&1["canonical_value"]]})
    })
    |> Map.put("selected_resolution", %{"episode_ids" => episode_ids, "values" => values})
  end

  defp authority_mapping(episode_id) do
    %{
      "identity" => %{
        "source" => "fixture-authority",
        "scheme" => "reservation",
        "namespace" => "canonical",
        "canonical_value" => "episode-#{episode_id}"
      },
      "precedence" => "curated",
      "episode_ids" => [episode_id],
      "evidence" => nil
    }
  end

  defp authority_value(mapping) do
    identity = mapping["identity"]

    %{
      "scheme" => identity["scheme"],
      "canonical_value" => identity["canonical_value"],
      "episode_ids" => mapping["episode_ids"],
      "precedence" => mapping["precedence"],
      "mapping_identities" => [identity]
    }
  end

  test "keeps a grab's progress high-water after a transient client error" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-timeout", :torrent, [e1.id])

    assert {:ok, _grab} =
             Catalog.update_grab_download_metrics(grab, %{
               download_progress: 0.42,
               download_speed: 1_500_000,
               download_eta: 90
             })

    start_supervised!({TvPoller, interval: 60_000})
    stub(Cinder.Download.ClientMock, :status, fn "hash-timeout" -> {:error, :timeout} end)

    assert :ok = TvPoller.poll()

    assert %Grab{
             download_attempts: 0,
             download_progress: 0.42,
             download_speed: nil,
             download_eta: nil
           } = Repo.get!(Grab, grab.id)
  end

  test "marking a grab downloaded clears its snapshot and rejects a stale observation" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-complete", :torrent, [e1.id])

    assert {:ok, progressed_grab} =
             Catalog.update_grab_download_metrics(grab, %{
               download_progress: 0.42,
               download_speed: 1_500_000,
               download_eta: 90
             })

    assert {:ok, _grab} =
             Catalog.mark_grab_downloaded(progressed_grab, "/dl/Show.S01E01.1080p.mkv")

    assert %Grab{
             content_path: "/dl/Show.S01E01.1080p.mkv",
             download_progress: nil,
             download_speed: nil,
             download_eta: nil
           } = Repo.get!(Grab, grab.id)

    assert {:error, :stale_grab} =
             Catalog.update_grab_download_metrics(progressed_grab, %{
               download_progress: 0.5,
               download_speed: 2_000_000,
               download_eta: 60
             })
  end

  @tag :tmp_dir
  test "an available episode upgrade atomically swaps bytes before deleting old primary/part files",
       %{tmp_dir: tmp} do
    %{downloads: downloads, tv: tv} = use_real_tv_library(tmp)
    {series, season} = series_tree()

    dest =
      Path.join([
        tv,
        "Show (2008) {tmdb-#{series.tmdb_id}}",
        "Season 01",
        "Show (2008) {tmdb-#{series.tmdb_id}} - S01E01.mkv"
      ])

    part = Path.join(Path.dirname(dest), "Show (2008) - S01E01-part2.mkv")
    source = Path.join(downloads, "Show.S01E01.720p.mkv")
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, "original")
    File.write!(part, "original-part")
    File.write!(source, "candidate")

    episode =
      episode(season, 1, %{
        monitored: false,
        file_path: dest,
        part_file_paths: [part],
        imported_resolution: "2160p"
      })

    {:ok, grab} =
      Catalog.create_grab("upgrade-grab", :torrent, [episode.id], "Show.S01E01.720p",
        allow_available: true
      )

    assert %Episode{file_path: ^dest, grab_id: grab_id} = Repo.reload!(episode)
    assert grab_id == grab.id
    {:ok, _} = Catalog.mark_grab_downloaded(grab, source)

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    start_supervised!({TvPoller, interval: 60_000})

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :ln,
      contains: Path.basename(dest),
      excludes: ".cinder-rollback",
      once: true
    })

    poll = Task.async(fn -> TvPoller.poll() end)
    assert_receive {:filesystem_barrier, pid, ref, :ln, ^dest}, DiskTask.timeout_ms()

    assert File.read!(dest) == "candidate"
    assert File.exists?(part)
    assert Enum.any?(File.ls!(Path.dirname(dest)), &String.starts_with?(&1, ".cinder-rollback-"))

    send(pid, {ref, :continue})
    assert :ok = DiskTask.await(poll)

    upgraded = Repo.reload!(episode)
    assert upgraded.file_path == dest
    assert upgraded.part_file_paths == []
    assert upgraded.grab_id == nil
    assert upgraded.imported_resolution == "720p"
    assert File.read!(dest) == "candidate"
    refute File.exists?(part)
    refute Enum.any?(File.ls!(Path.dirname(dest)), &String.contains?(&1, ".cinder-"))
  end

  @tag :tmp_dir
  test "cancelling a grab after file staging rolls every destination back", %{tmp_dir: tmp} do
    %{downloads: downloads} = use_real_tv_library(tmp)
    {series, season} = series_tree()
    episode = episode(season, 1)
    source = Path.join(downloads, "Show.S01E01.1080p.mkv")
    File.write!(source, "candidate")
    {:ok, grab} = Catalog.create_grab("race-grab", :torrent, [episode.id])
    {:ok, _} = Catalog.mark_grab_downloaded(grab, source)
    start_supervised!({TvPoller, interval: 60_000})

    stub(Cinder.Download.ClientMock, :remove, fn "race-grab", delete_files: true -> :ok end)

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :ln,
      contains: "Show (2008) {tmdb-#{series.tmdb_id}} - S01E01.mkv"
    })

    poll = Task.async(fn -> TvPoller.poll() end)
    assert_receive {:filesystem_barrier, pid, ref, operation, dest}, DiskTask.timeout_ms()
    assert operation == :ln
    assert File.read!(dest) == "candidate"
    assert {:ok, _} = Catalog.cancel_grab(Repo.get!(Grab, grab.id))
    send(pid, {ref, :continue})

    assert :ok = DiskTask.await(poll)
    refute File.exists?(dest)
    assert Repo.get(Grab, grab.id) == nil
    assert Repo.get!(Episode, episode.id).file_path == nil
  end

  test "finish_grab rejects an episode that lost monitoring after staging" do
    {_series, season} = series_tree()
    episode = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("stale-owner", :torrent, [episode.id])

    Repo.update_all(from(e in Episode, where: e.id == ^episode.id), set: [monitored: false])

    quality = %ImportedQuality{
      resolution: "1080p",
      size: 3_000_000_000,
      language: nil,
      source: "web",
      audio_languages: [],
      embedded_subtitles: [],
      sidecar_subtitles: []
    }

    assert {:error, :stale_grab} =
             Catalog.finish_grab(grab, [{episode.id, "/library/Show.S01E01.mkv", quality}])

    assert Repo.get(Grab, grab.id)
    stale = Repo.get!(Episode, episode.id)
    assert stale.file_path == nil
    assert stale.grab_id == grab.id
  end

  test "Auto Japanese animation falls back to Anime search when Standard grabs nothing" do
    series =
      series_fixture(%{
        tvdb_id: 99,
        monitor_strategy: :all,
        media_profile: :auto,
        original_language: "ja"
      })

    series = series |> Series.metadata_changeset(%{genres: ["Animation"]}) |> Repo.update!()

    wanted = episode(season_fixture(series), 1)
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, "Show", 1 -> {:ok, []} end)

    # Season 1 is the series' only regular season, so the context derives an `absolute` mapping
    # per episode and the planner adds the earliest wanted episode's bare number (#1953).
    expect(Cinder.Acquisition.IndexerMock, :search_tv_query, 3, fn
      "Show", categories: [5070] ->
        {:ok,
         [
           %{
             title: "[Group] Show S01E01 [1080p]",
             size: 2_000_000_000,
             download_url: "auto-anime-tv",
             seeders: 5
           }
         ]}

      "Show S01E01", categories: [5070] ->
        {:ok, []}

      "Show 1", categories: [5070] ->
        {:ok, []}
    end)

    expect(Cinder.Download.ClientMock, :add, fn release, _opts ->
      assert release.title == "[Group] Show S01E01 [1080p]"
      {:ok, "auto-anime-tv-hash"}
    end)

    assert :ok = TvPoller.poll()
    assert %Episode{grab_id: grab_id, search_attempts: 0} = Repo.get!(Episode, wanted.id)
    assert grab_id
    assert %Grab{release_policy_snapshot: %{"version" => 1}} = Repo.get!(Grab, grab_id)
    # This module sets no `verify_on_exit!`, so the call count is checked here.
    verify!(Cinder.Acquisition.IndexerMock)
  end

  @tag :tmp_dir
  test "manual Standard search freezes scene and aired mappings through grab and import", %{
    tmp_dir: tmp
  } do
    %{downloads: downloads} = use_real_tv_library(tmp)
    scene_file = Path.join(downloads, "Manual.Bridge.S02E01.1080p.mkv")
    aired_file = Path.join(downloads, "Manual.Bridge.S03E01.1080p.mkv")
    File.write!(scene_file, "scene episode")
    File.write!(aired_file, "aired episode")

    series =
      series_fixture(%{
        title: "Manual Bridge",
        tvdb_id: 777,
        monitor_strategy: :all,
        media_profile: :standard,
        scene_numbering_group_id: "operator-group"
      })

    season = season_fixture(series, %{season_number: 1})
    episode29 = episode(season, 29)
    episode30 = episode(season, 30)

    assert {:ok, _} =
             Identity.replace_provider_coordinates(
               series,
               "tmdb",
               "operator-group",
               "scene",
               [
                 %{
                   scheme: "scene",
                   canonical_value: Episode.code(2, 1),
                   precedence: :inferred,
                   episode_ids: [episode29.id]
                 }
               ]
             )

    assert {:ok, _} =
             Identity.replace_provider_coordinates(series, "tvdb", "777", "aired", [
               %{
                 scheme: "aired",
                 canonical_value: Episode.code(3, 1),
                 precedence: :inferred,
                 episode_ids: [episode30.id]
               }
             ])

    test_pid = self()

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 777, "Manual Bridge", season_number ->
      send(test_pid, {:searched_manual_season, season_number})

      case season_number do
        1 -> {:ok, []}
        2 -> {:ok, [raw_release("Manual.Bridge.S02E01.1080p.WEB-DL-GRP", "manual-scene")]}
        3 -> {:ok, [raw_release("Manual.Bridge.S03E01.1080p.WEB-DL-GRP", "manual-aired")]}
      end
    end)

    context = Catalog.season_acquisition_context(series, 1)
    wanted = Enum.map(context.episodes, & &1.episode_number)

    assert {:ok, %{rows: rows}} = Cinder.Acquisition.judge_season(context, wanted, [])

    assert_receive {:searched_manual_season, 1}
    assert_receive {:searched_manual_season, 2}
    assert_receive {:searched_manual_season, 3}

    releases = Map.new(rows, fn %{release: release} -> {release.download_url, release} end)
    assert releases["manual-scene"].resolved_episode_ids == [episode29.id]
    assert releases["manual-aired"].resolved_episode_ids == [episode30.id]

    stub(Cinder.Download.ClientMock, :add, fn release, _opts ->
      {:ok, "hash-#{release.download_url}"}
    end)

    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)

    for {key, episode, source} <- [
          {"manual-scene", episode29, scene_file},
          {"manual-aired", episode30, aired_file}
        ] do
      assert {:ok, grab} = Catalog.manual_grab_tv(series, 1, Map.fetch!(releases, key))
      assert [linked] = grab |> Repo.preload(:episodes) |> Map.fetch!(:episodes)
      assert linked.id == episode.id
      assert {:ok, _} = Catalog.mark_grab_downloaded(grab, source)
    end

    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 86_400})
    assert :ok = TvPoller.poll()

    for episode <- [episode29, episode30] do
      imported = Repo.get!(Episode, episode.id)

      assert Path.basename(imported.file_path) ==
               "Manual Bridge (2008) {tmdb-#{series.tmdb_id}} - S01E#{pad2(episode.episode_number)}.mkv"
    end
  end

  # Never-guess: a scene coordinate that shadows another episode's native code inside one grab
  # makes the file ambiguous — it must park, not be filed onto both episodes.
  test "a file claimed via both native and alternate numbering is parked instead of double-filing" do
    series =
      series_fixture(%{
        title: "Shadow",
        tvdb_id: 99,
        monitor_strategy: :all,
        media_profile: :standard,
        scene_numbering_group_id: "shadow-group"
      })

    season1 = season_fixture(series, %{season_number: 1})
    season2 = season_fixture(series, %{season_number: 2})
    bridged = episode(season1, 29)
    native = episode(season2, 1)

    assert {:ok, _} =
             Identity.replace_provider_coordinates(series, "tmdb", "shadow-group", "scene", [
               %{
                 scheme: "scene",
                 canonical_value: Episode.code(2, 1),
                 precedence: :inferred,
                 episode_ids: [bridged.id]
               }
             ])

    title = "Shadow.S02E01.1080p.WEB-DL-GRP"
    {:ok, grab} = Catalog.create_grab("hash-shadow", :torrent, [bridged.id, native.id], title)
    {:ok, _} = Catalog.mark_grab_downloaded(grab, "/dl/pack")

    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)

    stub(Cinder.Library.FilesystemMock, :find_files, fn _ ->
      {:ok, [{"/dl/pack/Shadow.S02E01.1080p.mkv", 3_000_000_000}]}
    end)

    start_supervised!({TvPoller, interval: 60_000})
    assert :ok = TvPoller.poll()

    refute Repo.get(Grab, grab.id)

    for id <- [bridged.id, native.id] do
      ep = Repo.get!(Episode, id)
      assert ep.file_path == nil
      assert ep.grab_id == nil
      assert ep.search_attempts == 1
    end

    assert Catalog.blocked_release_titles_for_series(series.id) == [title]
    refute Repo.get_by(GrabFile, grab_id: grab.id)
  end

  test "parks a persistently failing download after max attempts; the episode re-searches" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-z", :torrent, [e1.id])
    # Default search_retry_after (60s): the freed episode is not re-attempted the same tick.
    start_supervised!({TvPoller, interval: 60_000})

    stub(Cinder.Download.ClientMock, :status, fn "hash-z" -> {:ok, %{state: :error}} end)

    # Bounded: retried each tick (still downloading), then parked.
    Enum.each(1..9, fn _ -> TvPoller.poll() end)
    assert Repo.get(Grab, grab.id)

    assert :ok = TvPoller.poll()
    assert Repo.get(Grab, grab.id) == nil
    parked = Repo.get!(Episode, e1.id)
    assert is_nil(parked.grab_id)
    assert parked.search_attempts >= 1
  end

  # The client's detail (a paused job) rides along in the logs; the blocklist row and the
  # notification carry the bare code.
  test "a download error with a client detail parks blocklisted under its bare code" do
    Cinder.TestNotifier.subscribe()
    {series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-paused", :torrent, [e1.id], "Paused.Show.S01E01")
    grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()
    start_supervised!({TvPoller, interval: 60_000})

    stub(Cinder.Download.ClientMock, :status, fn "hash-paused" ->
      {:ok, %{state: :error, reason: "Paused on duplicate"}}
    end)

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert log =~ "Paused on duplicate"
    refute Repo.get(Grab, grab.id)
    assert Catalog.blocked_release_titles_for_series(series.id) == ["Paused.Show.S01E01"]
    assert [%BlockedRelease{reason: "download_error"}] = Repo.all(BlockedRelease)
    grab_id = grab.id
    assert_receive {:notify, {:grab_failed, %Grab{id: ^grab_id}, :download_error}}
  end

  test "the automatic sweep never creates an upgrade grab for an available episode" do
    {_series, season} = series_tree()
    episode = episode(season, 1, %{file_path: "/library/Show.S01E01.mkv"})
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    assert episode.id not in Enum.map(Catalog.wanted_episodes(), & &1.id)
    assert :ok = TvPoller.poll()
    assert Repo.reload!(episode).grab_id == nil
    assert Repo.all(Grab) == []
    assert Repo.all(Intent) == []
  end

  test "a wanted episode that never finds a release search-parks once it spends its search budget" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season -> {:ok, []} end)

    Cinder.TestNotifier.subscribe()

    Enum.each(1..9, fn _ -> TvPoller.poll() end)
    # Crossing the cap is announced exactly once — not on every failed attempt.
    refute_receive {:notify, {:episodes_search_exhausted, _}}

    assert :ok = TvPoller.poll()
    parked = Repo.get!(Episode, e1.id)
    assert parked.search_attempts == 10
    # The UI derives the give-up state from the same cap the sweep uses.
    assert Catalog.episode_state(parked) == :search_parked
    assert_receive {:notify, {:episodes_search_exhausted, [%Episode{id: id}]}}
    assert id == e1.id

    # Search-parked now (search_attempts >= max): further ticks no longer attempt it.
    assert :ok = TvPoller.poll()
    assert Repo.get!(Episode, e1.id).search_attempts == 10
  end

  test "a grab park that crosses the search cap announces exhaustion (finish_grab bump path)" do
    {_series, season} = series_tree()
    e1 = episode(season, 1)
    {:ok, grab} = Catalog.create_grab("hash-cap", :torrent, [e1.id])
    Repo.update_all(from(e in Episode, where: e.id == ^e1.id), set: [search_attempts: 9])

    Cinder.TestNotifier.subscribe()
    assert {:ok, _} = Catalog.park_grab(grab)

    assert_receive {:notify, {:episodes_search_exhausted, [%Episode{id: id}]}}
    assert id == e1.id
    assert Repo.get!(Episode, e1.id).search_attempts == 10
  end

  test "a downloaded grab is held (not parked, not a raise-loop) when the TV root is unset, then imports once set" do
    {series, season} = series_tree()
    e1 = episode(season, 3)
    {:ok, grab} = Catalog.create_grab("hash-x", :torrent, [e1.id])
    {:ok, _} = Catalog.mark_grab_downloaded(grab, "/dl/Show.S01E03.1080p.mkv")

    # Strict separate TV root (M8): with :tv_library_path unset, import returns an error tuple
    # (never a re-raise hot loop). A missing root is a config error, not transient — the grab is
    # held downloaded (no park, no re-download), preserving the content until the operator sets it.
    saved = Application.get_env(:cinder, :tv_library_path)
    Application.delete_env(:cinder, :tv_library_path)
    on_exit(fn -> Application.put_env(:cinder, :tv_library_path, saved) end)

    start_supervised!({TvPoller, interval: 60_000})

    Enum.each(1..12, fn _ -> TvPoller.poll() end)

    # Not parked, not re-searched: the grab is intact and still linked to its episode.
    assert Repo.get(Grab, grab.id)
    held = Repo.get!(Episode, e1.id)
    assert is_nil(held.file_path)
    assert held.grab_id == grab.id
    assert held.search_attempts == 0

    # Configure the root + a successful single-file import: the held grab now imports and finalizes.
    Application.put_env(:cinder, :tv_library_path, saved)
    stub_single_file_import()

    assert :ok = TvPoller.poll()

    assert Repo.get(Grab, grab.id) == nil
    imported = Repo.get!(Episode, e1.id)

    assert imported.file_path ==
             "/tmp/cinder-test-tv-library/Show (2008) {tmdb-#{series.tmdb_id}}/Season 01/Show (2008) {tmdb-#{series.tmdb_id}} - S01E03.mkv"
  end

  test "missing download roots hold a downloaded grab without consuming attempts" do
    {_series, season} = series_tree()
    e1 = episode(season, 3)
    {:ok, grab} = Catalog.create_grab("hash-roots", :torrent, [e1.id])
    {:ok, _} = Catalog.mark_grab_downloaded(grab, "/downloads/Show.S01E03.mkv")

    saved = Application.get_env(:cinder, :import_roots)
    Application.put_env(:cinder, :import_roots, [])
    on_exit(fn -> Application.put_env(:cinder, :import_roots, saved) end)
    start_supervised!({TvPoller, interval: 60_000})

    log = capture_log(fn -> Enum.each(1..12, fn _ -> TvPoller.poll() end) end)

    assert %Grab{download_attempts: 0} = Repo.get!(Grab, grab.id)
    assert %Episode{grab_id: grab_id, search_attempts: 0} = Repo.get!(Episode, e1.id)
    assert grab_id == grab.id
    assert log =~ "download import roots not configured"
    refute log =~ "/downloads/Show.S01E03.mkv"
  end

  # #1586: on prod a usenet job that completed as one `.7z` was retried ten times as
  # `:unsafe_source`, parked with no blocklist and its payload kept, then grabbed again: about 100
  # copies per episode. It now parks on its first tick like a folder holding no video. The grab
  # starts as one the client already reported complete, with the `.7z` as its content path.
  @tag :tmp_dir
  test "a downloaded usenet grab whose content is one .7z parks at once, is blocked and removed",
       %{tmp_dir: tmp} do
    %{downloads: downloads} = use_real_tv_library(tmp)
    put_env(:explicit_import_roots, [downloads])
    put_env(:move_on_import, true)
    {series, season} = series_tree()
    e1 = episode(season, 1, %{search_attempts: 3})
    release_title = "Show.S01E01.MULTI.1080p.WEB-DL-GRP"
    job = Path.join(downloads, "#{release_title}.cinder-0b6a3c55-1d7e-4f43-9a6e-2d7f0c1b9e10")
    archive = Path.join(job, Path.basename(job) <> ".7z")
    File.mkdir_p!(job)
    File.write!(archive, "7z")

    {:ok, grab} = Catalog.create_grab("nzo-7z", :usenet, [e1.id], release_title)
    {:ok, _} = Catalog.mark_grab_downloaded(grab, archive)
    parent = self()

    stub(Cinder.Download.SabnzbdClientMock, :remove, fn id, opts ->
      send(parent, {:removed, id, opts})
      :ok
    end)

    # The sweep in the same tick, and the next one, find the same release again and do not grab
    # it. `poll/0` rescues a raise, so the search and each client's add report their calls
    # instead of failing.
    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, "Show", 1 ->
      send(parent, :searched)
      {:ok, [%{title: release_title, size: 2_000_000_000, download_url: "again", seeders: 5}]}
    end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts -> {:ok, []} end)

    for client <- [Cinder.Download.ClientMock, Cinder.Download.SabnzbdClientMock] do
      stub(client, :add, fn release, _opts ->
        send(parent, {:added, release.title})
        {:ok, "nzo-again"}
      end)
    end

    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})
    assert :ok = TvPoller.poll()

    refute Repo.get(Grab, grab.id)
    assert Catalog.blocked_release_titles_for_series(series.id) == [release_title]
    assert_receive {:removed, "nzo-7z", [delete_files: true]}
    refute File.exists?(job)
    assert_received :searched
    refute_received {:added, _title}
    assert Repo.all(Grab) == []
    assert %Episode{grab_id: nil, search_attempts: 5} = Repo.get!(Episode, e1.id)

    assert :ok = TvPoller.poll()
    assert_received :searched
    refute_received {:added, _title}
    assert Repo.all(Grab) == []
    assert %Episode{grab_id: nil, search_attempts: 6} = Repo.get!(Episode, e1.id)
  end

  # #1588: a lone symlinked `.mkv` is a file Cinder may not read, so the import retries it 10
  # times and parks without a block. The park now asks SABnzbd to remove the job with its files
  # anyway: a re-pick downloads into a new `<title>.cinder-<key>` folder, so this one is never
  # imported. Cinder's own delete of the content path refuses a symlink
  # (`Library.delete_download_source/1`), so it leaves the folder to SABnzbd's `del_files`, and the
  # link's target outside the download folders is never touched.
  @tag :tmp_dir
  test "a usenet grab whose content is a lone symlinked video parks on its last attempt and asks SABnzbd to delete it",
       %{tmp_dir: tmp} do
    %{downloads: downloads} = use_real_tv_library(tmp)
    put_env(:explicit_import_roots, [downloads])
    put_env(:move_on_import, true)
    {series, season} = series_tree()
    e1 = episode(season, 1)
    release_title = "Show.S01E01.MULTI.1080p.WEB-DL-GRP"
    job = Path.join(downloads, "#{release_title}.cinder-0b6a3c55-1d7e-4f43-9a6e-2d7f0c1b9e10")
    target = Path.join(tmp, "elsewhere.mkv")
    link = Path.join(job, "#{release_title}.mkv")
    File.mkdir_p!(job)
    File.write!(target, "video")
    File.ln_s!(target, link)

    # SABnzbd reports a lone file as the content path, as the `.7z` test above does.
    {:ok, grab} = Catalog.create_grab("nzo-link", :usenet, [e1.id], release_title)
    {:ok, _} = Catalog.mark_grab_downloaded(grab, link)
    grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()
    parent = self()

    stub(Cinder.Download.SabnzbdClientMock, :remove, fn id, opts ->
      send(parent, {:removed, id, opts})
      :ok
    end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, "Show", 1 -> {:ok, []} end)
    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts -> {:ok, []} end)
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

    log = capture_log(fn -> assert :ok = TvPoller.poll() end)

    assert log =~ "tv grab #{grab.id} exhausted after 10: :unsafe_source"
    refute Repo.get(Grab, grab.id)
    assert_receive {:removed, "nzo-link", [delete_files: true]}

    assert log =~
             ~r/download source delete failed for .*#{Regex.escape(release_title)}\.mkv.*:unsafe_delete/

    assert File.read!(target) == "video"
    assert Catalog.blocked_release_titles_for_series(series.id) == []
  end

  # The reaper's on/off switch and its clocks are `Download.Watch`'s; this pins what a stalled
  # verdict does to a grab.
  describe "stall reaper" do
    alias Cinder.Download.StallReaper

    defp enable_reaper!(opts) do
      saved = Application.get_env(:cinder, StallReaper)

      Application.put_env(
        :cinder,
        StallReaper,
        Keyword.merge([enabled: true, stall_timeout: 0, no_seeders_timeout: 0], opts)
      )

      on_exit(fn ->
        if saved,
          do: Application.put_env(:cinder, StallReaper, saved),
          else: Application.delete_env(:cinder, StallReaper)
      end)
    end

    test "reaps a wedged usenet grab (nil speed) once past the absolute cap" do
      # The torrent-only seed window can't touch a nil-speed usenet grab; the protocol-agnostic
      # absolute cap does. cap: 0 so the freshly-stalled grab is immediately past it.
      enable_reaper!(max_downloading_timeout: 0)
      {series, season} = series_tree()
      e1 = episode(season, 3)

      {:ok, grab} =
        Catalog.create_grab("hash-tv-wedged", :torrent, [e1.id], "Wedged.Show.S01E03.1080p")

      test_pid = self()

      stub(Cinder.Download.ClientMock, :status, fn "hash-tv-wedged" ->
        {:ok, %{state: :downloading, progress: 0.5, speed: nil}}
      end)

      stub(Cinder.Download.ClientMock, :remove, fn id, opts ->
        send(test_pid, {:removed, id, opts})
        :ok
      end)

      start_supervised!({TvPoller, interval: 60_000})
      assert :ok = TvPoller.poll()

      assert Repo.get(Grab, grab.id) == nil
      reaped = Repo.get!(Episode, e1.id)
      assert reaped.grab_id == nil
      assert Catalog.blocked_release_titles_for_series(series.id) == ["Wedged.Show.S01E03.1080p"]
      assert_receive {:removed, "hash-tv-wedged", _opts}
    end
  end

  # Which states are vetted is `Download.Watch`'s rule; these pin what a blocked-content verdict,
  # and a content check that timed out, do to a grab.
  describe "content policy" do
    setup do
      {series, season} = series_tree()
      e1 = episode(season, 4)
      {:ok, grab} = Catalog.create_grab("hash-tv-fake", :torrent, [e1.id], "Show.S01E04-FAKE")

      stub(Cinder.Download.ClientMock, :status, fn "hash-tv-fake" ->
        {:ok, %{state: :downloading, progress: 0.7, speed: 900_000, seeders: 12}}
      end)

      %{series: series, episode: e1, grab: grab}
    end

    # The disk check of a completed download can time out on a wedged mount. Marking the grab
    # downloaded then would import it unchecked, so it holds without a strike, and the first tick
    # whose walk runs checks it (#946). One strike short of parking, so a leaked strike parks.
    test "a completed download whose content check walk is stuck holds without a strike", ctx do
      put_env(:import_roots, ["/wedged"])
      walk = wedge_walks_under("/wedged")
      ctx.grab |> Ecto.Changeset.change(download_attempts: 9) |> Repo.update!()

      stub(Cinder.Download.ClientMock, :status, fn "hash-tv-fake" ->
        {:ok, %{state: :completed, progress: 1.0, content_path: "/wedged/Show.S01E04"}}
      end)

      stub(Cinder.Download.ClientMock, :remove, fn "hash-tv-fake", _opts -> :ok end)
      start_supervised!({TvPoller, interval: 60_000})

      log = capture_log(fn -> assert :ok = TvPoller.poll() end)
      assert :ok = TvPoller.poll()

      assert %Grab{content_path: nil, download_attempts: 9} = Repo.get!(Grab, ctx.grab.id)
      assert Repo.get!(Episode, ctx.episode.id).grab_id == ctx.grab.id
      assert Catalog.blocked_release_titles_for_series(ctx.series.id) == []
      assert log =~ "did not answer the content check"

      release_walk(walk)
      stub(Cinder.Library.FilesystemMock, :dir?, &(&1 == "/wedged/Show.S01E04"))

      stub(Cinder.Library.FilesystemMock, :find_files, fn "/wedged/Show.S01E04" ->
        {:ok, [{"/wedged/Show.S01E04/Show.S01E04.mkv.lnk", 1_024}]}
      end)

      capture_log(fn -> assert :ok = TvPoller.poll() end)

      refute Repo.get(Grab, ctx.grab.id)
      assert Catalog.blocked_release_titles_for_series(ctx.series.id) == ["Show.S01E04-FAKE"]
    end

    test "a grab discarded mid-vet parks gracefully instead of raising", ctx do
      # #442 review: a concurrent Discard (Catalog.cancel_grab/1) can commit between the
      # poller's tick-start read and Download.Watch's blocked-content verdict — the grab (and, via
      # the FK's ON DELETE SET NULL, its episode link) is already gone by the time
      # park_grab_and_remove/1's fence would run. Simulated by deleting the grab from inside the
      # files/1 stub, the exact point ContentPolicy.vet/3's client I/O sits.
      expect(Cinder.Download.ClientMock, :files, fn "hash-tv-fake" ->
        Repo.delete!(ctx.grab)
        {:ok, ["Show.S01E04/Show.S01E04.mkv.lnk"]}
      end)

      start_supervised!({TvPoller, interval: 60_000})

      log = capture_log(fn -> assert :ok = TvPoller.poll() end)

      # isolate/2 would log "skipped grab N" for an unrescued raise (an ArgumentError from
      # hd([]) on the nilified episode link) — its absence proves the stale-grab path was taken
      # instead. (The tick's unrelated search-wanted pass also logs its own "skipped series" for
      # this now-ungrabbed, still-monitored episode hitting an unstubbed indexer mock — expected
      # noise, not what this test is about.)
      refute log =~ "skipped grab"
      # Positive assertion: the graceful park path logs the park error.
      assert log =~ "could not be parked (:stale_grab); will retry next tick"
      refute Repo.get(Grab, ctx.grab.id)
      assert Repo.all(Intent) == []
    end
  end
end
