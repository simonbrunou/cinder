defmodule Cinder.Indexers.ProwlarrApi.HTTPTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Cinder.Indexers.ProwlarrApi.{Connection, HTTP}

  @key "prowlarr-key-5d1e0c7a"
  @connection %Connection{url: "https://media.example.com/prowlarr", api_key: @key}

  # Answers every request with `fun.(conn)` and reports it to the test process.
  defp stub(fun) do
    test_pid = self()

    Req.Test.stub(Cinder.ProwlarrApiStub, fn conn ->
      send(
        test_pid,
        {:request, conn.method, conn.host, conn.request_path, conn.query_string,
         Plug.Conn.get_req_header(conn, "x-api-key")}
      )

      fun.(conn)
    end)
  end

  defp answer(conn, status, body, content_type \\ "application/json") do
    conn
    |> Plug.Conn.put_resp_content_type(content_type, "utf-8")
    |> Plug.Conn.send_resp(status, body)
  end

  test "no error and no logged line holds the key, the URL or a body byte" do
    # The test env logs at :warning, and `with_log/2`'s level does not lower that, so these
    # modules log every level for this test: a debug line holding the key would show here.
    modules = [HTTP, Cinder.HTTPPolicy, Req.Steps, Req.Request]
    Logger.put_module_level(modules, :debug)
    on_exit(fn -> Logger.delete_module_level(modules) end)
    marker = "MARKER-77c2e1"

    answers = [
      # A 429 that echoes the key it received.
      fn conn ->
        [key] = Plug.Conn.get_req_header(conn, "x-api-key")
        answer(conn, 429, ~s({"message": "slow down #{key} #{marker}"}))
      end,
      &answer(&1, 500, marker, "text/plain"),
      &answer(&1, 302, marker, "text/plain"),
      &answer(&1, 200, "{#{marker} #{@key}"),
      &answer(&1, 200, :binary.copy(marker, 500_000)),
      &Req.Test.transport_error(&1, :econnrefused),
      &Req.Test.transport_error(&1, :timeout)
    ]

    for fun <- answers do
      stub(fun)

      {result, log} =
        with_log([level: :debug], fn -> HTTP.get(@connection, "/api/v1/indexer", []) end)

      assert {:error, _} = result
      text = inspect(result, limit: :infinity, printable_limit: :infinity) <> log

      for secret <- [@key, marker, "media.example.com", "/api/v1"] do
        refute text =~ secret, "#{inspect(secret)} in #{text}"
      end
    end
  end

  test "a connection's inspect shows no key" do
    refute inspect(@connection, limit: :infinity, printable_limit: :infinity) =~ @key
  end
end
