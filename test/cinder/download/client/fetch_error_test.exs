defmodule Cinder.Download.Client.FetchErrorTest do
  @moduledoc """
  A download fetch's failure reason holds no URL (#1658): Mint's error for a request target it
  refuses quotes that target, query and key included, so `Fetch` keeps only the error's class.
  A `Req.Test` plug never reaches Mint, so this test serves the link over real HTTP.
  """
  use ExUnit.Case, async: true

  alias Cinder.Download.Client.Fetch
  alias Cinder.Test.BoundedRequestWait

  defmodule Indexer do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    # Mint refuses a request target with a space in it, and quotes the target in its error.
    def call(%{request_path: "/1/download"} = conn, _opts) do
      conn
      |> put_resp_header("location", "/files/a b?apikey=fixture-key")
      |> send_resp(302, "")
    end
  end

  # The connect wait is 10 s, headroom for a loaded host rather than a bound no host can miss,
  # and the response wait keeps its 15 s default. A wrong result within the wait below prints
  # the result and the elapsed time of the whole fetch, both hops included (#1882).
  #
  # The fetch runs in a task awaited 45 s, headroom under ExUnit's 60 s test timeout rather than
  # a bound no host can miss. A fetch still running then fails the test with the helper's
  # message, which names each hop's request task and the stack of each one still alive (#2064).
  # When the listener start or a late test process uses more than 15 s of the 60, a stalled
  # fetch ends on ExUnit's timeout instead, with a stack that stops in
  # `BoundedRequestWait.await/3`.
  test "a request target Mint refuses fails with its class, not the target" do
    origin = served_origin()
    watch = BoundedRequestWait.watch()
    task = Task.async(fn -> timed_fetch(origin, connect_timeout: 10_000) end)
    {result, elapsed} = BoundedRequestWait.await(watch, task, 45_000)

    assert result == {:error, %Req.HTTPError{protocol: :http1, reason: :invalid_request_target}},
           "Fetch.bytes/3 returned #{inspect(result)} after #{elapsed} ms"
  end

  # `Fetch.bytes/3` on the origin's download link, with `opts` beside the fixed byte cap and
  # error tag, and the call's elapsed milliseconds.
  defp timed_fetch(origin, opts) do
    started = System.monotonic_time(:millisecond)

    result =
      Fetch.bytes(
        origin <> "/1/download",
        origin,
        [max_bytes: 1024, error_tag: :nzb_fetch_status] ++ opts
      )

    {result, System.monotonic_time(:millisecond) - started}
  end

  defp served_origin do
    server =
      start_supervised!({Bandit, plug: Indexer, scheme: :http, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end
end
