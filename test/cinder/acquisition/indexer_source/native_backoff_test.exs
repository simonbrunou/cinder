defmodule Cinder.Acquisition.IndexerSource.NativeBackoffTest do
  # What a search through the real `Cinder.Acquisition.IndexerSource.Native` does with the
  # backoff state (#1654): configured Newznab indexers behind the `Cinder.NewznabStub` plug
  # (`Cinder.NewznabFixtures.route/1`), whose stub tells the test process of every request, so a
  # skipped indexer shows as a request that never came. Every expected time is a literal.
  #
  # Not async: Native's clock, its deadline and the retry delay are global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures
  import Mox

  alias Cinder.Acquisition.IndexerAdapterMock
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase
  alias Cinder.Test.HeldPool

  setup :verify_on_exit!

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    {:ok, clock} = Agent.start_link(fn -> @now end)
    ConfigCase.put_env(Native, clock: fn -> Agent.get(clock, & &1) end)
    %{clock: clock}
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  defp status(indexer), do: IndexerStatus.read([indexer])[indexer.id]

  defp healthy_route,
    do: fn _conn, query ->
      if query["t"] == "movie",
        do: rss([item("Healthy", {:nzb, "https://ok.example/1"})]),
        else: :default
    end

  # Every request the stub got for `host` so far, caps included.
  defp requests(host) do
    receive_requests([])
    |> Enum.filter(fn {request_host, _query} -> request_host == host end)
  end

  defp receive_requests(acc) do
    receive do
      {:newznab_request, host, query} -> receive_requests([{host, query} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "rejected credentials" do
    for {name, answer} <- [
          {"code 100", {200, [], error(100, "Incorrect user credentials")}},
          {"code 101", {200, [], error(101, "Account suspended")}},
          {"code 102", {200, [], error(102, "Insufficient privileges")}},
          {"code 910", {200, [], error(910, "API disabled")}},
          {"HTTP 401", {401, [], ""}}
        ] do
      @answer answer

      test "#{name}: the next search sends the indexer no request and reports it failed" do
        rejected = indexer!(:newznab, "bad.example")
        healthy = indexer!(:newznab, "ok.example")

        route(%{
          "bad.example" => fn conn, query ->
            if query["t"] == "caps", do: :default, else: respond(conn, @answer)
          end,
          "ok.example" => healthy_route()
        })

        assert {:ok, [_row], first} = Native.search("tt0133093")
        assert outcomes(first)[rejected.id] == {:failed, :rejected_credentials}
        assert %{credentials_rejected: true, backoff_until: nil} = status(rejected)
        _drained = requests("bad.example")

        assert {:ok, [%{title: "Healthy"}], report} = Native.search("tt0133093")

        assert outcomes(report) == %{
                 rejected.id => {:failed, :rejected_credentials},
                 healthy.id => :asked
               }

        assert Report.incomplete?(report)
        refute_received {:newznab_request, "bad.example", _query}
        # The control: the healthy indexer's stub reported its request in the same search.
        assert_received {:newznab_request, "ok.example", %{"t" => "movie"}}
      end
    end

    test "with every indexer rejected, the search answers no indexer answered, not a hold" do
      rejected = indexer!(:newznab, "bad.example")
      route(%{"bad.example" => fn _conn, _query -> {401, ""} end})

      assert {:error, {:no_indexer_answered, _report}} = Native.search("tt0133093")

      assert {:error, {:no_indexer_answered, report}} = Native.search("tt0133093")
      assert outcomes(report) == %{rejected.id => {:failed, :rejected_credentials}}
    end
  end

  describe "a database error while recording" do
    test "leaves a crashed search reported as crashed" do
      ConfigCase.put_env(:indexer_adapters, %{newznab: IndexerAdapterMock})
      indexer = indexer!(:newznab, "crash.example")

      stub(IndexerAdapterMock, :search, fn _indexer, _query, _context ->
        Repo.query!("DROP TABLE native_indexer_status")
        raise "boom"
      end)

      {result, _log} = ExUnit.CaptureLog.with_log(fn -> Native.search("tt0133093") end)
      assert {:error, {:no_indexer_answered, report}} = result
      assert outcomes(report) == %{indexer.id => {:failed, :crashed}}
    end
  end

  describe "a dropped pool checkout in a search process" do
    test "logs the indexer id and the error's module, never its message" do
      ConfigCase.put_env(:indexer_adapters, %{newznab: IndexerAdapterMock})
      indexer = indexer!(:newznab, "held.example")
      held = HeldPool.start!()
      test = self()

      stub(IndexerAdapterMock, :search, fn indexer, _query, _context ->
        Repo.put_dynamic_repo(held)

        try do
          IndexerStatus.read([indexer])
        rescue
          error ->
            send(test, {:raised, error})
            reraise error, __STACKTRACE__
        end
      end)

      {_result, log} =
        ExUnit.CaptureLog.with_log([format: "$message\n"], fn -> Native.search("tt0133093") end)

      assert_received {:raised, %DBConnection.ConnectionError{message: message}}
      # The positive control: the message holds words the log must not.
      assert message =~ "dropped from queue"

      # The whole log, so no part of the message can follow the module's name on any line.
      assert log ==
               "native search of indexer #{indexer.id} ended on DBConnection.ConnectionError\n"

      refute log =~ "dropped from queue"
    end

    test "fails the indexer as database_unavailable through every seam call that searches" do
      ConfigCase.put_env(:indexer_adapters, %{newznab: IndexerAdapterMock})
      indexer = indexer!(:newznab, "held.example")
      before = timed_out_row!(indexer)
      held = HeldPool.start!()

      stub(IndexerAdapterMock, :search, fn indexer, _query, _context ->
        dropped_read(held, indexer)
      end)

      calls = [
        search: fn -> Native.search("tt0133093") end,
        search_movie: fn -> Native.search_movie("tt0133093", "The Matrix 1999", []) end,
        search_movie_query: fn -> Native.search_movie_query("The Matrix", []) end,
        search_tv_query: fn -> Native.search_tv_query("Show", []) end,
        search_tv: fn -> Native.search_tv(81_189, "Show", 1) end,
        search_ebook: fn -> Native.search_ebook("Author", "Title", []) end,
        search_ebook_query: fn -> Native.search_ebook_query("Title", []) end,
        search_audiobook: fn -> Native.search_audiobook("Author", "Title", []) end,
        search_audiobook_query: fn -> Native.search_audiobook_query("Title", []) end,
        search_run: fn ->
          Native.search_run({:search, "tt0133093"}, %{
            only: [indexer.id],
            budget: fn _id -> :ok end
          })
        end
      ]

      for {name, call} <- calls do
        {result, _log} = ExUnit.CaptureLog.with_log(call)

        assert {name, result} ==
                 {name,
                  {:error,
                   {:no_indexer_answered,
                    Report.put(
                      Report.new(),
                      {"native", indexer.id},
                      indexer.name,
                      {:failed, :database_unavailable}
                    )}}}

        assert {name, raw_row(indexer.id)} == {name, before}
      end
    end
  end

  # An adapter's search whose status read meets the pool `held`, which drops the checkout and
  # raises `DBConnection.ConnectionError`; the answer after it is never returned.
  defp dropped_read(held, indexer) do
    Repo.put_dynamic_repo(held)
    IndexerStatus.read([indexer])
    {[], :asked}
  end

  # A failure step whose backoff ended before `@now`, so the search asks the indexer, and the
  # raw row it leaves.
  defp timed_out_row!(indexer) do
    :written = IndexerStatus.record(indexer, :timeout, ~U[2026-11-26 11:58:00Z])
    assert [_row] = raw_row(indexer.id)
    raw_row(indexer.id)
  end

  defp raw_row(id) do
    %{rows: rows} =
      Repo.query!("SELECT * FROM native_indexer_status WHERE configured_indexer_id = ?", [id])

    rows
  end
end
