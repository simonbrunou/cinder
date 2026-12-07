defmodule Cinder.Download.GrabReserveTest do
  @moduledoc """
  The grab disk guard's reserve (#1587): which in-flight rows count and how much
  (`Cinder.Download.GrabReserve.bytes/0`), each automatic grab path skipping a release once the
  reserve makes the difference, and each grab path recording the size the reserve reads.
  """
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  import Cinder.CatalogFixtures
  import Cinder.ConfigCase, only: [put_env: 2]
  import Cinder.PollerHelpers, only: [stub_clean_content: 0]

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, Grab, Movie, UpgradeHunter}
  alias Cinder.Download.{GrabReserve, Intent, Poller, TvPoller}
  alias Cinder.Repo

  @moduletag :capture_log

  @four_gb 4_000_000_000
  @nine_gib 9 * 1024 * 1024 * 1024

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      for poller <- [Poller, TvPoller, UpgradeHunter],
          do: :persistent_term.erase({poller, :last_run})
    end)

    put_env(:import_roots, ["/downloads"])
    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)
    stub_clean_content()
  end

  defp disk_free!(bytes),
    do: put_env(:disk_stats_stub, {:ok, %{free_bytes: bytes, total_bytes: bytes * 10}})

  # Reports each `add` to the test process: a poller's `isolate/2` swallows a raise, so an
  # unstubbed mock cannot show that a path stayed away from the client.
  defp spy_on_add do
    test_pid = self()

    stub(Cinder.Download.ClientMock, :add, fn release, _opts ->
      send(test_pid, {:added, release.title})
      {:ok, "remote-#{System.unique_integer([:positive])}"}
    end)
  end

  defp tv_grab!(attrs \\ []) do
    Repo.insert!(
      struct(
        %Grab{
          download_id: "grab-#{System.unique_integer([:positive])}",
          download_protocol: :torrent,
          release_size: @four_gb
        },
        attrs
      )
    )
  end

  defp tv_release(title, size \\ @four_gb),
    do: %{title: title, size: size, download_url: "magnet:?x=#{title}", seeders: 20}

  defp stub_tv_search(tvdb_id, releases) do
    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn ^tvdb_id, "Show", 1 -> {:ok, releases} end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts -> {:ok, releases} end)
  end

  describe "bytes/0" do
    test "nothing in flight reserves 0" do
      assert GrabReserve.bytes() == 0
    end

    test "a TV grab reserves what its progress leaves" do
      tv_grab!(download_progress: 0.5)
      assert GrabReserve.bytes() == 2_000_000_000
    end

    test "downloading movies with no download id stay separate" do
      for _copy <- 1..2, do: movie_fixture(status: :downloading, release_size: @four_gb)
      assert GrabReserve.bytes() == 2 * @four_gb
    end
  end

  describe "the movie search" do
    test "one tick grabs only what the root can hold" do
      for {title, imdb} <- [
            {"Alpha", "tt0000001"},
            {"Bravo", "tt0000002"},
            {"Charlie", "tt0000003"}
          ] do
        {:ok, _movie} =
          Catalog.add_movie(%{
            tmdb_id: System.unique_integer([:positive]),
            title: title,
            imdb_id: imdb
          })
      end

      titles = %{"tt0000001" => "Alpha", "tt0000002" => "Bravo", "tt0000003" => "Charlie"}

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn imdb, _query, _opts ->
        {:ok,
         [
           %{
             title: "#{titles[imdb]}.2020.1080p.BluRay.x264-GRP",
             size: @four_gb,
             download_url: "magnet:?x=#{imdb}",
             seeders: 10
           }
         ]}
      end)

      spy_on_add()
      disk_free!(@nine_gib)
      start_supervised!({Poller, interval: 60_000})

      log = capture_log(fn -> assert :ok = Poller.poll() end)

      movies = Repo.all(Movie)
      assert Enum.count(movies, &(&1.status == :downloading)) == 1

      held = Enum.reject(movies, &(&1.status == :downloading))
      assert length(held) == 2
      assert Enum.all?(held, &((&1.search_attempts || 0) == 0))
      assert Repo.aggregate(Intent, :count) == 0
      assert log =~ "insufficient free disk space"
    end
  end

  describe "the upgrade hunter" do
    setup do
      put_env(UpgradeHunter, enabled: true)
      start_supervised!({UpgradeHunter, interval: 60_000})
      :ok
    end

    test "movie: skips a release only while an in-flight row's reserve makes the difference" do
      movie =
        movie_fixture(%{
          title: "Inception",
          imdb_id: "tt1375666",
          status: :available,
          file_path: "/lib/Inception/Inception.mkv",
          imported_resolution: "720p",
          imported_size: 1_000_000_000,
          imported_source: "WEBDL"
        })

      inflight = tv_grab!()

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1375666", _query, _opts ->
        {:ok, [tv_release("Inception.2010.1080p.BluRay.x264-GRP")]}
      end)

      spy_on_add()
      disk_free!(@nine_gib)

      assert :ok = UpgradeHunter.poll()
      refute_received {:added, _title}
      assert Repo.get!(Movie, movie.id).status == :available

      Repo.delete!(inflight)
      assert :ok = UpgradeHunter.poll()
      assert_received {:added, "Inception.2010.1080p.BluRay.x264-GRP"}

      assert %Movie{status: :upgrading, release_size: @four_gb} = Repo.get!(Movie, movie.id)
    end

    test "episode: skips a release only while an in-flight row's reserve makes the difference" do
      series = series_fixture(%{tvdb_id: 4242, title: "Show", monitor_strategy: :all})
      season = season_fixture(series)

      episode =
        episode_fixture(season, %{
          episode_number: 1,
          file_path: "/lib/Show/S01E01.mkv",
          imported_resolution: "720p",
          imported_size: 1_000_000_000
        })

      inflight = movie_fixture(status: :downloading, download_id: "x", release_size: @four_gb)

      stub_tv_search(4242, [tv_release("Show.S01E01.1080p.BluRay-GRP")])
      spy_on_add()
      disk_free!(@nine_gib)

      assert :ok = UpgradeHunter.poll()
      refute_received {:added, _title}
      assert Repo.get!(Episode, episode.id).grab_id == nil

      Repo.delete!(inflight)
      assert :ok = UpgradeHunter.poll()
      assert_received {:added, "Show.S01E01.1080p.BluRay-GRP"}
      assert [%Grab{release_size: @four_gb}] = Repo.all(Grab)
    end
  end
end
