defmodule Cinder.Catalog.SingleSeasonAbsoluteTest do
  # #1953: an anime series whose only regular season is season 1, with no `absolute` mapping of
  # its own, reads a release named by its title and a bare number, such as `Cowboy Bebop - 05`,
  # as that episode of season 1, in the search and in the import's preflight.
  use Cinder.DataCase, async: true

  import Cinder.CatalogFixtures

  alias Cinder.Acquisition.{Anime, Release}
  alias Cinder.Catalog
  alias Cinder.Catalog.{EpisodeCoordinate, MediaProfiles}
  alias Cinder.Download.Intent
  alias Cinder.Library.AnimePreflight
  alias Cinder.Repo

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

  defp preflight(snapshot, paths, episodes) do
    inventory =
      paths
      |> Enum.with_index(1)
      |> Enum.map(fn {path, inode} ->
        %{relative_path: path, identity: %{size: 1000, major_device: 1, inode: inode, mtime: 100}}
      end)

    grabbed =
      Enum.map(episodes, &%{id: &1.id, season_number: 1, episode_number: &1.episode_number})

    AnimePreflight.run(snapshot, inventory, grabbed)
  end

  defp assignments(result), do: Map.new(result.assignments, &{&1.relative_path, &1.episode_ids})

  test "a bare number and a numbered batch resolve to season 1 and the preflight assigns their files" do
    %{series: series, episodes: episodes, ids: ids} = bebop()
    fifth = Enum.at(episodes, 4)

    single = candidate(series, @single, ids)
    assert single.resolved_episode_ids == [fifth.id]
    assert Intent.valid_mapping_snapshot?(single.mapping_snapshot, :episode, [fifth.id])

    assert {:ok, result} = preflight(single.mapping_snapshot, [@single], [fifth])
    assert assignments(result) == %{@single => [fifth.id]}

    batch = candidate(series, @batch, ids)
    assert Enum.sort(batch.resolved_episode_ids) == Enum.sort(ids)

    assert Intent.valid_mapping_snapshot?(
             batch.mapping_snapshot,
             :episode,
             batch.resolved_episode_ids
           )

    files =
      for episode <- episodes do
        number = String.pad_leading(Integer.to_string(episode.episode_number), 2, "0")
        {"[YakuboEncodes] Cowboy Bebop - #{number} [BD 1080p].mkv", [episode.id]}
      end

    assert {:ok, result} =
             preflight(batch.mapping_snapshot, Enum.map(files, &elem(&1, 0)), episodes)

    assert assignments(result) == Map.new(files)
  end

  test "a release named by S01E05 freezes the derived mapping, so the preflight assigns an absolute-named file" do
    %{series: series, episodes: episodes, ids: ids} = bebop()
    fifth = Enum.at(episodes, 4)

    standard = candidate(series, "[SubsPlease] Cowboy Bebop S01E05 (1080p)", ids)
    assert standard.resolved_episode_ids == [fifth.id]

    file = "[SubsPlease] Cowboy Bebop - 05 (1080p).mkv"
    assert {:ok, result} = preflight(standard.mapping_snapshot, [file], [fifth])
    assert assignments(result) == %{file => [fifth.id]}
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

  test "a persisted TMDB absolute mapping wins over the derivation" do
    %{series: series, episodes: episodes, ids: ids} = bebop()
    sixth = Enum.at(episodes, 5)

    episode_coordinate_fixture(
      series,
      %{
        source: "tmdb",
        scheme: "absolute",
        namespace: "absolute-group",
        canonical_value: "5",
        precedence: :inferred
      },
      [sixth.id]
    )

    assert candidate(series, @single, ids).resolved_episode_ids == [sixth.id]
  end

  test "a saved season offset leaves the derived number pointing at its season 1 episode" do
    %{series: series, episodes: episodes, ids: ids} = bebop()
    fifth = Enum.at(episodes, 4)

    # A `:curated` offset moves S01E05 to S02E01, which retires the native code S01E05 (#987).
    episode_coordinate_fixture(
      series,
      %{
        source: "offset",
        scheme: "scene",
        namespace: "offset",
        canonical_value: "S02E01",
        precedence: :curated
      },
      [fifth.id]
    )

    assert candidate(series, @single, ids).resolved_episode_ids == [fifth.id]
  end

  test "the context persists no coordinate and the profile summary shows no absolute group" do
    # An `:auto` series, since an explicit Anime profile's summary lists no extra evidence.
    %{series: series} = bebop()
    series = series |> Ecto.Changeset.change(media_profile: :auto) |> Repo.update!()

    before = Repo.aggregate(EpisodeCoordinate, :count)
    context = Catalog.anime_series_acquisition_context(series)
    assert Enum.any?(context.mappings, &(&1.identity.scheme == "absolute"))

    refute :absolute_episode_group in Catalog.media_profile_summary(series).evidence
    assert Repo.aggregate(EpisodeCoordinate, :count) == before

    refute Enum.any?(
             MediaProfiles.acquisition_mappings(series),
             &(&1.identity.scheme == "absolute")
           )
  end
end
