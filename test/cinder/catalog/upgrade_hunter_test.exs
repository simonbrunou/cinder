defmodule Cinder.Catalog.UpgradeHunterTest do
  # async: false — the sweep runs in its own process against the test-owned (shared Sandbox)
  # connection, it stamps process-global :persistent_term, and the enable/cutoff toggles are
  # Application env.
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.ConfigCase, only: [put_env: 2]

  @moduletag :capture_log

  alias Cinder.Catalog.{Episode, Movie, UpgradeHunter}

  import Cinder.CatalogFixtures

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn -> :persistent_term.erase({UpgradeHunter, :last_run}) end)
    put_env(UpgradeHunter, enabled: true)
    start_supervised!({UpgradeHunter, interval: 60_000})
    :ok
  end

  defp poll, do: assert(:ok = UpgradeHunter.poll())

  # A 720p movie in the library: the thing an upgrade hunt exists for.
  defp library_movie(attrs \\ %{}) do
    movie_fixture(
      Enum.into(attrs, %{
        title: "Inception",
        imdb_id: "tt1375666",
        status: :available,
        file_path: "/lib/Inception/Inception.mkv",
        imported_resolution: "720p",
        imported_size: 4_000_000_000,
        imported_source: "WEBDL"
      })
    )
  end

  defp indexer_offers(title, results) do
    stub(Cinder.Acquisition.IndexerMock, :search_movie, fn ^title, _query, _opts ->
      {:ok, results}
    end)
  end

  # Each result has its own download URL, as an indexer returns them: a season's release list keeps
  # one copy per URL.
  defp release(title, extra \\ %{}) do
    Map.merge(
      %{title: title, size: 9_000_000_000, download_url: "magnet:?x=#{title}", seeders: 40},
      extra
    )
  end

  # Every "nothing was grabbed" assertion has to go through this pair rather than leaving `add`
  # unstubbed (or stubbing it with `flunk`). The sweep wraps each unit in `isolate/2`, which
  # swallows ANY raise — so a test that relies on an unstubbed mock blowing up passes whether the
  # sweep declined the release or grabbed it and crashed. A succeeding stub that reports itself is
  # the only way to tell those apart.
  defp watch_grabs do
    test_pid = self()

    stub(Cinder.Download.ClientMock, :add, fn _release, _opts ->
      send(test_pid, :grab_attempted)
      {:ok, "unexpected-#{System.unique_integer([:positive])}"}
    end)
  end

  defp refute_grabbed, do: refute_received(:grab_attempted)

  describe "movies" do
    test "grabs a better release and moves the movie to :upgrading, live file intact" do
      movie = library_movie()
      indexer_offers("tt1375666", [release("Inception.2010.1080p.BluRay.x264-GRP")])
      stub(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "upgrade-hash"} end)

      poll()

      assert %Movie{
               status: :upgrading,
               download_id: "upgrade-hash",
               file_path: "/lib/Inception/Inception.mkv"
             } = Repo.get!(Movie, movie.id)
    end

    test "leaves the movie alone when nothing on offer beats the file it has" do
      movie = library_movie()
      watch_grabs()
      # Same resolution, smaller — a sideways move at best.
      indexer_offers("tt1375666", [
        release("Inception.2010.720p.WEBDL-GRP", %{size: 2_000_000_000})
      ])

      poll()

      refute_grabbed()
      assert %Movie{status: :available, download_id: nil} = Repo.get!(Movie, movie.id)
    end

    # The reported re-grab: the sweep searches through the same IMDb-scoped path as the first grab,
    # so a release for another film must lose to the same title guard, however good its quality.
    test "never upgrades to an id-scoped release that names another film" do
      movie =
        library_movie(%{
          title: "Spider-Man: Brand New Day",
          imdb_id: "tt22084616",
          file_path: "/lib/Spider-Man/Spider-Man.mkv"
        })

      watch_grabs()
      # A clear quality upgrade over the 720p file; only its name disqualifies it.
      indexer_offers("tt22084616", [release("Spider-Island.2026.1080p.BluRay.x264-GRP")])

      poll()

      refute_grabbed()
      assert %Movie{status: :available, download_id: nil} = Repo.get!(Movie, movie.id)
    end

    test "still searches a top-resolution movie whose language is wrong when no cutoff is set" do
      put_env(:movies_preferred_resolutions, ["1080p", "720p"])

      movie =
        library_movie(%{
          imported_resolution: "1080p",
          imported_language: "en",
          preferred_language: "french",
          original_language: "en"
        })

      indexer_offers("tt1375666", [release("Inception.2010.1080p.BluRay.FRENCH-GRP")])
      stub(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "lang-upgrade"} end)

      poll()

      assert %Movie{status: :upgrading} = Repo.get!(Movie, movie.id)
    end

    test "does nothing at all when disabled" do
      put_env(UpgradeHunter, enabled: false)
      movie = library_movie()
      watch_grabs()

      # No indexer stub: a disabled hunter must not search.
      poll()

      refute_grabbed()

      assert Repo.get!(Movie, movie.id).upgrade_checked_at == nil
    end
  end

  describe "episodes" do
    setup do
      series = series_fixture(%{tvdb_id: 4242, title: "Show", monitor_strategy: :all})
      season = season_fixture(series)

      episode =
        episode_fixture(season, %{
          episode_number: 1,
          file_path: "/lib/Show/S01E01.mkv",
          imported_resolution: "720p",
          imported_size: 1_000_000_000
        })

      %{series: series, season: season, episode: episode}
    end

    # Declining the unclaimable pack must not take the season's other offers down with it: the
    # greedy cover hands the whole wanted set to the pack and never scores the singles behind it,
    # so the claim rule has to run inside the cover (`Scorer.select_upgrades_for/4`). Judging the
    # winner afterwards left the season permanently unupgradable — same pool, same decline, every
    # pass.
    test "still takes the per-episode release the unclaimable pack was hiding", ctx do
      for n <- 2..9 do
        episode_fixture(ctx.season, %{
          episode_number: n,
          file_path: "/lib/Show/S01E#{n}.mkv",
          imported_resolution: "720p",
          imported_size: 1_000_000_000
        })
      end

      # E10 airs in the pack but we hold no file for it, so the pack is unclaimable.
      episode_fixture(ctx.season, %{episode_number: 10})

      stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 4242, "Show", 1 ->
        {:ok,
         [
           release("Show.S01.1080p.BluRay-GRP", %{size: 30_000_000_000}),
           release("Show.S01E01.1080p.BluRay-GRP", %{size: 4_000_000_000})
         ]}
      end)

      test_pid = self()

      stub(Cinder.Download.ClientMock, :add, fn rel, _opts ->
        send(test_pid, {:grabbed, rel.title})
        {:ok, "single-upgrade"}
      end)

      poll()

      assert_received {:grabbed, "Show.S01E01.1080p.BluRay-GRP"}
      assert Repo.get!(Episode, ctx.episode.id).grab_id
    end

    # #839: the sweep drops non-upgrading releases before the cover ranks preferred groups first,
    # so a preferred group's release that improves nothing can't take the episode from another
    # group's upgrade.
    test "a preferred group's non-upgrading release leaves the episode to another group's upgrade",
         ctx do
      put_env(:tv_preferred_resolutions, ["1080p", "720p"])
      put_env(:tv_upgrade_cutoff, "1080p")

      Cinder.ConfigCase.put_config(:anime_preferences,
        preferred_groups: ["trusted"],
        group_fallback_delay: 3600
      )

      Repo.update_all(from(s in Cinder.Catalog.Series, where: s.id == ^ctx.series.id),
        set: [media_profile: :anime]
      )

      published_at = DateTime.add(DateTime.utc_now(), -2, :day)
      same = release("[Trusted] Show S01E01 [720p]", %{published_at: published_at})
      upgrade = release("[Other] Show S01E01 [1080p]", %{published_at: published_at})

      stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 4242, "Show", 1 ->
        {:ok, [same, upgrade]}
      end)

      stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, categories: [5070] ->
        {:ok, []}
      end)

      test_pid = self()

      stub(Cinder.Download.ClientMock, :add, fn release, _opts ->
        send(test_pid, {:grabbed, release.title})
        {:ok, "anime-preferred-upgrade"}
      end)

      poll()

      assert_received {:grabbed, "[Other] Show S01E01 [1080p]"}
      refute_received {:grabbed, "[Trusted] Show S01E01 [720p]"}
      assert Repo.get!(Episode, ctx.episode.id).grab_id
    end

    test "accepts complete eligible anime coverage after a partial query failure", ctx do
      put_env(:tv_preferred_resolutions, ["1080p", "720p"])
      put_env(:tv_upgrade_cutoff, "1080p")

      Repo.update_all(from(s in Cinder.Catalog.Series, where: s.id == ^ctx.series.id),
        set: [media_profile: :anime]
      )

      cutoff =
        ctx.series
        |> season_fixture(%{season_number: 2})
        |> episode_fixture(%{
          episode_number: 1,
          file_path: "/lib/Show/S02E01.mkv",
          imported_resolution: "1080p",
          imported_size: 1_000_000_000
        })

      upgrade = release("[Group] Show S01E01 [1080p]", %{download_url: "upgrade"})

      stub(Cinder.Acquisition.IndexerMock, :search_tv, fn
        4242, "Show", 1 -> {:ok, [upgrade]}
        4242, "Show", 2 -> {:ok, []}
      end)

      query_count = start_supervised!({Agent, fn -> 0 end})

      stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, categories: [5070] ->
        case Agent.get_and_update(query_count, &{&1, &1 + 1}) do
          0 -> {:error, :timeout}
          _later -> {:ok, []}
        end
      end)

      stub(Cinder.Download.ClientMock, :add, fn _release, _opts ->
        {:ok, "anime-partial-search-upgrade"}
      end)

      poll()

      assert Repo.get!(Episode, ctx.episode.id).grab_id
      assert Repo.get!(Episode, cutoff.id).grab_id == nil
    end

    test "an ambiguous anime replacement leaves the held file available", ctx do
      Repo.update_all(from(s in Cinder.Catalog.Series, where: s.id == ^ctx.series.id),
        set: [media_profile: :anime]
      )

      stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 4242, "Show", 1 ->
        {:ok, [release("[Group] Show S99E99 [1080p]")]}
      end)

      stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, categories: [5070] ->
        {:ok, []}
      end)

      watch_grabs()

      poll()

      refute_grabbed()

      assert %Episode{grab_id: nil, file_path: "/lib/Show/S01E01.mkv"} =
               Repo.get!(Episode, ctx.episode.id)
    end
  end

  # #520: adoption (filesystem/Radarr/Sonarr scan, or migration) leaves `imported_resolution`,
  # `imported_size`, `imported_source` and `imported_language` all nil even though the row holds a
  # real file. `Upgrade.candidate?/4`'s nil-baseline shortcut used to treat that as "no established
  # quality, so anything is an upgrade" — the same nil-baseline rule that is legitimately correct
  # for `better?/5` at import, where nil genuinely means "no file yet". Every candidate?/4 caller
  # here already restricts to rows that DO hold a file, so an adopted 2160p movie/episode with a
  # nil baseline must not lose its real file to a lower-quality automatic offer.
  describe "an adopted quality baseline is never assumed (#520)" do
    test "a lower-quality offer does not replace an adopted movie with no recorded quality" do
      movie =
        movie_fixture(%{
          title: "Adopted",
          imdb_id: "tt9999001",
          status: :available,
          file_path: "/lib/Adopted/Adopted.mkv"
        })

      refute movie.imported_resolution
      watch_grabs()

      # A real 720p release: an upgrade over nothing, but not over the 2160p file this row
      # actually holds — the bug was that the nil baseline hid that fact entirely.
      indexer_offers("tt9999001", [release("Adopted.2010.720p.WEBDL-GRP")])

      poll()

      refute_grabbed()

      reloaded = Repo.get!(Movie, movie.id)
      assert reloaded.status == :available
      assert reloaded.file_path == "/lib/Adopted/Adopted.mkv"
    end

    test "a lower-quality offer does not replace an adopted episode with no recorded quality" do
      series = series_fixture(%{tvdb_id: 8001, title: "Adopted Show", monitor_strategy: :all})
      season = season_fixture(series)

      episode =
        episode_fixture(season, %{
          episode_number: 1,
          file_path: "/lib/Adopted Show/S01E01.mkv"
        })

      refute episode.imported_resolution
      watch_grabs()

      stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 8001, "Adopted Show", 1 ->
        {:ok, [release("Adopted.Show.S01E01.720p.WEBDL-GRP")]}
      end)

      poll()

      refute_grabbed()

      reloaded = Repo.get!(Episode, episode.id)
      assert reloaded.grab_id == nil
      assert reloaded.file_path == "/lib/Adopted Show/S01E01.mkv"
    end
  end
end
