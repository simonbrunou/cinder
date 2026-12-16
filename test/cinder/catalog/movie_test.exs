defmodule Cinder.Catalog.MovieTest do
  use Cinder.DataCase, async: true

  alias Cinder.Acquisition.{Release, ReleaseJudge}
  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, TMDB}

  import Cinder.CatalogFixtures

  test "a standard movie exposes no release policy snapshot by default" do
    assert %Movie{release_policy_snapshot: nil} = movie_fixture()
  end

  test "the IMDb title guard recognizes the French original when TMDB leaves its translated title blank" do
    movie = add_french_movie("")
    assert Catalog.localized_title(movie, "fr") == "T'as pas changé"
    assert_original_matches(movie)
  end

  test "the IMDb title guard recognizes both the original and a different regional title" do
    movie = add_french_movie("Les retrouvailles")
    assert Catalog.localized_title(movie, "fr") == "Les retrouvailles"
    assert_original_matches(movie)
    regional = release("Les.Retrouvailles.2025.FRENCH.1080p.WEB")
    judged = ReleaseJudge.judge([regional], {:imdb, Catalog.movie_acquisition_context(movie)}, [])
    assert {:ok, ^regional} = ReleaseJudge.sweep_pick(judged)
  end

  defp add_french_movie(translation) do
    Req.Test.stub(Cinder.TMDBStub, fn conn ->
      Req.Test.json(conn, %{
        "id" => 1_302_848,
        "imdb_id" => "tt21068440",
        "title" => "Class Reunion",
        "original_language" => "fr",
        "original_title" => "T'as pas changé",
        "release_date" => "2025-11-05",
        "translations" => %{
          "translations" => [
            %{
              "iso_639_1" => "fr",
              "iso_3166_1" => "CA",
              "data" => %{"title" => translation, "overview" => "Résumé"}
            }
          ]
        }
      })
    end)

    assert {:ok, attrs} = TMDB.HTTP.get_movie(1_302_848)
    assert {:ok, movie} = Catalog.add_movie(attrs)
    assert Catalog.localized_title(movie, "en") == "Class Reunion"
    assert Catalog.localized_overview(movie, "fr") == "Résumé"

    movie
  end

  defp release(title) do
    Release.new(%{title: title, query_origins: [:id_scoped], size: 5_000_000_000})
  end

  defp assert_original_matches(movie) do
    original = release("Tas.pas.change.2025.FRENCH.1080p.WEB.H.264-FW")
    other = release("Autre.Film.2025.FRENCH.1080p.WEB")
    releases = [original, other]
    judged = ReleaseJudge.judge(releases, {:imdb, Catalog.movie_acquisition_context(movie)}, [])

    assert [
             %{release: ^original, verdict: :ok},
             %{release: ^other, verdict: {:rejected, :title_mismatch}}
           ] = judged.rows

    assert {:ok, ^original} = ReleaseJudge.sweep_pick(judged)
  end
end
