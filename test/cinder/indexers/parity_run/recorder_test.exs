defmodule Cinder.Indexers.ParityRun.RecorderTest do
  # The Prowlarr side's search requests go to the `Cinder.ProwlarrStub` plug of the test config.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.ParityRun.{Budget, Recorder}

  # Answers each Prowlarr search with no rows and reports its `indexerIds` to the test process.
  defp stub_prowlarr do
    test_pid = self()

    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      ids = for {"indexerIds", id} <- URI.query_decoder(conn.query_string), do: id
      send(test_pid, {:prowlarr_search, Enum.map(ids, &String.to_integer/1)})
      Req.Test.json(conn, [])
    end)
  end

  defp prowlarr_side(budget), do: %{side: :prowlarr, pids: [{11, 1}, {12, 2}], budget: budget}

  describe "record/2 on the Prowlarr side" do
    # #1963: the engine reads these ids to tell whether a Newznab or Torznab indexer was in a
    # try's fan-out, so an id the budget kept out of every request must not be among them.
    test "records the Prowlarr ids its requests carried, not an id whose indexer had no request left" do
      stub_prowlarr()
      budget = Budget.new([1, 2], 1)
      # Configured indexer 2 (Prowlarr's 12) has spent its one request.
      assert Budget.take(budget, 2) == :ok

      {value, calls, asked_ids} =
        Recorder.record(prowlarr_side(budget), fn ->
          Recorder.search_movie_query("Dune 2021", [])
        end)

      assert {:ok, []} = value
      assert [%{callback: :search_movie_query, args: ["Dune 2021", []]}] = calls
      assert_received {:prowlarr_search, [11]}
      assert asked_ids == [11]
    end

    test "a request with no id left is never sent and adds no id, and the ids of every sent request add up" do
      stub_prowlarr()
      budget = Budget.new([1, 2], 2)
      assert Budget.take(budget, 1) == :ok

      {_value, calls, asked_ids} =
        Recorder.record(prowlarr_side(budget), fn ->
          # Sent to 11 and 12; then to 12 alone; then to none.
          for _n <- 1..3, do: Recorder.search_movie_query("Dune 2021", [])
        end)

      assert length(calls) == 3
      assert_received {:prowlarr_search, [11, 12]}
      assert_received {:prowlarr_search, [12]}
      refute_received {:prowlarr_search, _ids}
      assert asked_ids == [11, 12]

      # No request sent at all records no id.
      assert {_value, [_call], []} =
               Recorder.record(prowlarr_side(budget), fn ->
                 Recorder.search_movie_query("Dune 2021", [])
               end)

      refute_received {:prowlarr_search, _ids}
    end
  end
end
