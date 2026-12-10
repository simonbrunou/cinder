defmodule Cinder.Acquisition.Indexer.CardigannRetryDelayTest do
  # The one retry after a 502 inside a Cardigann request's slot waits the longer of
  # `retry_delay_ms` (10 ms in the test env) and the definition's `requestDelay` above 2 s
  # (#1772), through the real `Cinder.Acquisition.IndexerSource.Native`, on
  # `Cinder.CardigannFixtures` definitions behind the `Cinder.CardigannStub` plug: a redirect hop
  # and the per-indexer Test. The redirect case waits out a real delay of 2.5 s.
  #
  # Not async: Native's clock and the Test budget are global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)

    # The lease keeps the slot's `requestDelay` gap for this indexer id, which the next test's
    # indexer reuses, and a restart of the lease alone carries it (#1771): a fresh lease over a
    # fresh carry starts with none.
    on_exit(fn ->
      :ok = Supervisor.terminate_child(Cinder.Supervisor, Native.Lease)
      :ok = Supervisor.terminate_child(Cinder.Supervisor, Native.Lease.Carry)
      {:ok, _carry} = Supervisor.restart_child(Cinder.Supervisor, Native.Lease.Carry)
      {:ok, _lease} = Supervisor.restart_child(Cinder.Supervisor, Native.Lease)
    end)
  end

  defp frieren do
    [
      %{
        title: "[Group] Frieren - 01 [1080p]",
        magnet: "magnet:?xt=urn:btih:" <> String.duplicate("1", 40),
        size: "1.4 GiB",
        date: "2026-11-25 10:30",
        cat: "1_2"
      }
    ]
  end

  defp nyaa!(delay, edit \\ & &1) do
    definition = nyaa_like(&(&1 |> Map.put("requestDelay", delay) |> edit.()))
    [indexer] = setup!([{"nyaa.yml", definition}], [{"nyaa.yml", nyaa_base(), %{}}])
    indexer
  end

  # Answers each request with the next of `answers`, the last one again once they run out, and
  # tells the test process the monotonic time of each request.
  defp answering(answers) do
    test_pid = self()
    queue = start_supervised!({Agent, fn -> answers end})

    route(%{
      "nyaa.test" => fn conn, _query ->
        send(test_pid, {:at, conn.request_path, System.monotonic_time(:millisecond)})

        Agent.get_and_update(queue, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)
      end
    })
  end

  # The paths and the gaps in milliseconds between the stub's requests, in order.
  defp arrivals do
    times = collect()
    paths = Enum.map(times, &elem(&1, 0))
    at = Enum.map(times, &elem(&1, 1))
    {paths, at |> Enum.zip(Enum.drop(at, 1)) |> Enum.map(fn {a, b} -> b - a end)}
  end

  defp collect do
    receive do
      {:at, path, at} -> [{path, at} | collect()]
    after
      0 -> []
    end
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  test "a redirect hop's retry after a 502 waits the requestDelay" do
    indexer = nyaa!("2.5", &Map.put(&1, "followredirect", true))

    answering([
      {:redirect, 302, "/results"},
      {502, ""},
      nyaa_page(frieren())
    ])

    assert {:ok, [_row], report} = Native.search_tv_query("frieren", categories: [5070])
    assert outcomes(report) == %{indexer.id => :asked}
    assert {["/", "/results", "/results"], [_redirect, gap]} = arrivals()
    assert gap >= 2_500
  end

  # The Test keeps #1657's rule for a request its budget cuts: a timeout failure. A 30 s
  # requestDelay outlasts the 10 s budget, so the retry is never sent and the Test ends under
  # half the budget.
  test "a Test whose requestDelay outlasts its budget sends no retry and ends as a timeout" do
    ConfigCase.put_env(Native, clock: fn -> @now end, test_budget_ms: 10_000)
    indexer = nyaa!("30")
    answering([{502, ""}, nyaa_page(frieren())])
    started = System.monotonic_time(:millisecond)

    assert Native.test_indexer(indexer.id) == {:ok, %{outcome: :timeout, at: @now}}
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert {["/"], []} = arrivals()
    assert %{last_failure: :timeout} = IndexerStatus.read([indexer])[indexer.id]
  end
end
