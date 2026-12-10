defmodule Cinder.Catalog.SingleSeasonAbsoluteTest do
  # #1953: an anime series whose only regular season is season 1, with no `absolute` mapping of
  # its own, reads a release named by its title and a bare number, such as `Cowboy Bebop - 05`,
  # as that episode of season 1, in the search and in the import's preflight.
  use Cinder.DataCase, async: true

  import Cinder.CatalogFixtures

  alias Cinder.Acquisition.{Anime, Release}
  alias Cinder.Catalog
  alias Cinder.Download.Intent

  @single "[SubsPlease] Cowboy Bebop - 05 (1080p) [ABCDEF12].mkv"
  @batch "[YakuboEncodes] Cowboy Bebop  - 01 ~ 26 [BD 1080p 10bit][x265 HEVC][Dual Audio 5.1]"

  # Prod's Cowboy Bebop: season 1 of 26 episodes, 3 season 0 specials, no `absolute` coordinate.
  defp bebop(extra_seasons \\ []) do
    series = series_fixture(title: "Cowboy Bebop", year: 1998, media_profile: :anime)
    specials = season_fixture(series, season_number: 0)
    for n <- 1..3, do: episode_fixture(specials, episode_number: n)
    season = season_fixture(series, season_number: 1)
    episodes = for n <- 1..26, do: episode_fixture(season, episode_number: n)

    for {number, count} <- extra_seasons do
      extra = season_fixture(series, season_number: number)
      for n <- 1..count//1, do: episode_fixture(extra, episode_number: n)
    end

    %{series: series, episodes: episodes, ids: Enum.map(episodes, & &1.id)}
  end

  defp release(title) do
    Release.new(%{
      title: title,
      download_url: "magnet:?xt=urn:btih:#{Base.encode16(title)}",
      size: 1_000_000_000,
      protocol: :torrent,
      query_origins: [:free_text]
    })
  end

  defp candidate(series, title, wanted_ids) do
    context = Catalog.anime_series_acquisition_context(series)
    [candidate] = Anime.episode_candidates([release(title)], context, wanted_ids)
    candidate
  end

  test "the derived mappings are season 1's own numbers, never a special's" do
    %{series: series, episodes: [first | _] = episodes, ids: ids} = bebop()

    context = Catalog.anime_series_acquisition_context(series)

    derived = Enum.filter(context.mappings, &(&1.identity.scheme == "absolute"))

    assert derived ==
             Enum.map(episodes, fn episode ->
               %{
                 identity: %{
                   source: "cinder",
                   scheme: "absolute",
                   namespace: "single_season",
                   canonical_value: Integer.to_string(episode.episode_number)
                 },
                 precedence: :inferred,
                 episode_ids: [episode.id],
                 evidence: %{"kind" => "single_season_absolute"}
               }
             end)
             |> Enum.sort_by(& &1.identity.canonical_value)

    specials_ids =
      for episode <- context.episodes, episode.season_number == 0, do: episode.id

    first_release =
      candidate(series, "[SubsPlease] Cowboy Bebop - 01 (1080p)", ids ++ specials_ids)

    assert first_release.resolved_episode_ids == [first.id]
  end

  # #2110: the batch that adds the film is still a candidate for the 26 episodes; the import
  # preflight ignores its film file.
  test "a numbered batch that adds a film resolves to season 1's episodes" do
    %{series: series, ids: ids} = bebop()

    title =
      "[YakuboEncodes] Cowboy Bebop  - 01 ~ 26 + Movie [BD 1080p 10bit][x265 HEVC][Dual Audio 5.1]"

    release = candidate(series, title, ids)

    assert release.resolved_episode_ids == ids
    assert Intent.valid_mapping_snapshot?(release.mapping_snapshot, :episode, ids)
  end

  test "a second regular season derives nothing" do
    %{series: series, ids: ids} = bebop([{2, 3}])

    assert candidate(series, @single, ids).resolved_episode_ids == nil
    assert candidate(series, @batch, ids).resolved_episode_ids == nil
  end

  test "a season 2 row with no episodes yet still derives nothing" do
    %{series: series, ids: ids} = bebop([{2, 0}])

    assert candidate(series, @single, ids).resolved_episode_ids == nil
  end

  test "one regular season other than season 1 derives nothing" do
    series = series_fixture(title: "Cowboy Bebop", year: 1998, media_profile: :anime)
    season = season_fixture(series, season_number: 2)
    episodes = for n <- 1..26, do: episode_fixture(season, episode_number: n)

    assert candidate(series, @single, Enum.map(episodes, & &1.id)).resolved_episode_ids == nil
  end
end
