defmodule Cinder.Catalog.AnimeAcquisitionContextTest do
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures

  alias Cinder.Catalog
  alias Cinder.Repo

  test "omits a scene title that identifies more than one subgroup season" do
    group_id = "story-arcs"

    series =
      series_fixture(title: "Show")
      |> Ecto.Changeset.change(scene_numbering_group_id: group_id)
      |> Repo.update!()

    season = season_fixture(series, season_number: 0)
    first = episode_fixture(season, episode_number: 1)
    second = episode_fixture(season, episode_number: 2)

    assert {:ok, _alias_record} =
             Catalog.save_manual_alias(series, %{title: "Shared Arc", kind: :alternative})

    for {value, episode_id} <- [{"S01E01", first.id}, {"S02E01", second.id}] do
      episode_coordinate_fixture(
        series,
        %{
          source: "tmdb",
          scheme: "scene",
          namespace: group_id,
          canonical_value: value,
          scope_title: "Shared Arc",
          precedence: :inferred
        },
        [episode_id]
      )
    end

    assert %{scene_titles: []} = Catalog.anime_series_acquisition_context(series)
  end
end
