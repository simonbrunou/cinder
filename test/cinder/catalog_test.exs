defmodule Cinder.CatalogTest do
  use Cinder.DataCase, async: true

  import Cinder.CatalogFixtures
  import Ecto.Query
  import ExUnit.CaptureLog
  import Mox

  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, Grab, Movie, MovieLifecycle}

  setup :verify_on_exit!

  describe "retry_movie/1" do
    test "preserves the blocklist row while clearing release_title on re-queue" do
      {:ok, movie} = Catalog.add_movie(%{tmdb_id: 8200, title: "M"})

      {:ok, movie} =
        seed_movie_state(movie, %{status: :import_failed, release_title: "Bad.Release.1080p"})

      :ok = Catalog.block_release(movie, :wrong_audio_language)

      assert {:ok, %Movie{status: :requested, release_title: nil}} =
               MovieLifecycle.retry(movie)

      # The blocklist row survives the retry, keyed by movie_id (clearing it would re-grab).
      assert Catalog.blocked_release_titles(movie) == ["Bad.Release.1080p"]
    end
  end

  @attrs %{tmdb_id: 603, title: "The Matrix", year: 1999, poster_path: "/p.jpg"}

  describe "apply_confirmed_media/2,3" do
    test "a movie deleted before the fill returns :stale_entry" do
      {:ok, movie} = Catalog.add_movie(@attrs)
      Repo.delete!(movie)

      assert Catalog.apply_confirmed_media(movie, "french", :auto) == {:error, :stale_entry}
    end

    test "an already-Anime movie's Audio pick is release policy — a later request pick never fills it" do
      {:ok, movie} = Catalog.add_movie(@attrs)
      {:ok, movie} = Catalog.assign_profile(movie, profile(:movies, :anime))

      assert {:ok, updated} = Catalog.apply_confirmed_media(movie, "french")
      assert updated.preferred_language == "original"
      assert Repo.reload!(movie).preferred_language == "original"
    end
  end

  describe "set_movie_language/2" do
    test "re-queues a parked movie" do
      {:ok, movie} = Catalog.add_movie(%{tmdb_id: 7, title: "X"})
      {:ok, movie} = seed_movie_state(movie, %{status: :no_match})

      {:ok, updated} = Catalog.set_movie_language(movie, "french")

      assert updated.preferred_language == "french"
      assert updated.status == :requested
      assert updated.search_attempts == 0
    end
  end

  describe "release blocklist" do
    test "block_release_and_confirm/2 returns :error when the write is silently swallowed" do
      # A forced FK violation (the ghost's id has no movies row): the insert raises, the writer
      # catches and returns :ok, and nothing lands — exactly the case the poller must not
      # re-queue on.
      ghost = %Movie{id: 999_999, release_title: "Ghost.Release"}

      assert capture_log(fn ->
               assert :error = Catalog.block_release_and_confirm(ghost, :download_error)
             end) =~ "block_release raised:"

      assert Repo.all(BlockedRelease) == []
    end

    test "block_release/2 is a no-op on a nil release_title" do
      movie = Repo.insert!(%Movie{tmdb_id: 9002, title: "M", release_title: nil})

      assert :ok = Catalog.block_release(movie, :no_match)
      assert Catalog.blocked_release_titles(movie) == []
      assert Repo.all(BlockedRelease) == []
    end

    test "block_series_release/4 logs a scope without both a source and an id and records nothing" do
      series = series_fixture()

      for scope <- [{nil, 3}, {"native", nil}, 3] do
        log =
          capture_log(fn ->
            assert :ok = Catalog.block_series_release(series.id, "Bad.Pack", :bad_torrent, scope)
          end)

        assert log =~ "block_series_release recorded nothing for \"Bad.Pack\": indexer"
        assert log =~ inspect(scope)
      end

      assert series_rows(series.id) == []
    end
  end

  describe "manual_grab_movie/2" do
    setup do
      release = %Cinder.Acquisition.Release{
        title: "Pick",
        protocol: :torrent,
        download_url: "magnet:?x"
      }

      %{release: release}
    end

    test "an available movie goes :upgrading, preserving its file", %{release: release} do
      movie =
        movie_fixture(
          status: :available,
          file_path: "/lib/Movie (2020)/Movie (2020).mkv",
          imported_resolution: "1080p"
        )

      Cinder.Download.ClientMock |> expect(:add, fn _, _opts -> {:ok, "dl-9"} end)

      assert {:ok, up} = Catalog.manual_grab_movie(movie, release)
      assert up.status == :upgrading
      assert up.download_id == "dl-9"
      assert up.release_title == "Pick"
      assert up.file_path == "/lib/Movie (2020)/Movie (2020).mkv"
      assert up.imported_resolution == "1080p"
    end

    test "a movie deleted mid-action is rejected before add and returns :stale_entry",
         %{release: release} do
      movie = movie_fixture(status: :no_match)
      Repo.delete!(movie)

      assert Catalog.manual_grab_movie(movie, release) == {:error, :stale_entry}
    end
  end

  describe "stall reaper — recoverability + guards" do
    test "clear_stalled_blocklist is a no-op for a nil id / unknown scope" do
      assert :ok = Catalog.clear_stalled_blocklist(movie: nil)
      assert :ok = Catalog.clear_stalled_blocklist(:whatever)
    end

    test "reap_stalled_grab is a race-safe no-op if the grab was already cancelled/deleted" do
      series = series_fixture()
      season = season_fixture(series)
      ep = episode_fixture(season, %{episode_number: 3, air_date: ~D[2001-01-01]})
      {:ok, grab} = Catalog.create_grab("h-race", :torrent, [ep.id], "Dead.S01E03")

      # Simulate a concurrent user Discard/cancel: the grab row is gone before the reap runs.
      Repo.delete!(Repo.get!(Grab, grab.id))

      # The stale snapshot reaps to a clean no-op — no crash, no spurious/orphan blocklist row.
      assert {:error, :stale_grab} = Catalog.reap_stalled_grab(grab)
      assert Repo.all(BlockedRelease) == []
    end
  end

  describe "series_library_sizes/0" do
    test "omits series with nothing imported, and rows with a path but no size" do
      imported = series_fixture()
      season = season_fixture(imported)
      episode_fixture(season, %{file_path: "/tv/a.mkv", imported_size: 2_000})

      # Monitored but never grabbed — absent from the map, not zero.
      empty = series_fixture()
      episode_fixture(season_fixture(empty))

      # Pre-`imported_size` legacy row: a path with no size is excluded (documented lossiness).
      legacy = series_fixture()
      episode_fixture(season_fixture(legacy), %{file_path: "/tv/legacy.mkv"})

      # The mirror case, which pins the `file_path` predicate independently: without it this row
      # would be summed. Every other pathless fixture here is also sizeless, so the predicate
      # would otherwise be carried entirely by its `imported_size` sibling.
      sizeless_path = series_fixture()
      episode_fixture(season_fixture(sizeless_path), %{imported_size: 8_000})

      assert Catalog.series_library_sizes() == %{imported.id => 2_000}
    end
  end

  describe "localized_title/2 and localized_overview/2" do
    test "falls back for blank or missing localizations and is nil-safe" do
      movie = %Movie{
        title: "Inception",
        overview: "A thief.",
        localizations: %{"fr" => %{"title" => "", "overview" => nil}}
      }

      assert Catalog.localized_title(movie, "fr") == "Inception"
      assert Catalog.localized_overview(movie, "fr") == "A thief."
      assert Catalog.localized_title(nil, "fr") == nil
      assert Catalog.localized_overview(nil, "fr") == nil
    end
  end

  describe "dot_folder_files/0" do
    # #399: /settings surfaces titles already imported under a dot-folder so an operator can
    # act by hand — nothing here migrates a row or touches disk, so it only needs to prove the
    # read correctly identifies dot-prefixed movie AND episode paths and leaves a clean one alone.
    test "reports a movie and an episode whose stored file_path has a dot-prefixed component" do
      movie_fixture(%{
        title: ".hack//Legend of the Twilight",
        status: :available,
        file_path: "/lib/.hackLegend of the Twilight (2003) {tmdb-1}/x.mkv"
      })

      series = series_fixture(title: "Show")
      season = season_fixture(series, season_number: 1)
      episode = episode_fixture(season, episode_number: 3)

      {:ok, _} =
        Catalog.transition_episode(episode, %{file_path: "/lib/.Show (2008) {tmdb-1}/x.mkv"})

      movie_fixture(%{
        title: "Clean Title",
        status: :available,
        file_path: "/lib/Clean Title (2020) {tmdb-2}/x.mkv"
      })

      results = Catalog.dot_folder_files()
      assert length(results) == 2

      assert %{kind: :movie, title: ".hack//Legend of the Twilight"} =
               Enum.find(results, &(&1.kind == :movie))

      assert %{kind: :episode, title: "Show S01E03"} =
               Enum.find(results, &(&1.kind == :episode))
    end
  end

  defp profile(kind, handling),
    do: Enum.find(Catalog.list_profiles(kind), &(&1.handling == handling))

  defp series_rows(series_id),
    do:
      Repo.all(
        from b in BlockedRelease,
          where: b.series_id == ^series_id,
          order_by: b.id,
          select: {b.release_title, b.indexer_source, b.indexer_id}
      )
end
