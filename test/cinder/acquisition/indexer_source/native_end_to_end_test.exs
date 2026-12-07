defmodule Cinder.Acquisition.IndexerSource.NativeEndToEndTest do
  # End to end through the real `Cinder.Acquisition.IndexerSource.Native` (#1653, #1624 point 3):
  # configured Newznab and Torznab indexers behind the `Cinder.NewznabStub` plug
  # (`Cinder.NewznabFixtures.route/1`), the adapter map `config/config.exs` registers, and each
  # search's public entry with `indexer_source: Native`. It covers one link from two torrent
  # indexers through the two TV merges.
  #
  # Not async: Native's clock and the caps table's clock are Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures

  alias Cinder.Acquisition
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.ReleaseJudge
  alias Cinder.Catalog.Series
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @now ~U[2026-11-26 12:00:00Z]
  @opts [indexer_source: Native]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  # --- the search contexts ---

  defp season_context(attrs \\ []) do
    Map.merge(
      %{
        series: %Series{tvdb_id: 123, title: "The Office"},
        season_number: 1,
        episode_count: 30,
        episodes: [%{id: 25, episode_number: 25, state: :wanted}],
        native_seasons: MapSet.new([1]),
        mappings: []
      },
      Map.new(attrs)
    )
  end

  defp anime_series_context do
    %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      episodes: [%{id: 11, season_number: 1, episode_number: 1}],
      mappings: [
        %{
          identity: %{
            source: "fixture",
            scheme: "standard",
            namespace: "fixture",
            canonical_value: "S01E01"
          },
          precedence: :manual,
          episode_ids: [11],
          evidence: %{"kind" => "fixture"}
        }
      ]
    }
  end

  # --- the release names ---

  @season "The.Office.S01E25.1080p.WEB-DL-GRP"
  @episode "[Group] Show S01E01 [1080p]"

  # --- one link from two torrent indexers ---

  # Two Torznab indexers answering `link` to every search with `title`; the second's credentials
  # version is raised so each indexer's provenance differs.
  defp two_torrent_indexers(title, link) do
    first = indexer!(:torznab, "t1.example", %{name: "First"})
    second = indexer!(:torznab, "t2.example", %{name: "Second"})

    {:ok, _row} =
      Indexers.update(nil, second.id, second.lock_version, %{}, %{"api_key" => "rotated-key-01"})

    {:ok, second} = Indexers.fetch_with_secrets(second.id)
    assert first.credentials_version != second.credentials_version

    answer = fn _conn, query ->
      if query["t"] == "caps",
        do: :default,
        else: rss([item(title, link, size: 2_000_000_000)])
    end

    route(%{"t1.example" => answer, "t2.example" => answer})
    {first, second}
  end

  defp provenance(%ReleaseJudge{rows: rows}) do
    rows
    |> Enum.map(fn %{release: r} ->
      {r.download_url, r.indexer_id, r.indexer_name, r.indexer_source, r.credentials_version,
       r.download_url_origin}
    end)
    |> Enum.sort()
  end

  defp expected(indexers, url, origins) do
    indexers
    |> Enum.zip(origins)
    |> Enum.map(fn {indexer, origin} ->
      {url, indexer.id, indexer.name, "native", indexer.credentials_version, origin}
    end)
    |> Enum.sort()
  end

  @magnet "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=release"

  describe "one link from two torrent indexers" do
    test "a magnet through a standard season keeps each indexer's provenance" do
      {first, second} = two_torrent_indexers(@season, {:magnet, @magnet})

      assert {:ok, judged} = Acquisition.judge_season(season_context(), [25], @opts)
      assert provenance(judged) == expected([first, second], @magnet, [nil, nil])
    end

    test "a magnet through an anime episode search keeps each indexer's provenance" do
      {first, second} = two_torrent_indexers(@episode, {:magnet, @magnet})

      assert {:ok, judged, false} =
               Acquisition.judge_anime_episodes(anime_series_context(), [11], @opts)

      assert provenance(judged) == expected([first, second], @magnet, [nil, nil])
    end
  end
end
