defmodule Cinder.Catalog.SceneOffsetTest do
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures
  import Ecto.Query

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, EpisodeCoordinate}
  alias Cinder.Repo

  # Monogatari-shaped tree: TMDB S1 (Bakemonogatari, 1:1), S3 (Second Season, 23 eps), S4
  # (Hanamonogatari, 5 eps). Releases number the Second Season continuously as S04, a +1 shift from
  # TMDB S3 — so `S04E05` collides with the real native Hanamonogatari S04E05.
  setup do
    series = series_fixture(%{media_profile: :anime, tvdb_id: 99, title: "Monogatari"})
    s1 = season_fixture(series, %{season_number: 1})
    s3 = season_fixture(series, %{season_number: 3})
    s4 = season_fixture(series, %{season_number: 4})

    e_s3 = for n <- 1..23, do: episode_fixture(s3, %{episode_number: n, tmdb_episode_id: 300 + n})
    for n <- 1..3, do: episode_fixture(s1, %{episode_number: n, tmdb_episode_id: 100 + n})
    for n <- 1..5, do: episode_fixture(s4, %{episode_number: n, tmdb_episode_id: 400 + n})

    %{series: series, s3: e_s3}
  end

  defp offset_coords(series) do
    Repo.all(
      from c in EpisodeCoordinate,
        where: c.series_id == ^series.id and c.source == "offset" and c.scheme == "scene",
        preload: :memberships
    )
  end

  defp offset_values(series), do: series |> offset_coords() |> Enum.map(& &1.canonical_value)

  test "clearing removes the :curated offset coords", %{series: series} do
    {:ok, _} = Catalog.save_scene_offset_coordinates(series, 3, 1)
    assert offset_coords(series) != []

    assert {:ok, _} = Catalog.save_scene_offset_coordinates(series, nil, nil)
    assert offset_coords(series) == []
  end

  test "preview flags the native collision and matches what save persists", %{series: series} do
    tree = Catalog.get_series_with_tree(series.id)
    preview = Catalog.preview_scene_offset(tree, 3, 1)

    s04 = Enum.find(preview, &(&1.scene_season == 4))
    assert s04.tmdb_season == 3
    assert s04.count == 23
    assert s04.episode_range == {1, 23}
    # S04E01..S04E05 collide with the real native Hanamonogatari episodes (TMDB S4E1..5).
    assert Enum.sort(s04.collisions) == Enum.sort(for n <- 1..5, do: Episode.code(4, n))

    s05 = Enum.find(preview, &(&1.scene_season == 5))
    assert s05.tmdb_season == 4
    assert s05.collisions == []

    {:ok, _} = Catalog.save_scene_offset_coordinates(series, 3, 1)
    assert Enum.count(offset_values(series), &String.starts_with?(&1, "S04")) == s04.count
  end

  test "an invalid offset is rejected and writes nothing", %{series: series} do
    assert {:error, :invalid_offset} = Catalog.save_scene_offset_coordinates(series, 0, 1)
    assert {:error, :invalid_offset} = Catalog.save_scene_offset_coordinates(series, 3, 0)
    assert offset_coords(series) == []

    # A shift that would derive season 0 / negative simply skips those episodes — no junk code.
    assert {:ok, _} = Catalog.save_scene_offset_coordinates(series, 1, -5)
    assert offset_coords(series) == []
    assert Catalog.preview_scene_offset(Catalog.get_series_with_tree(series.id), 0, 1) == []
  end
end
