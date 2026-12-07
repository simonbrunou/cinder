defmodule Cinder.CatalogRefreshTest do
  # async: false — refresh_series wraps a Repo.transaction; the SQLite sandbox needs shared mode
  # for nested transactions (same reason as catalog_tv_pipeline_test.exs).
  use Cinder.DataCase, async: false

  import Mox

  @moduletag :capture_log

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, EpisodeCoordinateMembership, Series}

  import Cinder.CatalogFixtures

  setup :verify_on_exit!

  @past ~D[2001-01-01]

  defp series(strategy, attrs \\ %{}) do
    series_fixture(Map.merge(%{monitored: strategy != :none, monitor_strategy: strategy}, attrs))
  end

  defp season(series, number) do
    season_fixture(series, %{season_number: number})
  end

  defp episode(season, attrs) do
    episode_fixture(season, Map.merge(%{episode_number: 1}, attrs))
  end

  # Stub TMDB to return the given seasons. `specs` is [{season_number, [episode_map]}].
  # `info_overrides` lets a test override the get_series fields (e.g. tvdb_id/title/year).
  defp stub_tmdb(series, specs, info_overrides \\ %{}, localized_titles \\ %{}) do
    tmdb_id = series.tmdb_id
    season_numbers = for {n, _} <- specs, do: %{season_number: n}

    info =
      Map.merge(
        %{
          tmdb_id: tmdb_id,
          tvdb_id: nil,
          title: "Show",
          year: 2008,
          poster_path: nil,
          original_language: nil,
          overview: nil,
          genres: nil,
          vote_average: nil,
          first_air_date: nil,
          seasons: season_numbers
        },
        info_overrides
      )

    stub(Cinder.Catalog.TMDBMock, :get_series, fn ^tmdb_id -> {:ok, info} end)

    by_number = Map.new(specs)

    stub(Cinder.Catalog.TMDBMock, :get_season, fn ^tmdb_id, n, locale ->
      season_response(n, Map.fetch!(by_number, n), locale, localized_titles)
    end)

    stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn ^tmdb_id -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn ^tmdb_id -> {:ok, []} end)
  end

  defp season_response(number, episodes, "en", _titles),
    do: {:ok, %{season_number: number, episodes: episodes}}

  defp season_response(_number, _episodes, "fr", :error), do: {:error, :timeout}

  defp season_response(number, episodes, "fr", titles) do
    localized =
      Enum.map(episodes, fn episode ->
        Map.put(episode, :title, Map.get(titles, episode.tmdb_episode_id, ""))
      end)

    {:ok, %{season_number: number, episodes: localized}}
  end

  # Counts calls to SeriesIdentitySync.sync/2's shared episode_identity_lookup/1 query — its SQL
  # (`SELECT e0."tmdb_episode_id", e0."id" FROM "episodes" ...`) is unique in the codebase, so
  # matching on it distinguishes it from reconcile_tree's own (differently-shaped) episode
  # queries, which always run regardless. Same `:telemetry.attach` idiom as
  # `CinderWeb.UserAuthTest`.
  defp count_episode_lookup_queries(fun) do
    counter = :counters.new(1, [])
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:cinder, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if is_binary(metadata.query) and
             String.contains?(metadata.query, ~s(SELECT e0."tmdb_episode_id", e0."id")) do
          :counters.add(counter, 1, 1)
        end
      end,
      nil
    )

    # Safety net: if fun.() raises, the handler must still come off — :telemetry handlers are
    # global/process-independent, so a leaked one would silently inspect every later query in
    # the suite, same reasoning as CinderWeb.UserAuthTest's on_exit detach.
    on_exit(fn -> :telemetry.detach(ref) end)

    result = fun.()
    :telemetry.detach(ref)
    {result, :counters.get(counter, 1)}
  end

  test "provider refresh replaces only TMDB identity and preserves manual choices" do
    s = series(:all, %{tmdb_id: 9_001, media_profile: :anime})
    sn = season(s, 0)

    ep =
      episode(sn, %{
        tmdb_episode_id: 90_010,
        episode_number: 1,
        title: "NCOP",
        classification: :extra,
        classification_source: "manual",
        classification_label: "Local extra"
      })

    {:ok, manual_alias} = Catalog.save_manual_alias(s, %{title: "Local title"})

    manual_coordinate =
      episode_coordinate_fixture(
        s,
        %{
          source: "manual",
          scheme: "absolute",
          namespace: "manual",
          canonical_value: "99",
          precedence: :manual
        },
        [ep.id]
      )

    stub_tmdb(s, [
      {0, [%{tmdb_episode_id: 90_010, episode_number: 1, title: "NCOP", air_date: nil}]}
    ])

    expect_identity_refresh(s, "Old provider title", 90_010)
    assert {:ok, _} = Catalog.refresh_series(s)

    expect_identity_refresh(s, "New provider title", 90_010)
    assert {:ok, _} = Catalog.refresh_series(s)

    aliases = Catalog.list_title_aliases(s)
    assert Enum.any?(aliases, &(&1.id == manual_alias.id and &1.title == "Local title"))
    refute Enum.any?(aliases, &(&1.title == "Old provider title"))
    assert Enum.any?(aliases, &(&1.title == "New provider title" and &1.source == "tmdb"))

    coordinates = Catalog.list_episode_coordinates(s)
    assert Enum.any?(coordinates, &(&1.id == manual_coordinate.id))
    assert Enum.any?(coordinates, &(&1.source == "tmdb" and &1.canonical_value == "1"))

    refreshed = Repo.reload!(ep)
    assert refreshed.classification == :extra
    assert refreshed.classification_source == "manual"
    assert Repo.reload!(s).media_profile == :anime
  end

  test "refresh_series rejects an absolute-group detail with a mismatched provider id" do
    s = series(:all, %{tmdb_id: 9_006})
    sn = season(s, 1)
    episode(sn, %{tmdb_episode_id: 90_060, episode_number: 1})

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 90_060, episode_number: 1, title: "Known", air_date: @past}]}
    ])

    expect(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn 9_006 -> {:ok, []} end)

    expect(Cinder.Catalog.TMDBMock, :get_episode_groups, fn 9_006 ->
      {:ok, [episode_group(id: "requested", type: 2, name: "Requested")]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_episode_group, fn "requested" ->
      {:ok,
       episode_group(
         id: "wrong",
         type: 2,
         name: "Wrong",
         entries: [%{tmdb_episode_id: 90_060, group_order: 0, order: 0}]
       )}
    end)

    assert {:error, :group_fetch_failed} = Catalog.refresh_series(s)
    refute Enum.any?(Catalog.list_episode_coordinates(s), &(&1.source == "tmdb"))
  end

  # R2 finding 7: when the operator's chosen scene group is also a type-2 Absolute group,
  # SeriesIdentitySync.fetch/3 must reuse the detail fetch_absolute_groups already made rather than
  # fetching the identical group a second time — only one `get_episode_group` expectation is set
  # up below, so a regression back to fetching it twice raises here.
  test "refresh_series fetches a scene group that's also a type-2 absolute group only once" do
    s = series(:all, %{tmdb_id: 9_005, scene_numbering_group_id: "shared"})
    sn = season(s, 1)
    episode(sn, %{tmdb_episode_id: 90_050, episode_number: 1})

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 90_050, episode_number: 1, title: "Known", air_date: @past}]}
    ])

    expect(Cinder.Catalog.TMDBMock, :get_episode_groups, fn 9_005 ->
      {:ok, [episode_group(id: "shared", type: 2, name: "Shared")]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_episode_group, fn "shared" ->
      {:ok,
       episode_group(
         id: "shared",
         type: 2,
         name: "Shared",
         entries: [
           %{
             tmdb_episode_id: 90_050,
             group_name: "Season 1",
             group_order: 1,
             order: 0,
             season_number: 1,
             episode_number: 1
           }
         ]
       )}
    end)

    assert {:ok, _} = Catalog.refresh_series(s)

    coordinates = Catalog.list_episode_coordinates(s)
    assert Enum.any?(coordinates, &(&1.scheme == "absolute" and &1.canonical_value == "1"))
    assert Enum.any?(coordinates, &(&1.scheme == "scene" and &1.canonical_value == "S01E01"))
  end

  # R4 finding 4: the shared episode-lookup query used to run unconditionally on every
  # insert/refresh, even when none of its three consumers (absolute groups, a scene group,
  # classifications) needed it.
  test "the shared episode-lookup query runs zero times when nothing needs it, once when something does" do
    empty = series(:all)
    stub_tmdb(empty, [])

    assert {{:ok, _}, 0} = count_episode_lookup_queries(fn -> Catalog.refresh_series(empty) end)

    needs_it = series(:all)

    stub_tmdb(needs_it, [
      {1, [%{tmdb_episode_id: 90_900, episode_number: 1, title: "E1", air_date: @past}]}
    ])

    assert {{:ok, _}, 1} =
             count_episode_lookup_queries(fn -> Catalog.refresh_series(needs_it) end)
  end

  test "an identity changeset failure rolls the refresh back and returns the error" do
    s = series(:all, %{tmdb_id: 9_003, title: "Original"})
    sn = season(s, 1)
    ep = episode(sn, %{tmdb_episode_id: 90_030, episode_number: 1, title: "Original"})

    stub_tmdb(
      s,
      [{1, [%{tmdb_episode_id: 90_030, episode_number: 1, title: "Changed", air_date: @past}]}],
      %{title: "Changed"}
    )

    expect(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn _ ->
      {:ok, [%{title: "Invalid kind", country_code: "JP", kind: :bogus}]}
    end)

    assert {:error, %Ecto.Changeset{}} = Catalog.refresh_series(s)
    assert Repo.reload!(s).title == "Original"
    assert Repo.reload!(ep).title == "Original"
  end

  defp expect_identity_refresh(series, alias_title, coordinate_tmdb_id) do
    expect(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn id ->
      assert id == series.tmdb_id
      {:ok, [%{title: alias_title, country_code: "JP", kind: :alternative}]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_episode_groups, fn id ->
      assert id == series.tmdb_id
      {:ok, [episode_group(id: "absolute", type: 2, name: "Absolute")]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_episode_group, fn "absolute" ->
      {:ok,
       episode_group(
         id: "absolute",
         type: 2,
         name: "Absolute",
         entries: [
           %{
             tmdb_episode_id: coordinate_tmdb_id,
             group_order: 0,
             order: 0,
             season_number: 0,
             episode_number: 1
           }
         ]
       )}
    end)
  end

  test "fills a late air_date on a matched episode, preserving monitored" do
    s = series(:future)
    sn = season(s, 1)
    ep = episode(sn, %{tmdb_episode_id: 500, episode_number: 1, air_date: nil, monitored: true})

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 500, episode_number: 1, title: "Now Dated", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)

    r = Repo.get!(Episode, ep.id)
    assert r.air_date == @past
    assert r.title == "Now Dated"
    assert r.monitored
    assert is_nil(r.file_path)
  end

  test "updates titles in place but preserves file_path and monitored on a match" do
    s = series(:all)
    sn = season(s, 1)

    ep =
      episode(sn, %{
        tmdb_episode_id: 510,
        episode_number: 1,
        title: "Old",
        monitored: false,
        file_path: "/lib/x.mkv"
      })

    stub_tmdb(
      s,
      [{1, [%{tmdb_episode_id: 510, episode_number: 1, title: "New", air_date: ~D[2002-02-02]}]}],
      %{},
      %{510 => "Nouveau"}
    )

    assert {:ok, _} = Catalog.refresh_series(s)
    r = Repo.get!(Episode, ep.id)
    assert r.title == "New"
    assert r.air_date == ~D[2002-02-02]
    assert r.localizations == %{"fr" => %{"title" => "Nouveau"}}
    assert r.file_path == "/lib/x.mkv"
    refute r.monitored
  end

  test "a non-canonical season failure preserves previously stored episode localizations" do
    s = series(:all)
    sn = season(s, 1)

    ep =
      episode(sn, %{
        tmdb_episode_id: 512,
        episode_number: 1,
        title: "Old",
        localizations: %{"fr" => %{"title" => "Ancien"}}
      })

    stub_tmdb(
      s,
      [{1, [%{tmdb_episode_id: 512, episode_number: 1, title: "New", air_date: @past}]}],
      %{},
      :error
    )

    assert {:ok, _} = Catalog.refresh_series(s)

    assert %{title: "New", localizations: %{"fr" => %{"title" => "Ancien"}}} =
             Repo.get!(Episode, ep.id)
  end

  test "an info payload without translations preserves the stored series localizations" do
    s =
      series(:all)
      |> Ecto.Changeset.change(localizations: %{"fr" => %{"title" => "Ancienne"}})
      |> Repo.update!()

    season(s, 1)

    stub_tmdb(
      s,
      [{1, [%{tmdb_episode_id: 513, episode_number: 1, title: "New", air_date: @past}]}],
      %{},
      %{}
    )

    assert {:ok, _} = Catalog.refresh_series(s)
    assert Repo.get!(Series, s.id).localizations == %{"fr" => %{"title" => "Ancienne"}}
  end

  test "deletes an unmanaged vanished episode and removes it from the wanted set" do
    s = series(:all)
    sn = season(s, 1)
    keep = episode(sn, %{tmdb_episode_id: 559, episode_number: 1})

    gone =
      episode(sn, %{
        tmdb_episode_id: 560,
        episode_number: 2,
        monitored: true,
        air_date: @past
      })

    coordinate =
      episode_coordinate_fixture(
        s,
        %{
          source: "tmdb",
          scheme: "absolute",
          namespace: "provider",
          canonical_value: "2",
          precedence: :curated
        },
        [gone.id]
      )

    membership_id = hd(coordinate.memberships).id
    assert gone.id in Enum.map(Catalog.wanted_episodes(), & &1.id)

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 559, episode_number: 1, title: "Kept", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)
    refute Repo.get(Episode, gone.id)
    refute Repo.get(EpisodeCoordinateMembership, membership_id)
    refute gone.id in Enum.map(Catalog.wanted_episodes(), & &1.id)
    assert Repo.get!(Episode, keep.id).title == "Kept"
  end

  test "a replacement at the same slot preserves a direct episode monitor" do
    s = series(:none)
    sn = season_fixture(s, %{season_number: 1, monitored: false})

    old =
      episode(sn, %{
        tmdb_episode_id: 560,
        episode_number: 1,
        monitored: true,
        air_date: nil
      })

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 561, episode_number: 1, title: "Replacement", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)
    refute Repo.get(Episode, old.id)

    replacement = Repo.get_by!(Episode, tmdb_episode_id: 561)
    assert replacement.monitored
    assert replacement.id in Enum.map(Catalog.wanted_episodes(), & &1.id)
  end

  test "a same-slot replacement preserves a monitored non-regular episode" do
    s = series(:none)
    sn = season_fixture(s, %{season_number: 0, monitored: true})

    old =
      episode(sn, %{
        tmdb_episode_id: 570,
        episode_number: 1,
        title: "NCOP",
        classification: :extra,
        classification_source: "tmdb",
        monitored: true,
        air_date: @past
      })

    assert old.id in Enum.map(Catalog.wanted_episodes(), & &1.id)

    stub_tmdb(s, [
      {0, [%{tmdb_episode_id: 571, episode_number: 1, title: "NCOP", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)
    refute Repo.get(Episode, old.id)

    replacement = Repo.get_by!(Episode, tmdb_episode_id: 571)
    assert replacement.classification == :extra
    assert replacement.monitored
    assert replacement.id in Enum.map(Catalog.wanted_episodes(), & &1.id)
  end

  test "a same-slot replacement preserves a disabled leaf under a monitored season" do
    s = series(:none)
    sn = season_fixture(s, %{season_number: 1, monitored: true})

    old =
      episode(sn, %{
        tmdb_episode_id: 580,
        episode_number: 1,
        monitored: false,
        air_date: @past
      })

    refute old.id in Enum.map(Catalog.wanted_episodes(), & &1.id)

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 581, episode_number: 1, title: "Replacement", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)
    refute Repo.get(Episode, old.id)

    replacement = Repo.get_by!(Episode, tmdb_episode_id: 581)
    refute replacement.monitored
    refute replacement.id in Enum.map(Catalog.wanted_episodes(), & &1.id)
  end

  test "preserves a vanished row that owns a file" do
    s = series(:all)
    sn = season(s, 1)
    keep = episode(sn, %{tmdb_episode_id: 561, episode_number: 1})
    gone = episode(sn, %{tmdb_episode_id: 562, episode_number: 2, file_path: "/lib/gone.mkv"})

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 561, episode_number: 1, title: "Kept", air_date: @past}]}
    ])

    assert {:ok, _} = Catalog.refresh_series(s)
    assert Repo.get!(Episode, gone.id).file_path == "/lib/gone.mkv"
    assert Repo.get!(Episode, keep.id).title == "Kept"
  end

  test "preserves a vanished row with a manual coordinate" do
    s = series(:all)
    sn = season(s, 1)
    gone = episode(sn, %{tmdb_episode_id: 563, episode_number: 1})

    coordinate =
      episode_coordinate_fixture(
        s,
        %{
          source: "manual",
          scheme: "absolute",
          namespace: "manual",
          canonical_value: "99",
          precedence: :manual
        },
        [gone.id]
      )

    membership_id = hd(coordinate.memberships).id
    stub_tmdb(s, [{1, []}])

    assert {:ok, _} = Catalog.refresh_series(s)
    assert Repo.get!(Episode, gone.id)
    assert Repo.get!(EpisodeCoordinateMembership, membership_id)
  end

  test "a TMDB failure returns the error and writes nothing" do
    s = series(:all)
    sn = season(s, 1)
    ep = episode(sn, %{tmdb_episode_id: 570, episode_number: 1, title: "Original"})

    expect(Cinder.Catalog.TMDBMock, :get_series, fn _ -> {:error, :timeout} end)

    assert {:error, :timeout} = Catalog.refresh_series(s)
    assert Repo.get!(Episode, ep.id).title == "Original"
  end

  test "backfills the series row (tvdb_id/title/year/poster) from TMDB, preserving monitor fields" do
    s = series(:future, %{tvdb_id: nil, title: "Old", monitored: true, monitor_strategy: :future})
    season(s, 1)

    stub_tmdb(s, [{1, []}], %{tvdb_id: 555, title: "New", year: 2021, poster_path: "/n.jpg"})

    assert {:ok, _} = Catalog.refresh_series(s)

    r = Repo.get!(Series, s.id)
    assert r.tvdb_id == 555
    assert r.title == "New"
    assert r.year == 2021
    assert r.poster_path == "/n.jpg"
    assert r.monitor_strategy == :future
    assert r.monitored
  end

  test "refreshes original_language from TMDB but preserves the user's preferred_language" do
    s = series(:future, %{original_language: "en", preferred_language: "french"})
    season(s, 1)

    stub_tmdb(s, [{1, []}], %{original_language: "ja"})

    assert {:ok, _} = Catalog.refresh_series(s)

    r = Repo.get!(Series, s.id)
    assert r.original_language == "ja"
    assert r.preferred_language == "french"
  end

  test "a preserved vanished blocker is logged once and the matched row is restored" do
    s = series(:all)
    sn = season(s, 1)
    a = episode(sn, %{tmdb_episode_id: 3, episode_number: 1})
    b = episode(sn, %{tmdb_episode_id: 4, episode_number: 2, file_path: "/lib/b.mkv"})

    stub_tmdb(s, [
      {1, [%{tmdb_episode_id: 3, episode_number: 2, title: "A", air_date: @past}]}
    ])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Catalog.refresh_series(s)
      end)

    assert Repo.get!(Episode, a.id).episode_number == 1
    assert Repo.get!(Episode, b.id).episode_number == 2
    assert log =~ "series #{s.id}"
    assert length(Regex.scan(~r/preserved episode #{b.id} blocks/, log)) == 1
  end

  # An episode's `updated_at` is the TV sweep's search clock: the poller's retry spacing and the
  # Rehunter's cooldown (`EpisodeSearch.rehunt_parked_episodes/1`) both read it. The Refresher
  # runs at every boot and every 12 h by default, and prod boots on every merge, so a refresh
  # that stamped it kept each parked episode it rewrote younger than the 24 h cooldown, and the
  # rehunt never reached those episodes.
  describe "a refresh keeps the search clock" do
    @two_days_ago DateTime.add(DateTime.utc_now(:second), -2 * 86_400)

    defp park_search(episode) do
      Repo.update_all(from(e in Episode, where: e.id == ^episode.id),
        set: [search_attempts: Catalog.search_budget(), updated_at: @two_days_ago]
      )

      Repo.get!(Episode, episode.id)
    end

    defp assert_rehunted(episode) do
      cutoff = DateTime.add(DateTime.utc_now(:second), -86_400)
      assert Catalog.EpisodeSearch.rehunt_parked_episodes(cutoff) == 1
      assert Repo.get!(Episode, episode.id).search_attempts == 0
    end

    test "on a matched episode a preserved vanished row sends back to its own slot" do
      s = series(:all)
      sn = season(s, 1)
      a = park_search(episode(sn, %{tmdb_episode_id: 703, episode_number: 1, air_date: @past}))
      episode(sn, %{tmdb_episode_id: 704, episode_number: 2, file_path: "/lib/b.mkv"})

      stub_tmdb(s, [
        {1, [%{tmdb_episode_id: 703, episode_number: 2, title: "A", air_date: @past}]}
      ])

      assert {:ok, _} = Catalog.refresh_series(s)

      r = Repo.get!(Episode, a.id)
      assert r.episode_number == 1
      assert r.updated_at == @two_days_ago
      assert_rehunted(a)
    end
  end
end
