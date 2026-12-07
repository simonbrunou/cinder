defmodule Cinder.Download.Client.FetchErrorTest do
  @moduledoc """
  A download fetch's failure reason holds no URL (#1658): Mint's error for a request target it
  refuses quotes that target, query and key included, so `Fetch` keeps only the error's class.
  A `Req.Test` plug never reaches Mint, so this test serves the link over real HTTP.

  The `:connect_timeout` tests fetch from a listener whose accept queue is full, so the connect
  waits out its timeout (#1882).
  """
  use ExUnit.Case, async: true

  alias Cinder.Download.Client.Fetch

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
  # and the response wait keeps its 15 s default. A failure prints the result and the elapsed
  # time of the whole fetch, both hops included (#1882).
  test "a request target Mint refuses fails with its class, not the target" do
    {result, elapsed} = timed_fetch(served_origin(), connect_timeout: 10_000)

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
