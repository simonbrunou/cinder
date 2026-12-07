defmodule Cinder.CatalogTvPipelineTest do
  # async: false — create_grab/3 wraps a Repo.transaction; the SQLite sandbox needs shared
  # mode for nested transactions (same reason as catalog_series_test.exs).
  use Cinder.DataCase, async: false

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, Grab}

  import Cinder.CatalogFixtures
  import Mox

  @past ~D[2001-01-01]

  setup :verify_on_exit!

  defp series_with_season do
    series = series_fixture(%{monitor_strategy: :all})
    season = season_fixture(series)
    {series, season}
  end

  defp episode(season, attrs) do
    episode_fixture(
      season,
      Map.merge(%{episode_number: System.unique_integer([:positive])}, attrs)
    )
  end

  defp wanted_ids, do: Enum.map(Catalog.wanted_episodes(), & &1.id)

  defp episode_by_tmdb_id(series, tmdb_episode_id) do
    series.id
    |> Catalog.get_series_with_tree()
    |> Map.fetch!(:seasons)
    |> Enum.flat_map(& &1.episodes)
    |> Enum.find(&(&1.tmdb_episode_id == tmdb_episode_id))
  end

  describe "grab lifecycle" do
    test "create_grab/3 rolls back on an empty episode list (no orphan grab)" do
      assert {:error, :no_episodes_linked} = Catalog.create_grab("H0", :torrent, [])
      assert Repo.all(Grab) == []
    end

    test "create_grab/3 rolls back when only some of the episodes are still free" do
      {_series, season} = series_with_season()
      taken = episode(season, %{})
      free = episode(season, %{})
      {:ok, first} = Catalog.create_grab("H1", :torrent, [taken.id])

      # A partial set used to succeed, linking just the free episode — but the release downloads in
      # full either way, so `taken`'s file would arrive with no owner and become an undecided
      # grab_file: an operator residual hold (#247). All or nothing; the sweep re-searches.
      assert {:error, :episode_ownership_changed} =
               Catalog.create_grab("H2", :torrent, [taken.id, free.id])

      assert Repo.get(Episode, free.id).grab_id == nil
      assert Repo.get(Episode, taken.id).grab_id == first.id
      assert Repo.all(Grab) |> length() == 1
    end
  end

  describe "grab/episode retry counters" do
    test "increment_search_attempts/1 bumps the given episodes; empty list is a no-op" do
      {_series, season} = series_with_season()
      e1 = episode(season, %{search_attempts: 0})
      e2 = episode(season, %{search_attempts: 3})

      assert :ok = Catalog.increment_search_attempts([e1.id, e2.id])
      assert Repo.get(Episode, e1.id).search_attempts == 1
      assert Repo.get(Episode, e2.id).search_attempts == 4

      assert :ok = Catalog.increment_search_attempts([])
    end
  end

  describe "wanted_episodes/0" do
    test "a Standard S00 episode numbered 0 is never wanted (unparseable, would search futilely)" do
      series = series_fixture()
      specials = season_fixture(series, %{season_number: 0})

      zero = episode(specials, %{episode_number: 0, monitored: true})
      regular_special = episode(specials, %{episode_number: 1, monitored: true})

      refute zero.id in wanted_ids()
      assert regular_special.id in wanted_ids()

      profile = %{effective: :standard}
      zero = Repo.preload(zero, :season)
      regular_special = Repo.preload(regular_special, :season)

      refute Catalog.episode_searchable?(zero, profile)
      assert Catalog.episode_searchable?(regular_special, profile)
    end

    test "new provider-classified specials default unmonitored and refresh preserves an operator toggle" do
      tmdb_id = System.unique_integer([:positive])
      calls = start_supervised!({Agent, fn -> 0 end})

      stub(Cinder.Catalog.TMDBMock, :get_series, fn ^tmdb_id ->
        {:ok,
         %{
           tmdb_id: tmdb_id,
           tvdb_id: 77,
           title: "Anime",
           year: 2026,
           poster_path: nil,
           original_language: "ja",
           seasons: [%{season_number: 0}]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_season, fn
        ^tmdb_id, 0, "fr" ->
          {:ok, %{season_number: 0, episodes: []}}

        ^tmdb_id, 0, "en" ->
          refresh? = Agent.get_and_update(calls, &{&1 > 0, &1 + 1})

          episodes = [
            %{tmdb_episode_id: 7001, episode_number: 1, title: "OVA", air_date: @past},
            %{tmdb_episode_id: 7003, episode_number: 3, title: "NCOP", air_date: @past}
          ]

          episodes =
            if refresh? do
              episodes ++
                [%{tmdb_episode_id: 7002, episode_number: 2, title: "Recap", air_date: @past}]
            else
              episodes
            end

          {:ok, %{season_number: 0, episodes: episodes}}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn ^tmdb_id -> {:ok, []} end)
      stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn ^tmdb_id -> {:ok, []} end)

      assert {:ok, series} =
               Catalog.add_series(tmdb_id, monitor_strategy: :all, media_profile: :anime)

      special = episode_by_tmdb_id(series, 7001)
      refute special.monitored
      assert special.classification == :story_special
      assert special.classification_source == "tmdb"

      extra = episode_by_tmdb_id(series, 7003)
      refute extra.monitored
      assert extra.classification == :extra
      assert extra.classification_source == "tmdb"

      assert {:ok, _} = Catalog.set_episode_monitored(special, true)
      assert {:ok, _} = Catalog.refresh_series(series)
      assert Repo.reload!(special).monitored

      recap = episode_by_tmdb_id(series, 7002)
      refute recap.monitored
      assert recap.classification == :recap
      assert recap.classification_source == "tmdb"
    end
  end

  describe "manual_search_episodes/2 (#356)" do
    test "surfaces an unclassified Anime S00 special with a file, unlike the automatic sweeps" do
      series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
      specials = season_fixture(series, %{season_number: 0})

      extra =
        episode(specials, %{
          classification: :extra,
          monitored: true,
          file_path: "/lib/Show/S00E01.mkv"
        })

      # The automatic paths exclude it...
      refute extra.id in Enum.map(Catalog.wanted_episodes(), & &1.id)
      profile = Catalog.media_profile_summary(series)
      refute Catalog.episode_kind_wanted?(extra, specials, profile)

      # ...but an operator working the season panel can still target it explicitly (#356:
      # manual search stays operator-overridable, unlike the upgrade hunter).
      assert extra.id in Enum.map(Catalog.manual_search_episodes(series.id, 0), & &1.id)
    end

    test "a season offers a manual search exactly when it has an episode to search" do
      series = series_fixture(%{monitor_strategy: :all})
      available = season_fixture(series, %{season_number: 1})
      episode(available, %{file_path: "/lib/Show/S01E01.mkv"})
      grabbed = season_fixture(series, %{season_number: 2})
      owned = episode(grabbed, %{air_date: ~D[2020-01-01]})
      {:ok, _grab} = Catalog.create_grab("owned", :torrent, [owned.id])
      unmonitored = season_fixture(series, %{season_number: 3})
      episode(unmonitored, %{monitored: false, air_date: ~D[2020-01-01]})

      profile = Catalog.media_profile_summary(series)

      offered =
        for season <- [available, grabbed, unmonitored] do
          season = Repo.preload(season, :episodes)
          searchable? = Catalog.season_manual_searchable?(season, profile)

          assert searchable? ==
                   (Catalog.manual_search_episodes(series.id, season.season_number) != [])

          searchable?
        end

      assert offered == [true, false, false]
    end
  end
end
