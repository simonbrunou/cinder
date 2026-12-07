defmodule Cinder.Acquisition.IndexerSource.NativeTest do
  # The built-in indexer source (#1651): which configured indexers it asks, what a search returns,
  # the deadline and the heap cap.
  # Each configured indexer's type reaches a Mox mock of the per-type seam through the
  # `:indexer_adapters` map, set here per test. Not async: that map and Native's config are global.
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Cinder.Acquisition.IndexerAdapterMock
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.ConfigCase
  alias Cinder.HTTPPolicy
  alias Cinder.Indexers
  alias Cinder.Test.SilentServer

  setup :verify_on_exit!

  defmodule HeapReports do
    @moduledoc false
    # A `:logger` handler that tells the test process when the VM reports a heap kill.
    def log(%{msg: {format, _args}}, %{config: pid}) when is_list(format) do
      if :string.find(format, ~c"maximum heap size reached") != :nomatch,
        do: send(pid, :heap_report)

      :ok
    end

    def log(_event, _config), do: :ok
  end

  setup do
    ConfigCase.put_env(:indexer_adapters, %{})
    ConfigCase.put_env(Native, [])
    :ok
  end

  defp adapters(map), do: ConfigCase.put_env(:indexer_adapters, map)
  defp native_config(config), do: ConfigCase.put_env(Native, config)

  defp indexer!(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: "Indexer #{System.unique_integer([:positive])}",
          type: :newznab,
          base_url: "https://indexer.example",
          api_path: "/api"
        },
        overrides
      )

    {:ok, row} = Indexers.create(nil, attrs, %{"api_key" => "nzb-key-0123456789"})
    row
  end

  defp row(title, origin, extra \\ %{}) do
    Map.merge(
      %{
        title: title,
        download_url: "https://indexer.example/dl/#{title}",
        protocol: :usenet,
        query_origins: [origin]
      },
      extra
    )
  end

  # Answers each indexer by id from `by_id`: `{rows, outcome}` or a function of the context.
  defp answer_by_id(mock, by_id) do
    stub(mock, :search, fn indexer, _query, context ->
      case Map.fetch!(by_id, indexer.id) do
        fun when is_function(fun, 1) -> fun.(context)
        answer -> answer
      end
    end)
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  describe "what a search returns" do
    setup do
      adapters(%{newznab: IndexerAdapterMock})
      %{a: indexer!(%{priority: 1}), b: indexer!(%{priority: 2})}
    end

    test "with one not asked and one cut by the deadline: backing off" do
      solver = indexer!(%{flaresolverr: true})
      native_config(clock: fn -> ~U[2026-11-25 12:00:00Z] end)

      stub(IndexerAdapterMock, :search, fn _indexer, _query, _context ->
        {[], {:failed, :deadline}}
      end)

      assert {:error, {:indexers_backing_off, ~U[2026-11-25 12:01:00Z]}} = Native.search("tt1")
      assert solver.flaresolverr
    end

    test "with an answer outside the contract: that indexer crashed", %{a: a, b: b} do
      answer_by_id(IndexerAdapterMock, %{
        a.id => {[row("x", :id_scoped)], {:failed, :not_a_reason}},
        b.id => {[row("ok", :id_scoped)], :asked}
      })

      assert {:ok, [%{title: "ok"}], report} = Native.search("tt0000001")
      assert outcomes(report)[a.id] == {:failed, :crashed}
    end

    test "with an adapter that raises: that indexer crashed, and nothing logs the message",
         %{a: a, b: b} do
      answer_by_id(IndexerAdapterMock, %{
        a.id => fn _context ->
          raise "GET https://indexer.example/api?apikey=leaked-key failed"
        end,
        b.id => {[row("ok", :id_scoped)], :asked}
      })

      {result, log} = with_log(fn -> Native.search("tt0000001") end)

      assert {:ok, [%{title: "ok"}], report} = result
      assert outcomes(report)[a.id] == {:failed, :crashed}
      assert log =~ "native search of indexer #{a.id} ended on error"
      refute log =~ "leaked-key"
      refute inspect(result) =~ "leaked-key"
    end
  end

  describe "the deadline" do
    setup do
      adapters(%{newznab: IndexerAdapterMock})
      :ok
    end

    # The adapter's request waits on a socket that never answers, under a 60 s budget of its own,
    # so only Native's kill ends the search process and only the caller's watcher ends the request
    # task. A Native that waits for the adapter fails the elapsed bound; a request task left alive
    # fails the `:DOWN` wait. The 2 s deadline is headroom for the search process to start and
    # send its request before the kill; one that starts later fails the `:search_process` read.
    test "kills a search still running one second past it, and the request it started" do
      indexer!()
      native_config(deadline_ms: 2_000)
      url = SilentServer.start!()
      test_pid = self()

      stub(IndexerAdapterMock, :search, fn _indexer, _query, _context ->
        send(test_pid, {:search_process, self()})
        HTTPPolicy.bounded_request([url: url, retry: false, receive_timeout: 60_000], 64, 60_000)
        {[], :asked}
      end)

      started_at = System.monotonic_time(:millisecond)

      {result, events} =
        Cinder.TelemetryHelpers.capture([:cinder, :http, :request_task], fn ->
          Native.search("tt0000001")
        end)

      elapsed = System.monotonic_time(:millisecond) - started_at

      assert {:error, {:indexers_backing_off, _retry_at}} = result
      assert elapsed >= 3_000
      assert elapsed < 15_000

      assert_received {:search_process, search_pid}
      refute Process.alive?(search_pid)

      assert [task_pid] =
               for({_m, %{caller: ^search_pid, task_pid: pid}} <- events, do: pid)

      ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^ref, :process, ^task_pid, _reason}, 5_000
    end
  end

  describe "a search process" do
    setup do
      adapters(%{newznab: IndexerAdapterMock})
      :ok
    end

    test "killed for its heap reads as crashed while the others answer" do
      greedy = indexer!(%{priority: 1})
      modest = indexer!(%{priority: 2})

      answer_by_id(IndexerAdapterMock, %{
        greedy.id => fn _context ->
          heap = Enum.to_list(1..20_000_000)
          {[row("never #{length(heap)}", :id_scoped)], :asked}
        end,
        modest.id => {[row("modest", :id_scoped)], :asked}
      })

      # The VM sends its heap report to the logger after the kill, so the capture waits for it:
      # a report that comes later lands in another test's capture.
      :ok = :logger.add_handler(:native_heap_report, __MODULE__.HeapReports, %{config: self()})
      on_exit(fn -> :logger.remove_handler(:native_heap_report) end)

      {result, _log} =
        with_log(fn ->
          result = Native.search("tt0000001")
          assert_receive :heap_report, 5_000
          result
        end)

      assert {:ok, [%{title: "modest"}], report} = result
      assert outcomes(report) == %{greedy.id => {:failed, :crashed}, modest.id => :asked}
    end
  end
end
