defmodule Cinder.Acquisition.IndexerRetryDelayTest do
  # The wait before `Cinder.Acquisition.Indexer.request/3`'s one retry with the indexer's own
  # delay (`delay_ms:`, #1772): the longer of it and `retry_delay_ms`, and no retry when that
  # wait does not fit before the deadline. `indexer_retry_test.exs` covers the retry with no own
  # delay. Not async: the retry delay is `Cinder.Acquisition.Indexer`'s global config, which
  # these cases set.
  use ExUnit.Case, async: false

  alias Cinder.Acquisition.Indexer
  alias Cinder.ConfigCase

  defp context(left_ms), do: %{deadline_at: System.monotonic_time(:millisecond) + left_ms}

  defp retry_delay(ms), do: ConfigCase.put_env(Indexer, retry_delay_ms: ms)

  # A stub answering a 502, then 200, telling the test process the time of each request.
  defp answering do
    test_pid = self()
    left = start_supervised!({Agent, fn -> [502, 200] end})

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:request, System.monotonic_time(:millisecond)})
      status = Agent.get_and_update(left, fn [status | rest] -> {status, rest ++ [200]} end)
      Plug.Conn.send_resp(conn, status, "")
    end)

    [url: "https://indexer.example/api", plug: {Req.Test, __MODULE__}]
  end

  defp request_times do
    receive do
      {:request, at} -> [at | request_times()]
    after
      0 -> []
    end
  end

  test "an own delay longer than retry_delay_ms spaces the retry by it" do
    retry_delay(10)

    assert {:ok, %Req.Response{status: 200}} =
             Indexer.request(context(10_000), answering(), delay_ms: 600)

    assert [first, second] = request_times()
    assert (second - first) in 600..1_500
  end

  test "an own delay shorter than retry_delay_ms leaves the retry at retry_delay_ms" do
    retry_delay(600)

    assert {:ok, %Req.Response{status: 200}} =
             Indexer.request(context(10_000), answering(), delay_ms: 50)

    assert [first, second] = request_times()
    assert (second - first) in 600..1_500
  end

  test "with no own delay the retry waits retry_delay_ms" do
    retry_delay(300)

    assert {:ok, %Req.Response{status: 200}} = Indexer.request(context(10_000), answering())
    assert [first, second] = request_times()
    assert (second - first) in 300..1_200
  end

  # The 20 s own delay outlasts the 10 s left, headroom for a loaded host, while
  # `retry_delay_ms` alone would fit: the retry is never sent, and the call answers in under half
  # the time left, where waiting the deadline out would take all of it.
  test "an own delay the deadline would cut sends no retry and answers at once" do
    retry_delay(10)
    started = System.monotonic_time(:millisecond)

    assert Indexer.request(context(10_000), answering(), delay_ms: 20_000) == {:error, :deadline}
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert length(request_times()) == 1
  end

  test "retry: false sends no retry with an own delay set" do
    retry_delay(10)

    assert {:ok, %Req.Response{status: 502}} =
             Indexer.request(context(10_000), answering(), delay_ms: 5_000, retry: false)

    assert length(request_times()) == 1
  end
end
