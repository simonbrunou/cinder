defmodule Cinder.Catalog.RefresherTest do
  use Cinder.DataCase, async: false

  import Mox
  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, Movie, Season, Series}
  alias Cinder.Catalog.Refresher
  alias Cinder.Requests.Request
  alias Cinder.Settings

  import Cinder.AccountsFixtures

  @localization_resync_key "localization_resync_v1"

  # The Refresher runs in its own process, so the mock must be global; shared Sandbox
  # (async: false) lets that process use the test-owned DB connection.
  setup :set_mox_global
  setup :verify_on_exit!

  # A poll stamps last-run into process-global :persistent_term (PollerSkeleton.status/0); erase it
  # so a recorded run can't bleed into another suite that reads Cinder.Jobs.statuses/0.
  setup do
    on_exit(fn -> :persistent_term.erase({Refresher, :last_run}) end)
    :ok
  end

  setup do
    stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn _ -> {:ok, []} end)
    Settings.put(@localization_resync_key, "true")
    :ok
  end

  test "logs a warning when a series' refresh fails" do
    s = Repo.insert!(%Series{tmdb_id: 8201, title: "T", monitored: true, monitor_strategy: :all})

    # A {:error, reason} short-circuits before any write — it does not raise, so isolate/2
    # wouldn't catch it. do_poll must log it explicitly.
    stub(Cinder.Catalog.TMDBMock, :get_series, fn 8201 -> {:error, :timeout} end)

    start_supervised!({Refresher, interval: 60_000})

    log = capture_log(fn -> assert :ok = Refresher.poll() end)
    assert log =~ "refresh failed"
    assert log =~ "series #{s.id}"
  end

  test "a concurrent series cancellation keeps a newly announced season unmonitored" do
    series =
      Repo.insert!(%Series{
        tmdb_id: 8301,
        title: "T",
        monitored: true,
        monitor_strategy: :all
      })

    Repo.insert!(%Season{series_id: series.id, season_number: 1, monitored: true})
    owner = self()

    expect(Cinder.Catalog.TMDBMock, :get_series, fn 8301 ->
      send(owner, {:refresh_started, self()})

      receive do
        :continue ->
          {:ok,
           %{
             tmdb_id: 8301,
             tvdb_id: nil,
             title: "T",
             year: nil,
             poster_path: nil,
             original_language: nil,
             seasons: [%{season_number: 1}, %{season_number: 2}]
           }}
      end
    end)

    stub(Cinder.Catalog.TMDBMock, :get_season, fn 8301, season_number, locale ->
      {:ok,
       %{
         season_number: season_number,
         episodes: [
           %{
             tmdb_episode_id: 83_000 + season_number,
             episode_number: 1,
             title: if(locale == "en", do: "Episode", else: ""),
             air_date: ~D[2026-07-12]
           }
         ]
       }}
    end)

    start_supervised!({Refresher, interval: 60_000})
    refresh = Task.async(fn -> Refresher.poll() end)
    assert_receive {:refresh_started, refresher_pid}
    assert {:ok, _} = Catalog.cancel_series(Repo.get!(Series, series.id), nil)
    send(refresher_pid, :continue)
    assert :ok = Task.await(refresh)

    cancelled = Repo.get!(Series, series.id)
    refute cancelled.monitored
    assert cancelled.monitor_strategy == :none

    season = Repo.get_by!(Season, series_id: series.id, season_number: 2)
    refute season.monitored
    refute Repo.get_by!(Episode, season_id: season.id, episode_number: 1).monitored
  end

  test "enriches empty movies, trims stored maps, and copies catalog localizations to requests" do
    movie = Repo.insert!(%Movie{tmdb_id: 8401, title: "Movie", localizations: %{}})

    series =
      Repo.insert!(%Series{
        tmdb_id: 8402,
        title: "Series",
        monitored: false,
        monitor_strategy: :none,
        localizations: %{
          "fr" => %{"title" => "Série"},
          "de" => %{"title" => "Serie"}
        }
      })

    request =
      Repo.insert!(%Request{
        user_id: user_fixture().id,
        target_type: "season",
        target_id: series.tmdb_id,
        season_number: 1,
        title: series.title,
        status: :pending,
        localizations: %{}
      })

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 8401 ->
      {:ok,
       %{
         tmdb_id: 8401,
         title: "Movie",
         localizations: %{"fr" => %{"title" => "Film"}}
       }}
    end)

    start_supervised!({Refresher, interval: 60_000})
    assert :ok = Refresher.poll()

    assert Repo.reload!(movie).localizations == %{"fr" => %{"title" => "Film"}}
    assert Repo.reload!(series).localizations == %{"fr" => %{"title" => "Série"}}
    assert Repo.reload!(request).localizations == %{"fr" => %{"title" => "Série"}}
  end

  test "one-time localization resync re-enriches non-empty movies before setting its flag" do
    Settings.delete(@localization_resync_key)

    movie =
      Repo.insert!(%Movie{
        tmdb_id: 8501,
        title: "Movie",
        localizations: %{"fr" => %{"title" => "Mauvais titre"}}
      })

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 8501 ->
      refute Settings.get(@localization_resync_key)

      {:ok,
       %{
         tmdb_id: 8501,
         title: "Movie",
         localizations: %{"fr" => %{"title" => "Titre français"}}
       }}
    end)

    start_supervised!({Refresher, interval: 60_000})
    assert :ok = Refresher.poll()

    assert Repo.reload!(movie).localizations == %{"fr" => %{"title" => "Titre français"}}
    assert Settings.get(@localization_resync_key) == "true"

    assert :ok = Refresher.poll()
    assert Enum.count(Settings.all(), &(&1.key == @localization_resync_key)) == 1
  end

  test "a raising TMDB during a localization backfill does not abort the tick" do
    # The shared setup marks the resync done, so enrich takes the cheap empty-map branch.
    empty_movie = Repo.insert!(%Movie{tmdb_id: 8601, title: "Boom", localizations: %{}})

    # A catalog movie whose translations a still-empty request should inherit. The copy pass runs
    # AFTER enrich in the tick, so its success proves the raising enrich pass was isolated (each
    # backfill pass is wrapped in isolate/2), not fatal to the whole tick.
    Repo.insert!(%Movie{
      tmdb_id: 8602,
      title: "Src",
      localizations: %{"fr" => %{"title" => "Fr"}}
    })

    request =
      Repo.insert!(%Request{
        user_id: user_fixture().id,
        target_type: "movie",
        target_id: 8602,
        title: "Src",
        status: :pending,
        localizations: %{}
      })

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn 8601 -> raise "boom" end)

    start_supervised!({Refresher, interval: 60_000})
    assert :ok = Refresher.poll()

    # The enrich failure was contained: the movie is still empty.
    assert Repo.reload!(empty_movie).localizations == %{}
    # …and the tick continued to the copy pass.
    assert Repo.reload!(request).localizations == %{"fr" => %{"title" => "Fr"}}
  end
end
