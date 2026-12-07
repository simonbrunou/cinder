defmodule Cinder.CatalogSeriesTest do
  # async: false — add_series inserts the tree via cast_assoc, which wraps
  # a Repo.transaction; the SQLite sandbox needs shared mode (shared: not async) for a
  # nested transaction (same reason requests_test.exs is async: false).
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.CatalogFixtures
  import Cinder.IndexerStubs, only: [anime_sweep_pick: 4]

  alias Cinder.Acquisition.Release
  alias Cinder.Catalog
  alias Cinder.Catalog.Episode
  alias Cinder.Catalog.Identity
  alias Cinder.Catalog.Series

  setup :verify_on_exit!

  setup do
    stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn _ -> {:ok, []} end)
    :ok
  end

  # Far-past / far-future / undated, so the :future assertions never depend on the
  # wall clock (Date.utc_today/0 sits safely between these).
  @past ~D[2001-01-01]
  @future ~D[2099-01-01]

  # A series with a specials season (0) and one regular season (1): one aired
  # episode, one un-aired, one undated (TBA).
  # Variant of stub_tmdb/1 that stubs tmdb_id=42 and allows overriding original_language.
  defp stub_tmdb_series(opts) do
    ol = Keyword.get(opts, :original_language, nil)
    french_title = Keyword.get(opts, :french_title, "")

    expect(Cinder.Catalog.TMDBMock, :get_series, fn 42 ->
      {:ok,
       %{
         tmdb_id: 42,
         tvdb_id: 999,
         title: "Test Show",
         year: 2001,
         poster_path: "/p.jpg",
         original_language: ol,
         seasons: [%{season_number: 1}]
       }}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_season, 1, fn 42, 1, "en" ->
      {:ok,
       %{
         season_number: 1,
         episodes: [
           %{tmdb_episode_id: 101, episode_number: 1, title: "Ep1", air_date: @past}
         ]
       }}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_season, fn 42, 1, "fr" ->
      {:ok,
       %{
         season_number: 1,
         episodes: [
           %{tmdb_episode_id: 101, episode_number: 1, title: french_title, air_date: @past}
         ]
       }}
    end)
  end

  defp stub_tmdb(tmdb_id) do
    expect(Cinder.Catalog.TMDBMock, :get_series, fn ^tmdb_id ->
      {:ok,
       %{
         tmdb_id: tmdb_id,
         tvdb_id: 999,
         title: "Test Show",
         year: 2001,
         poster_path: "/p.jpg",
         seasons: [%{season_number: 0}, %{season_number: 1}]
       }}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_season, 2, fn ^tmdb_id, n, "en" ->
      episodes =
        case n do
          0 ->
            [%{tmdb_episode_id: 900, episode_number: 1, title: "Special", air_date: @past}]

          1 ->
            [
              %{tmdb_episode_id: 101, episode_number: 1, title: "Aired", air_date: @past},
              %{tmdb_episode_id: 102, episode_number: 2, title: "Unaired", air_date: @future},
              %{tmdb_episode_id: 103, episode_number: 3, title: "TBA", air_date: nil}
            ]
        end

      {:ok, %{season_number: n, episodes: episodes}}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_season, fn ^tmdb_id, n, "fr" ->
      {:ok, %{season_number: n, episodes: blank_french_episodes(n)}}
    end)
  end

  defp blank_french_episodes(0),
    do: [%{tmdb_episode_id: 900, episode_number: 1, title: "", air_date: @past}]

  defp blank_french_episodes(1),
    do: for(id <- 101..103, do: %{tmdb_episode_id: id, title: ""})

  defp loaded(series_id) do
    Series |> Repo.get!(series_id) |> Repo.preload(seasons: :episodes)
  end

  defp episodes(series_id) do
    loaded(series_id).seasons |> Enum.flat_map(& &1.episodes)
  end

  describe "add_series/2 (Done when)" do
    test "creates the canonical tree when a non-canonical season fetch fails" do
      stub_tmdb_series([])

      stub(Cinder.Catalog.TMDBMock, :get_season, fn 42, 1, "fr" ->
        {:error, :timeout}
      end)

      assert {:ok, series} = Catalog.add_series(42, monitor_strategy: :all)
      assert [%{title: "Ep1", localizations: %{}}] = episodes(series.id)
    end
  end

  describe "monitor strategies" do
    test ":none monitors nothing" do
      stub_tmdb(44)
      {:ok, series} = Catalog.add_series(44, monitor_strategy: :none)

      refute series.monitored
      assert Enum.all?(episodes(series.id), &(&1.monitored == false))
    end

    test "set_series_monitor_strategy/2 re-applies a strategy over an already-added tree" do
      stub_tmdb(80)
      # Adopt with :none — nothing monitored (the library-migration entry point).
      {:ok, series} = Catalog.add_series(80, monitor_strategy: :none)
      refute series.monitored
      assert Enum.all?(episodes(series.id), &(&1.monitored == false))

      # Flip to :future — same distribution add_series(:future) produces (2 monitored:
      # un-aired + undated; the aired regular and the special stay off), series + seasons on.
      assert {:ok, series} = Catalog.set_series_monitor_strategy(series, :future)
      assert series.monitor_strategy == :future
      assert series.monitored
      assert Enum.all?(loaded(series.id).seasons, & &1.monitored)
      assert Enum.count(episodes(series.id), & &1.monitored) == 2
      assert Repo.get_by!(Episode, tmdb_episode_id: 900).monitored == false

      # Flip to :all — every regular monitored, specials still explicit-only.
      assert {:ok, series} = Catalog.set_series_monitor_strategy(series, :all)
      assert Enum.all?(episodes(series.id), &(&1.monitored == (&1.classification == :regular)))

      # Flip back to :none — whole tree off again.
      assert {:ok, series} = Catalog.set_series_monitor_strategy(series, :none)
      refute series.monitored
      refute Enum.any?(loaded(series.id).seasons, & &1.monitored)
      assert Enum.all?(episodes(series.id), &(&1.monitored == false))
    end
  end

  describe "find-or-create + getters" do
    test "a failed TMDB fetch persists nothing" do
      expect(Cinder.Catalog.TMDBMock, :get_series, fn 48 -> {:error, :timeout} end)

      assert {:error, :timeout} = Catalog.add_series(48)
      assert Catalog.get_series_by_tmdb_id(48) == nil
    end

    test "a get_season failure mid-tree persists nothing (no partial tree)" do
      # get_series succeeds with two seasons; the second get_season fails. The whole
      # add must short-circuit with the error and leave no series/season/episode rows.
      expect(Cinder.Catalog.TMDBMock, :get_series, fn 49 ->
        {:ok,
         %{
           tmdb_id: 49,
           tvdb_id: nil,
           title: "Half-fetched",
           year: 2010,
           poster_path: nil,
           seasons: [%{season_number: 1}, %{season_number: 2}]
         }}
      end)

      expect(Cinder.Catalog.TMDBMock, :get_season, 2, fn 49, n, "en" ->
        case n do
          1 ->
            {:ok,
             %{
               season_number: 1,
               episodes: [%{tmdb_episode_id: 1, episode_number: 1, title: "E", air_date: @past}]
             }}

          2 ->
            {:error, :timeout}
        end
      end)

      assert {:error, :timeout} = Catalog.add_series(49)
      assert Catalog.get_series_by_tmdb_id(49) == nil
    end
  end

  describe "find_or_create_series_at_requested/2" do
    setup do
      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
        {:ok,
         %{
           tmdb_id: 1399,
           tvdb_id: 121_361,
           title: "GoT",
           year: 2011,
           poster_path: nil,
           seasons: [%{season_number: 1}, %{season_number: 2}]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_season, fn 1399, n, locale ->
        {:ok,
         %{
           season_number: n,
           episodes: [
             %{
               tmdb_episode_id: n * 10 + 1,
               episode_number: 1,
               title: if(locale == "en", do: "e1", else: ""),
               air_date: ~D[2011-01-01]
             }
           ]
         }}
      end)

      :ok
    end

    test "an existing default-language series adopts a requester's non-default pick (fill-if-default)" do
      {:ok, _} = Catalog.find_or_create_series_at_requested(1399, 1)
      {:ok, series} = Catalog.find_or_create_series_at_requested(1399, 2, "french")
      assert series.preferred_language == "french"
    end

    test "an Anime series' Audio pick is release policy — a later requester pick never fills it" do
      {:ok, _} = Catalog.find_or_create_series_at_requested(1399, 1, "original", :anime)
      {:ok, series} = Catalog.find_or_create_series_at_requested(1399, 2, "french", :anime)
      assert series.preferred_language == "original"
    end

    test "a request converting an :auto series to Anime also establishes its pick" do
      {:ok, series} = Catalog.find_or_create_series_at_requested(1399, 1)
      assert series.media_profile == :auto
      assert series.preferred_language == "original"

      {:ok, series} = Catalog.find_or_create_series_at_requested(1399, 2, "french", :anime)
      assert series.media_profile == :anime
      assert series.preferred_language == "french"
    end
  end

  # Creates a series whose season has multiple wanted (monitored, aired, file-less) episodes.
  defp series_with_wanted_episodes(opts) do
    season_num = Keyword.get(opts, :season, 1)
    numbers = Keyword.get(opts, :numbers, [1])
    series = series_fixture(%{monitor_strategy: :all})
    season = season_fixture(series, %{season_number: season_num})
    Enum.each(numbers, fn n -> episode_fixture(season, %{episode_number: n}) end)
    series
  end

  # Creates a series whose season has no episodes eligible for a manual grab.
  defp series_with_unmonitored_missing_season(opts) do
    season_num = Keyword.get(opts, :season, 1)
    series = series_fixture(%{monitor_strategy: :all})
    season = season_fixture(series, %{season_number: season_num})
    episode_fixture(season, %{episode_number: 1, monitored: false})
    series
  end

  describe "available_season_keys/1" do
    test "count_wanted_episodes/2 scopes to one season" do
      series = series_fixture(%{monitor_strategy: :all})
      s1 = season_fixture(series, %{season_number: 1})
      episode_fixture(s1, %{episode_number: 1})
      episode_fixture(s1, %{episode_number: 2, file_path: "/media/have.mkv"})
      s2 = season_fixture(series, %{season_number: 2})
      episode_fixture(s2, %{episode_number: 1})

      assert Cinder.Catalog.count_wanted_episodes(series.id, 1) == 1
      assert Cinder.Catalog.count_episodes(series.id, 1) == 2
    end
  end

  describe "manual_grab_tv/3" do
    # Review regression: an alt-season release that resolved to NO bridged mapping (unmapped
    # value, capped season, mapping outside candidates) must refuse, not fall through to the
    # native intersection — "S02E11" browsed from season 1 would reserve native S01E11.
    test "refuses an UNRESOLVED alternate-season release instead of native intersection" do
      series = series_with_wanted_episodes(season: 1, numbers: [1, 11])

      release = %Release{
        title: "Show.S02E11.1080p",
        protocol: :torrent,
        season: 2,
        episodes: [11],
        download_url: "unmapped-alt"
      }

      expect(Cinder.Download.ClientMock, :add, 0, fn _, _opts -> {:ok, "must-not-run"} end)

      assert {:error, :conflicting_standard_numbering} =
               Catalog.manual_grab_tv(series, 1, release)
    end

    test "returns :nothing_wanted when the season has no manually searchable episodes" do
      series = series_with_unmonitored_missing_season(season: 1)

      release = %Cinder.Acquisition.Release{
        title: "S01",
        protocol: :torrent,
        season: 1,
        episodes: nil
      }

      assert Cinder.Catalog.manual_grab_tv(series, 1, release) == {:error, :nothing_wanted}
    end

    # FIX 3: client.add happens before create_grab. If a concurrent sweep grabs the episodes
    # during the add (create_grab rolls back :no_episodes_linked), the just-added download must be
    # removed so it isn't orphaned in the client. The mock's add callback simulates that race by
    # grabbing the episodes itself before returning.
    test "removes the just-added download when create_grab rolls back (:no_episodes_linked)" do
      series = series_with_wanted_episodes(season: 1, numbers: [1, 2, 3])

      release = %Cinder.Acquisition.Release{
        title: "S01 Pack",
        protocol: :torrent,
        season: 1,
        episodes: nil,
        download_url: "magnet:?x"
      }

      Cinder.Download.ClientMock
      |> expect(:add, fn _, _opts ->
        ids = Catalog.wanted_episodes() |> Enum.map(& &1.id)
        {:ok, _other} = Catalog.create_grab("H-concurrent", :torrent, ids)
        {:ok, "dl-tv"}
      end)
      |> expect(:remove, fn "dl-tv", _opts -> :ok end)

      assert Cinder.Catalog.manual_grab_tv(series, 1, release) == {:error, :no_episodes_linked}
    end

    test "Anime manual grab recomputes a scoped candidate after its corroborating alias changes" do
      series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
      season = season_fixture(series, %{season_number: 0})
      episode = episode_fixture(season, %{episode_number: 17, classification: :story_special})

      series =
        series
        |> Ecto.Changeset.change(scene_numbering_group_id: "group-a")
        |> Repo.update!()

      assert {:ok, alias_record} = Catalog.save_manual_alias(series, %{title: "Arc"})

      episode_coordinate_fixture(
        series,
        %{
          source: "tmdb",
          scheme: "scene",
          namespace: "group-a",
          canonical_value: "S11E01",
          scope_title: "Arc",
          precedence: :inferred
        },
        [episode.id]
      )

      context = Catalog.anime_series_acquisition_context(series)
      candidate = Release.new(%{title: "[Group] Arc - 01 [1080p]", download_url: "arc"})

      assert {:ok, %{assignments: [%{release: release}]}} =
               anime_sweep_pick([candidate], context, [episode.id], [])

      assert {:ok, _} = Catalog.delete_manual_alias(series, alias_record.id)
      expect(Cinder.Download.ClientMock, :add, 0, fn _, _opts -> {:ok, "must-not-run"} end)

      assert {:error, :unsafe_anime_mapping} = Catalog.manual_grab_tv(series, 0, release)
    end

    # #1256: the season offset panel says that saving retires a shifted episode's TMDB code and that
    # only a downloaded file matched to an episode by hand can keep it. The offset from season 3 by
    # +1 gives TMDB S03E01 the scene code S04E01. A file named "S04E01" matched by hand to S03E01,
    # or to S04E01, binds that row to the episode as `:manual`, so S03E01 has no `:curated` row
    # left and its TMDB code reads as S03E01 again.
    for {label, matched_to, grabbed?} <- [
          {"no hand match", nil, false},
          {"its offset code matched by hand to that episode", :shifted, true},
          {"its offset code matched by hand to another episode", :other, true}
        ] do
      test "Anime manual grab of a native-code row after a saved season offset and #{label}: #{grabbed?}" do
        series =
          series_fixture(%{
            media_profile: :anime,
            monitor_strategy: :all,
            tvdb_id: 99,
            title: "Monogatari"
          })

        shifted =
          episode_fixture(season_fixture(series, %{season_number: 3}), %{episode_number: 1})

        other =
          episode_fixture(season_fixture(series, %{season_number: 4}), %{episode_number: 1})

        # The indexer reports the series' TVDB id: the search drops this name otherwise (#699).
        candidate =
          Release.new(%{
            title: "[smol] Monogatari Series Second Season S03E01 [1080p]",
            download_url: "native-code",
            tvdb_id: 99
          })

        context = Catalog.anime_series_acquisition_context(series)

        assert {:ok, %{assignments: [%{release: release}]}} =
                 anime_sweep_pick([candidate], context, [shifted.id], [])

        assert {:ok, _} = Catalog.save_scene_offset_coordinates(series, 3, 1)

        attrs = %{
          source: "offset",
          scheme: "scene",
          namespace: "offset",
          canonical_value: "S04E01"
        }

        case unquote(matched_to) do
          nil -> :ok
          :shifted -> assert {:ok, _} = Identity.bind_manual_coordinate(series, attrs, shifted)
          :other -> assert {:ok, _} = Identity.bind_manual_coordinate(series, attrs, other)
        end

        if unquote(grabbed?) do
          expect(Cinder.Download.ClientMock, :add, fn _, _opts -> {:ok, "native-code"} end)
          assert {:ok, _grab} = Catalog.manual_grab_tv(series, 3, release)
          assert Repo.get!(Episode, shifted.id).grab_id
        else
          expect(Cinder.Download.ClientMock, :add, 0, fn _, _opts -> {:ok, "must-not-run"} end)
          assert {:error, :unsafe_anime_mapping} = Catalog.manual_grab_tv(series, 3, release)
          assert Repo.get!(Episode, shifted.id).grab_id == nil
        end
      end
    end

    test "Anime manual grab reloads a changed media profile instead of trusting the stale series" do
      series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
      season = season_fixture(series, %{season_number: 0})
      episode = episode_fixture(season, %{episode_number: 0, classification: :story_special})
      context = Catalog.anime_series_acquisition_context(series)
      candidate = Release.new(%{title: "[Group] Show S00E00 [1080p]", download_url: "profile"})

      assert {:ok, %{assignments: [%{release: release}]}} =
               anime_sweep_pick([candidate], context, [episode.id], [])

      series
      |> Ecto.Changeset.change(media_profile: :standard)
      |> Repo.update!()

      expect(Cinder.Download.ClientMock, :add, 0, fn _, _opts -> {:ok, "must-not-run"} end)

      assert {:error, :unsafe_anime_mapping} = Catalog.manual_grab_tv(series, 0, release)
    end

    test "a structurally invalid Anime snapshot is reported as unsafe before client I/O" do
      series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
      season = season_fixture(series, %{season_number: 0})

      special =
        episode_fixture(season, %{episode_number: 0, classification: :story_special})

      release = %Release{
        title: "[Group] Show S00E00 [1080p]",
        protocol: :torrent,
        download_url: "malformed",
        resolved_episode_ids: [special.id],
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => [special.id]}
      }

      expect(Cinder.Download.ClientMock, :add, 0, fn _, _opts -> {:ok, "must-not-run"} end)

      assert {:error, :unsafe_anime_mapping} = Catalog.manual_grab_tv(series, 0, release)
    end
  end

  describe "search_now" do
    test "search_episode_now is a no-op on an episode that already has a file" do
      series = series_fixture(%{monitor_strategy: :all})
      season = season_fixture(series, %{season_number: 1})
      ep = episode_fixture(season, %{file_path: "/lib/x.mkv", search_attempts: 9})
      assert Catalog.search_episode_now(ep) in [:ok, {:ok, ep}]
      assert Repo.get(Episode, ep.id).search_attempts == 9
    end
  end
end
