defmodule Cinder.DownloadTest do
  use Cinder.DataCase, async: true

  import Mox

  alias Cinder.Catalog.Movie
  alias Cinder.Download
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  setup :verify_on_exit!

  # A raw indexer result that survives the default scorer (1080p, no size band configured).
  defp survivable_result do
    %{
      title: "Inception.2010.1080p.BluRay.x264-GRP",
      size: 8_000_000_000,
      download_url: "magnet:?xt=urn:btih:abc",
      seeders: 10
    }
  end

  test "standard movie selection never calls the additive free-text callbacks" do
    movie = movie_fixture(%{imdb_id: "tt-standard", media_profile: :standard})
    deny(Cinder.Acquisition.IndexerMock, :search_movie_query, 2)
    deny(Cinder.Acquisition.IndexerMock, :search_tv_query, 2)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt-standard", _query, _opts ->
      {:ok, [survivable_result()]}
    end)

    expect(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "standard-hash"} end)

    assert {:ok, %Movie{status: :downloading, download_id: "standard-hash"}} =
             Download.start(movie)
  end

  describe "an IMDb-scoped result naming another film (#624)" do
    @wrong_film %{
      title: "[Group] Weathering With You (2019) [1080p]",
      size: 8_000_000_000,
      download_url: "magnet:?xt=urn:btih:wrong-film",
      protocol: :torrent
    }

    test "is never grabbed by an Anime-profile movie" do
      movie =
        movie_fixture(%{
          imdb_id: "tt-anime-wrong",
          title: "Your Name",
          year: 2016,
          media_profile: :anime
        })

      expect(Cinder.Acquisition.IndexerMock, :search, fn "tt-anime-wrong" ->
        {:ok, [@wrong_film]}
      end)

      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, _opts ->
        {:ok, []}
      end)

      deny(Cinder.Download.ClientMock, :add, 2)

      assert {:ok, %Movie{status: :no_match}} = Download.start(movie)
    end
  end

  test "lazily resolves a missing imdb_id from TMDB and persists it" do
    movie = movie_fixture(%{imdb_id: nil})
    refute movie.imdb_id

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn tmdb_id ->
      assert tmdb_id == movie.tmdb_id
      {:ok, %{tmdb_id: movie.tmdb_id, imdb_id: "tt1375666"}}
    end)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1375666", _query, _opts ->
      {:ok, [survivable_result()]}
    end)

    expect(Cinder.Download.ClientMock, :add, fn _, _opts -> {:ok, "hash-2"} end)

    assert {:ok, %Movie{status: :downloading, imdb_id: "tt1375666"}} = Download.start(movie)
  end

  # Issue #195: a genuinely id-less TMDB title used to park unsearched and permanently.
  test "falls back to a free-text search when TMDB has no imdb id for the movie" do
    movie = movie_fixture(%{imdb_id: nil, year: 2010})
    expect(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:ok, %{imdb_id: nil}} end)

    expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn "Inception 2010", [] ->
      {:ok, [survivable_result()]}
    end)

    expect(Cinder.Download.ClientMock, :add, fn _, _opts -> {:ok, "hash-free-text"} end)

    assert {:ok, %Movie{status: :downloading}} = Download.start(movie)
  end

  test "returns {:error, :tmdb_unavailable} on a transient TMDB error, movie stays :requested" do
    movie = movie_fixture(%{imdb_id: nil})
    expect(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, {:tmdb_status, 503}} end)

    assert {:error, :tmdb_unavailable} = Download.start(movie)
    assert %Movie{status: :requested} = Repo.get!(Movie, movie.id)
  end
end
