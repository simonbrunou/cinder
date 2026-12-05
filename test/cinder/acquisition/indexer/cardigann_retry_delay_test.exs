defmodule Cinder.Acquisition.Indexer.CardigannRetryDelayTest do
  # The one retry after a 502 inside a Cardigann request's slot waits the longer of
  # `retry_delay_ms` (10 ms in the test env, 300 ms in the 2 s control) and the definition's
  # `requestDelay` above 2 s (#1772), through the real `Cinder.Acquisition.IndexerSource.Native`,
  # on `Cinder.CardigannFixtures` definitions behind the `Cinder.CardigannStub` plug: a search
  # page, a page under a login session, a redirect hop and the per-indexer Test. The cases wait
  # out real delays of 2.5 s and 5 s.
  #
  # Not async: Native's clock and the retry delay are global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.Indexer
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)

    # The lease keeps the slot's `requestDelay` gap for this indexer id, which the next test's
    # indexer reuses: a fresh lease starts with none.
    on_exit(fn ->
      :ok = Supervisor.terminate_child(Cinder.Supervisor, Native.Lease)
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

  test "a search page's retry after a 502 waits a requestDelay of 5 s" do
    indexer = nyaa!("5")
    answering([{502, ""}, nyaa_page(frieren())])

    assert {:ok, [row], report} = Native.search_tv_query("frieren", categories: [5070])
    assert row.title == "[Group] Frieren - 01 [1080p]"
    assert outcomes(report) == %{indexer.id => :asked}
    assert {["/", "/"], [gap]} = arrivals()
    assert gap >= 5_000
  end

  # `retry_delay_ms` at 300 ms: a retry spaced by the 2 s `requestDelay` would come 2 s later.
  test "a requestDelay of 2 s sends the retry after retry_delay_ms, sooner than 2 s" do
    ConfigCase.put_env(Indexer, retry_delay_ms: 300)
    nyaa!("2")
    answering([{502, ""}, nyaa_page(frieren())])

    assert {:ok, [_row], _report} = Native.search_tv_query("frieren", categories: [5070])
    assert {["/", "/"], [gap]} = arrivals()
    assert gap in 300..1_999
  end

  test "the Test's retry after a 502 waits a requestDelay of 5 s" do
    indexer = nyaa!("5")
    answering([{502, ""}, nyaa_page(frieren())])

    assert {:ok, %{outcome: :success, at: @now}} = Native.test_indexer(indexer.id)
    assert {["/", "/"], [gap]} = arrivals()
    assert gap >= 5_000
  end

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

  test "a page under a login session waits the requestDelay before its retry" do
    login = %{
      "method" => "cookie",
      "inputs" => obj([{"cookie", "{{ .Config.cookie }}"}]),
      "test" => %{"path" => "my.php", "selector" => ~s|a[href*="logout"]|}
    }

    definition =
      nyaa_like(fn definition ->
        definition
        |> Map.put("requestDelay", "2.5")
        |> Map.put("type", "private")
        |> Map.update!(
          "settings",
          &(&1 ++ [%{"name" => "cookie", "type" => "text", "label" => "Cookie"}])
        )
        |> Map.put("login", login)
      end)

    [indexer] =
      setup!([{"login.yml", definition}], [
        {"login.yml", nyaa_base(), %{"cookie" => "sid=s3ss10n"}}
      ])

    page =
      String.replace(nyaa_page(frieren()), "<body>", ~s|<body><a href="/logout.php">Log out</a>|)

    answering([{502, ""}, page])

    assert {:ok, [_row], report} = Native.search_tv_query("frieren", categories: [5070])
    assert outcomes(report) == %{indexer.id => :asked}
    assert {["/", "/"], [gap]} = arrivals()
    assert gap >= 2_500
  end

  # A 30 s requestDelay outlasts the 10 s search deadline, headroom for a loaded host: the retry
  # is never sent, the search answers at once, under half the deadline, as cut by the deadline
  # (`IndexerSource`'s moduledoc: 60 s after the search when no indexer was in backoff), and the
  # `:deadline` it records starts no failure step.
  test "a requestDelay longer than the time left sends no retry and starts no failure step" do
    ConfigCase.put_env(Native, clock: fn -> @now end, deadline_ms: 10_000)
    indexer = nyaa!("30")
    answering([{502, ""}, nyaa_page(frieren())])
    started = System.monotonic_time(:millisecond)

    assert Native.search_tv_query("frieren", categories: [5070]) ==
             {:error, {:indexers_backing_off, DateTime.add(@now, 60)}}

    assert System.monotonic_time(:millisecond) - started < 5_000
    assert {["/"], []} = arrivals()
    assert IndexerStatus.read([indexer])[indexer.id].backoff == :none
  end

  # The Test keeps #1657's rule for a request its budget cuts: a timeout failure. A 30 s
  # requestDelay outlasts the 10 s budget, so the retry is never sent and the Test ends under
  # half the budget, as `native_test_indexer_test.exs` "a search the budget cut after its caps
  # answered ends the Test as a timeout failure" pins for a 60 s `retry_delay_ms`.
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
