defmodule Cinder.Download.Client.SabnzbdEnvTest do
  # The SABnzbd tests that change the `Cinder.Download.Client.Sabnzbd` application env key.
  # Each test's `Cinder.ConfigCase.put_config/2` puts its own `req_options` list in that
  # process-global key, in place of the test config's list, until the test exits. Async modules
  # such as `Cinder.Download.Client.FetchContractTest` read the key at each request. While the
  # 20 MiB test, then in the async `SabnzbdTest`, held its adapter there, `FetchContractTest`'s
  # stub saw no SABnzbd request (#1816). So these tests run from an `async: false` module, as
  # docs/agents/testing.md says.
  use ExUnit.Case, async: false

  alias Cinder.ConfigCase
  alias Cinder.Download.Client.{Fetch, Sabnzbd}
  alias Cinder.NzbFixture

  # Req's `run_plug` step parses a multipart body before a `plug:` stub runs and refuses one whose
  # parts pass 8,000,000 bytes (docs/agents/testing.md), so SABnzbd's side here is a Req adapter
  # function, which reads the posted body as it is.
  test "add/1 fetches an NZB of exactly the 20 MiB cap and posts all of it to SABnzbd" do
    test_pid = self()
    nzb = NzbFixture.padded(20 * 1024 * 1024)

    sabnzbd = fn request ->
      body = request.body |> Enum.to_list() |> IO.iodata_to_binary()
      send(test_pid, {:addfile, request.method, request.url.path, String.contains?(body, nzb)})

      response =
        Req.Response.new(status: 200, body: ~s({"nzo_ids": ["nzo-big"]}))
        |> Req.Response.put_header("content-type", "application/json")

      {request, response}
    end

    ConfigCase.put_config(Sabnzbd, req_options: [adapter: sabnzbd, retry: false])
    Req.Test.stub(Cinder.SabnzbdStub, fn conn -> Req.Test.text(conn, nzb) end)

    assert {:ok, "nzo-big"} =
             Sabnzbd.add(%{download_url: "https://indexer.example/big.nzb"},
               fetch: &Fetch.bytes/3
             )

    assert_received {:addfile, :post, "/api", true}
  end

  test "add/1 does not retry a transient failure (no duplicate downloads)" do
    # These `req_options` drop the test config's `retry: false`. Req's default resends no POST,
    # so this test fails when the addfile path sets a retry mode that resends a POST: with
    # `retry: :transient` a 503 on the side-effecting POST is retried 3 times, and each resend can
    # queue the job again.
    ConfigCase.put_config(Sabnzbd, req_options: [plug: {Req.Test, Cinder.SabnzbdStub}])
    test_pid = self()

    Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
      case conn.request_path do
        "/api" ->
          send(test_pid, :add_called)
          conn |> Plug.Conn.put_status(503) |> Req.Test.text("busy")

        _ ->
          Req.Test.text(conn, NzbFixture.minimal())
      end
    end)

    assert {:error, {:sabnzbd_status, 503}} =
             Sabnzbd.add(%{download_url: "http://x/nzb"}, fetch: &Fetch.bytes/3)

    assert_received :add_called
    refute_received :add_called
  end

  # The test config's `req_options` set `retry: false`, so this test sets only the plug: Req would
  # otherwise retry a GET that answers 503 with no `retry-after` header three times, 1, 2 and 4 s
  # apart (#1429).
  test "status/1 sends one request to a server that answers 503" do
    test_pid = self()
    ConfigCase.put_config(Sabnzbd, req_options: [plug: {Req.Test, Cinder.SabnzbdStub}])

    Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
      send(test_pid, {:request, conn.params["mode"]})
      Plug.Conn.send_resp(conn, 503, "")
    end)

    assert {:error, {:sabnzbd_status, 503}} = Sabnzbd.status("nzo-1")
    assert_received {:request, "queue"}
    refute_received {:request, _mode}
  end
end
