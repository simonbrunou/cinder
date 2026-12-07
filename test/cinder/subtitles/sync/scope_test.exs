defmodule Cinder.Subtitles.Sync.ScopeTest do
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures

  alias Cinder.Subtitles.Sync

  test "unit_for_video_path/2 resolves an episode by a targeted query, not a full catalog scan" do
    series = series_fixture()
    season = season_fixture(series)
    target_path = "/tv/Show/Season 01/Show - S01E05.mkv"

    episode =
      episode_fixture(season, %{episode_number: 5, title: "Target", file_path: target_path})

    for n <- 1..25 do
      episode_fixture(season, %{episode_number: 10 + n, file_path: "/tv/Show/Other#{n}.mkv"})
    end

    handler = "scope-query-test-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler,
      [:cinder, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(parent, {:query, metadata.source, metadata.params})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert %{video_path: ^target_path, scopes: scopes} =
             Sync.unit_for_video_path(target_path, :tv)

    assert MapSet.member?(scopes, {:episode, episode.id})

    episode_queries = collect_queries([]) |> Enum.filter(&(&1.source == "episodes"))
    refute episode_queries == []

    for %{params: params} <- episode_queries do
      assert target_path in params
    end
  end

  test "unit_for_video_path/2 preserves every episode's scope for a shared combined-episode file" do
    series = series_fixture()
    season = season_fixture(series)
    target_path = "/tv/Show/Season 01/Show - S01E05E06.mkv"

    first =
      episode_fixture(season, %{episode_number: 5, title: "Five", file_path: target_path})

    second =
      episode_fixture(season, %{episode_number: 6, title: "Six", file_path: target_path})

    assert %{video_path: ^target_path, scopes: scopes} =
             Sync.unit_for_video_path(target_path, :tv)

    assert MapSet.member?(scopes, {:episode, first.id})
    assert MapSet.member?(scopes, {:episode, second.id})
    assert MapSet.member?(scopes, {:season, season.id})
    assert MapSet.member?(scopes, {:series, series.id})
  end

  test "unit_for_video_path/2 is nil for a path no available movie or filed episode owns" do
    refute Sync.unit_for_video_path("/lib/Nobody/Nobody.mkv", :movies)
    refute Sync.unit_for_video_path("/tv/Nobody/Nobody.mkv", :tv)
  end

  defp collect_queries(acc) do
    receive do
      {:query, source, params} -> collect_queries([%{source: source, params: params} | acc])
    after
      0 -> acc
    end
  end
end
