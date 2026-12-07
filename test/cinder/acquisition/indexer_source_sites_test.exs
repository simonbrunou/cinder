defmodule Cinder.Acquisition.IndexerSourceSitesTest do
  # The season seam call site of `Cinder.Acquisition`, driven through its public entry. The
  # source is `PassedIndexerMock`, passed as `indexer_source:`, while the env names `IndexerMock`
  # with no stub: a site that reads the env instead of the opt fails with
  # `Mox.UnexpectedCallError`.
  use ExUnit.Case, async: true

  import Mox

  alias Cinder.Acquisition
  alias Cinder.Acquisition.PassedIndexerMock
  alias Cinder.Catalog.Series

  setup :verify_on_exit!

  @opts [indexer_source: PassedIndexerMock]

  describe "judge_season/3" do
    defp season_context(attrs) do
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

    # Episode 25 is scene S06E01, so the season search also asks for season 6.
    defp alternate_context do
      season_context(
        mappings: [
          %{
            identity: %{
              source: "tmdb",
              scheme: "scene",
              namespace: "operator-group",
              canonical_value: "S06E01"
            },
            precedence: :inferred,
            episode_ids: [25],
            evidence: nil
          }
        ]
      )
    end

    test "still halts on the first failed season and returns its error unchanged" do
      expect(PassedIndexerMock, :search_tv, fn 123, "The Office", 1 -> {:error, :timeout} end)

      assert Acquisition.judge_season(alternate_context(), [25], @opts) == {:error, :timeout}
    end
  end
end
