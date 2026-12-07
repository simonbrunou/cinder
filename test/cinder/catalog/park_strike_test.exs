defmodule Cinder.Catalog.ParkStrikeTest do
  # #1588: a TV park that blocks nothing records a park strike; the third strike for one title in
  # one series blocks that title for the series, until a manual Search clears the strikes.
  use Cinder.DataCase, async: true

  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, BlockedReleases}
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  @title "Show.S01E01.1080p.WEB-DL-GRP"

  defp strikes(series_id, title, count),
    do: Enum.each(1..count//1, fn _ -> BlockedReleases.record_park_strike!(series_id, title) end)

  describe "blocked_release_titles_for_series/2" do
    test "strikes count per series: three in another series block nothing here" do
      series = series_fixture()
      other = series_fixture()

      strikes(other.id, @title, 3)
      strikes(series.id, @title, 2)

      assert Catalog.blocked_release_titles_for_series(series.id) == []
      assert Catalog.blocked_release_titles_for_series(other.id) == [@title]
    end
  end

  describe "record_park_strike!/2" do
    test "records nothing for a nil series, a nil title or an empty title" do
      series = series_fixture()

      assert :ok = BlockedReleases.record_park_strike!(nil, @title)
      assert :ok = BlockedReleases.record_park_strike!(series.id, nil)
      assert :ok = BlockedReleases.record_park_strike!(series.id, "")

      assert Repo.all(BlockedRelease) == []
    end
  end
end
