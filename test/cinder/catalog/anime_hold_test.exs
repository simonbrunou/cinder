defmodule Cinder.Catalog.AnimeHoldTest do
  @moduledoc """
  The operator's fix lifts an anime hold at once, without waiting for a sweep to visit the title
  (#791): a profile or Audio pick change decides the hold again, and unmonitoring a series' last
  monitored episode lifts it. None of them sets a hold on a title that has none.

  The settings-save trigger is pinned in `Cinder.SettingsTest`, and the sweeps' own decision in
  `PollerTest`, `TvPollerTest` and `UpgradeHunterTest`.
  """
  # async: false: the anime defaults are global Application env.
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.CatalogFixtures
  import Cinder.ConfigCase, only: [put_config: 2]

  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, Series}
  alias Cinder.Repo

  setup :verify_on_exit!

  # Embedded subtitles required with no subtitle language set: every Anime title fails on
  # `subtitle_language_required` until the operator sets one.
  defp require_subtitles!, do: put_config(:anime_preferences, embedded_subtitle_mode: :require)

  defp held(title, reason), do: anime_hold_fixture(title, reason)
  defp hold(title), do: Repo.reload!(title).anime_hold_reason

  describe "a profile or Audio pick change" do
    test "a fix that leaves the preferences failing keeps the hold or names the new reason" do
      require_subtitles!()

      series =
        held(
          series_fixture(%{media_profile: :anime, preferred_language: "dual"}),
          "original_language_required"
        )

      movie = held(movie_fixture(%{media_profile: :anime}), "subtitle_language_required")

      # French audio resolves, then the subtitle requirement fails.
      assert {:ok, %Series{anime_hold_reason: "subtitle_language_required"}} =
               Catalog.set_series_language(series, "french")

      assert {:ok, %Movie{anime_hold_reason: "subtitle_language_required"}} =
               Catalog.set_movie_language(movie, "french")

      assert hold(series) == "subtitle_language_required"
      assert hold(movie) == "subtitle_language_required"
    end
  end
end
