defmodule Cinder.IssuesTest do
  use Cinder.DataCase, async: false

  import Cinder.AccountsFixtures
  import Cinder.CatalogFixtures

  alias Cinder.Issues

  # An available movie the reporting user can watch (and thus report on).
  defp available_movie(attrs \\ %{}) do
    movie_fixture(Map.merge(%{status: :available}, Map.new(attrs)))
  end

  defp available_season do
    series = series_fixture()
    season = season_fixture(series, season_number: 1)
    _episode = episode_fixture(season, file_path: "/s01e01.mkv", air_date: ~D[2001-01-01])
    {series, season}
  end

  defp report_attrs(movie, overrides \\ %{}) do
    Map.merge(
      %{target_type: "movie", target_id: movie.tmdb_id, category: "audio", detail: "no sound"},
      Map.new(overrides)
    )
  end

  describe "create_report/2 — availability gate" do
    test "rejects a movie held for verification after an upgrade" do
      user = user_fixture()
      movie = available_movie()

      Repo.update_all(from(m in Cinder.Catalog.Movie, where: m.id == ^movie.id),
        set: [status: :import_failed, verification_hold_origin: :upgrade]
      )

      assert {:error, :not_available} = Issues.create_report(user, report_attrs(movie))
    end

    test "rejects a book, which never lands on the media server" do
      user = user_fixture()
      attrs = %{target_type: "book", target_id: 1, media_kind: :ebook, category: "other"}

      assert {:error, :not_available} = Issues.create_report(user, attrs)
    end

    test "creates a report for a fully-available season" do
      user = user_fixture()
      {series, _season} = available_season()

      attrs = %{
        target_type: "season",
        target_id: series.tmdb_id,
        season_number: 1,
        category: "subtitles"
      }

      assert {:ok, report} = Issues.create_report(user, attrs)
      assert report.target_type == "season"
      assert report.season_number == 1
      assert report.title == series.title
    end
  end

  describe "resolve/2 and dismiss/2" do
    setup do
      user = user_fixture()
      admin = admin_fixture()
      movie = available_movie()
      {:ok, report} = Issues.create_report(user, report_attrs(movie))
      %{user: user, admin: admin, report: report}
    end

    test "a second admin acting on the same report is a no-op (guarded)", %{
      admin: admin,
      report: report
    } do
      other_admin = admin_fixture()

      assert {:ok, _} = Issues.resolve(report, admin)
      # The struct is now stale (:open in memory); the guarded flip matches 0 rows.
      assert {:error, :not_open} = Issues.dismiss(report, other_admin)
    end
  end
end
