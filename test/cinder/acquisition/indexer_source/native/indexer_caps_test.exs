defmodule Cinder.Acquisition.IndexerSource.Native.IndexerCapsTest do
  # The caps table Native owns (#1652), read and written apart from any HTTP: the fetch is a
  # function the test hands in. The request planner's tests (`Cinder.Acquisition.Indexer.NewznabTest`)
  # cover the 7-day bound and the config_version check through real caps requests.
  #
  # Not async: the table's clock is Native's global config.
  use Cinder.DataCase, async: false

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerCaps
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @caps %{
    "modes" => %{"search" => ["q"], "tv-search" => ["q", "season"]},
    "categories" => [
      %{"id" => 2000, "name" => "Movies", "subcats" => []},
      %{"id" => 5000, "name" => "TV", "subcats" => [%{"id" => 5070, "name" => "TV/Anime"}]}
    ],
    "limits" => %{"max" => 100, "default" => nil}
  }

  setup do
    now = ~U[2026-11-26 12:00:00Z]
    ConfigCase.put_env(Native, clock: fn -> now end)

    {:ok, indexer} =
      Indexers.create(nil, %{
        name: "Indexer",
        type: :newznab,
        base_url: "https://indexer.example",
        api_path: "/api"
      })

    %{indexer: indexer, now: now}
  end

  defp fetch(answer) do
    test_pid = self()

    fn ->
      send(test_pid, :fetched)
      answer
    end
  end

  describe "read/3" do
    test "a slot that answers an error without running the read answers it and stores nothing",
         %{indexer: indexer} do
      held_back = fn _held -> {:error, {:skipped, :deadline}} end

      assert IndexerCaps.read(indexer, fetch({:ok, @caps}), held_back) ==
               {:error, {:skipped, :deadline}}

      refute_received :fetched
      refute Repo.get(IndexerCaps, indexer.id)
    end
  end
end
