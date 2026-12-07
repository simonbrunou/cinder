defmodule Cinder.CatalogMetadataTest do
  use Cinder.DataCase, async: false

  import Ecto.Query
  import Mox
  import Cinder.CatalogFixtures

  alias Cinder.Catalog
  alias Cinder.Catalog.Movie

  @moduletag :capture_log

  setup :verify_on_exit!

  @details %{
    title: "Inception",
    year: 2010,
    poster_path: "/p.jpg",
    imdb_id: "tt1375666",
    original_language: "en",
    overview: "A thief who steals corporate secrets through dream-sharing.",
    runtime: 148,
    genres: ["Action", "Science Fiction"],
    vote_average: 8.4,
    release_date: ~D[2010-07-16]
  }

  describe "enrich_movie/1" do
    test "a partial localization entry merges field-wise, never clobbering stored fields" do
      movie = movie_fixture()

      {1, _} =
        Repo.update_all(
          from(m in Movie, where: m.id == ^movie.id),
          set: [localizations: %{"fr" => %{"title" => "Ancien", "overview" => "Résumé"}}]
        )

      details =
        @details
        |> Map.put(:tmdb_id, movie.tmdb_id)
        |> Map.put(:localizations, %{"fr" => %{"title" => "Nouveau", "overview" => nil}})

      expect(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:ok, details} end)

      enriched = Catalog.enrich_movie(Repo.get!(Movie, movie.id))

      assert enriched.localizations == %{"fr" => %{"title" => "Nouveau", "overview" => "Résumé"}}
    end

    test "returns the row unchanged when TMDB errors, so the page still renders" do
      movie = movie_fixture()
      expect(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, :timeout} end)

      assert Catalog.enrich_movie(movie) == movie
      assert is_nil(Repo.get!(Movie, movie.id).vote_average)
    end

    test "preserves updated_at so a read (page view) doesn't reorder the Recent slice" do
      movie = movie_fixture()
      past = ~U[2020-01-01 00:00:00Z]

      {1, _} =
        Repo.update_all(from(m in Movie, where: m.id == ^movie.id), set: [updated_at: past])

      movie = Repo.get!(Movie, movie.id)

      details = Map.put(@details, :tmdb_id, movie.tmdb_id)
      expect(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:ok, details} end)

      enriched = Catalog.enrich_movie(movie)

      assert enriched.overview =~ "thief", "metadata was still written"

      assert Repo.get!(Movie, movie.id).updated_at == past,
             "updated_at must not bump on a backfill"
    end
  end
end
