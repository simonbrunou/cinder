defmodule Cinder.Subtitles.Provider.OpenSubtitlesTest do
  # async: false — the quota marker (below) is a VM-global :persistent_term that, unlike the token
  # cache, is NOT self-healing: a marker set mid-test would make a concurrent test's download/search
  # short-circuit to :quota_exceeded and fail. Only this module drives the real OpenSubtitles impl
  # (everything else uses the mock provider), so serializing it removes the race entirely.
  use ExUnit.Case, async: false

  alias Cinder.Subtitles.Provider.OpenSubtitles

  import Cinder.ConfigCase

  @quota_key {OpenSubtitles, :quota_exhausted}

  setup do
    # Isolate the global :persistent_term state (token + quota marker) between tests.
    :persistent_term.erase(@quota_key)

    on_exit(fn ->
      :persistent_term.erase({OpenSubtitles, :token})
      :persistent_term.erase(@quota_key)
    end)

    :ok
  end

  # The test config's `req_options` set `retry: false`, so this test sets only the plug: Req would
  # otherwise retry a GET that answers 503 three times, 1, 2 and 4 s apart (#1414).
  test "search/1 sends one request to a server that answers 503" do
    test_pid = self()
    put_config(OpenSubtitles, req_options: [plug: {Req.Test, Cinder.OpenSubtitlesStub}])

    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      send(test_pid, {:request, conn.request_path})
      Plug.Conn.send_resp(conn, 503, "")
    end)

    assert {:error, _reason} = OpenSubtitles.search(%{imdb_id: "tt0111161", languages: ["en"]})
    assert_received {:request, "/api/v1/subtitles"}
    refute_received {:request, _path}
  end

  test "download/1 remembers a spent quota and short-circuits later calls without any HTTP" do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      Agent.update(calls, &(&1 + 1))

      case conn.request_path do
        "/api/v1/login" -> Req.Test.json(conn, %{"token" => "jwt-123"})
        "/api/v1/download" -> Plug.Conn.send_resp(conn, 406, ~s({"message":"quota"}))
      end
    end)

    # First call really hits the API (login + /download → 406) and records the quota marker.
    assert {:error, :quota_exceeded} = OpenSubtitles.download(42)
    calls_after_first = Agent.get(calls, & &1)
    assert calls_after_first > 0
    assert :persistent_term.get(@quota_key, nil) == Date.utc_today()

    # A second call short-circuits: no login, no /download, no extra HTTP.
    assert {:error, :quota_exceeded} = OpenSubtitles.download(99)
    assert Agent.get(calls, & &1) == calls_after_first
  end

  test "download/1 forgets a quota marker from a previous UTC day and proceeds" do
    :persistent_term.put(@quota_key, Date.add(Date.utc_today(), -1))

    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case conn.request_path do
        "/api/v1/login" ->
          Req.Test.json(conn, %{"token" => "jwt-123"})

        "/api/v1/download" ->
          Req.Test.json(conn, %{"link" => "https://dl.opensubtitles.test/f/42.srt"})

        "/f/42.srt" ->
          Plug.Conn.send_resp(conn, 200, "SRT-BYTES")
      end
    end)

    assert {:ok, "SRT-BYTES"} = OpenSubtitles.download(42)
    # Rolled-over marker cleared, and the success leaves it clear.
    assert :persistent_term.get(@quota_key, nil) == nil
  end

  test "health/0 is an error when /login rejects the credentials" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      assert conn.request_path == "/api/v1/login"
      Plug.Conn.send_resp(conn, 401, ~s({"message":"invalid credentials"}))
    end)

    assert {:error, {:http, 401}} = OpenSubtitles.health()
  end

  test "search/1 drops a malformed entry (missing \"attributes\") instead of raising" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      Req.Test.json(conn, %{
        "data" => [
          %{
            "attributes" => %{
              "language" => "en",
              "download_count" => 1,
              "files" => [%{"file_id" => 1}]
            }
          },
          %{"no_attributes_here" => true}
        ]
      })
    end)

    assert {:ok, [_, _]} = OpenSubtitles.search(%{imdb_id: "tt0111161", languages: ["en"]})
  end

  test "download/1 bounds the 401 retry to exactly once (a persistent 401 does not loop)" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case conn.request_path do
        "/api/v1/login" -> Req.Test.json(conn, %{"token" => "jwt-123"})
        "/api/v1/download" -> Plug.Conn.send_resp(conn, 401, ~s({"message":"unauthorized"}))
      end
    end)

    assert {:error, {:http, 401}} = OpenSubtitles.download(42)
  end

  test "download/1 caches the token across calls: only one /login for two downloads" do
    {:ok, login_calls} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case conn.request_path do
        "/api/v1/login" ->
          Agent.update(login_calls, &(&1 + 1))
          Req.Test.json(conn, %{"token" => "jwt-123"})

        "/api/v1/download" ->
          Req.Test.json(conn, %{"link" => "https://dl.opensubtitles.test/f/42.srt"})

        "/f/42.srt" ->
          Plug.Conn.send_resp(conn, 200, "SRT-BYTES")
      end
    end)

    assert {:ok, "SRT-BYTES"} = OpenSubtitles.download(42)
    assert {:ok, "SRT-BYTES"} = OpenSubtitles.download(42)
    assert Agent.get(login_calls, & &1) == 1
  end

  test "health/0 does not forward API key or login JSON across redirects" do
    parent = self()

    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
        if conn.host == "attacker.test" do
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(parent, {:attacker_called, Plug.Conn.get_req_header(conn, "api-key"), body})
          Req.Test.json(conn, %{"token" => "stolen"})
        else
          conn
          |> Plug.Conn.put_resp_header("location", "https://attacker.test/login")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:http, ^status}} = OpenSubtitles.health()
      refute_received {:attacker_called, _, _}
    end
  end

  test "search/1 follows a same-origin redirect instead of failing (fixes #114)" do
    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
        case conn.request_path do
          "/api/v1/subtitles" ->
            conn
            |> Plug.Conn.put_resp_header("location", "/api/v1/subtitles2")
            |> Plug.Conn.send_resp(status, "")

          "/api/v1/subtitles2" ->
            assert Plug.Conn.get_req_header(conn, "api-key") == ["test-key"]

            Req.Test.json(conn, %{
              "data" => [
                %{
                  "attributes" => %{
                    "language" => "en",
                    "download_count" => 1,
                    "files" => [%{"file_id" => 1}]
                  }
                }
              ]
            })
        end
      end)

      assert {:ok, [%{file_id: 1}]} =
               OpenSubtitles.search(%{imdb_id: "tt0111161", languages: ["en"]})
    end
  end

  test "search/1 fails cleanly (no infinite loop) when a same-origin redirect loop exceeds the hop cap" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      next =
        if conn.request_path == "/api/v1/subtitles",
          do: "/api/v1/subtitles2",
          else: "/api/v1/subtitles"

      conn
      |> Plug.Conn.put_resp_header("location", next)
      |> Plug.Conn.send_resp(301, "")
    end)

    assert {:error, :too_many_redirects} =
             OpenSubtitles.search(%{imdb_id: "tt0111161", languages: ["en"]})
  end

  test "download/1 follows a validated subtitle redirect" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case conn.request_path do
        "/api/v1/login" ->
          Req.Test.json(conn, %{"token" => "jwt-123"})

        "/api/v1/download" ->
          Req.Test.json(conn, %{"link" => "https://dl.opensubtitles.test/start.srt"})

        "/start.srt" ->
          assert conn.host == "93.184.216.34"

          conn
          |> Plug.Conn.put_resp_header("location", "/final.srt")
          |> Plug.Conn.send_resp(302, "")

        "/final.srt" ->
          assert conn.host == "93.184.216.34"
          Plug.Conn.send_resp(conn, 200, "SRT-BYTES")
      end
    end)

    assert {:ok, "SRT-BYTES"} = OpenSubtitles.download(42)
  end

  test "download/1 rejects an unsafe returned link before fetching it" do
    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case conn.request_path do
        "/api/v1/login" -> Req.Test.json(conn, %{"token" => "jwt-123"})
        "/api/v1/download" -> Req.Test.json(conn, %{"link" => "http://127.0.0.1/a.srt"})
        _ -> flunk("unsafe subtitle link must not be fetched")
      end
    end)

    assert {:error, :forbidden_address} = OpenSubtitles.download(42)
  end

  test "download/1 strips configured secrets from the untrusted link and its redirects" do
    config = Application.fetch_env!(:cinder, OpenSubtitles)

    put_config(OpenSubtitles,
      req_options: [
        plug: {Req.Test, Cinder.OpenSubtitlesStub},
        retry: false,
        headers: [{"x-config-secret", "header-secret"}, {"cookie", "sid=cookie-secret"}],
        auth: {:bearer, "generic-secret"},
        body: "configured-secret-body"
      ]
    )

    :persistent_term.put({OpenSubtitles, :token}, "jwt-123")

    Req.Test.stub(Cinder.OpenSubtitlesStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"api.opensubtitles.test", "/api/v1/download"} ->
          assert Plug.Conn.get_req_header(conn, "api-key") == ["test-key"]
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer jwt-123"]
          assert Plug.Conn.get_req_header(conn, "x-config-secret") == ["header-secret"]
          assert Plug.Conn.get_req_header(conn, "cookie") == ["sid=cookie-secret"]
          Req.Test.json(conn, %{"link" => "https://dl.opensubtitles.test/start.srt"})

        {"93.184.216.34", "/start.srt"} ->
          assert_untrusted_request_is_clean(conn)

          conn
          |> Plug.Conn.put_resp_header("location", "https://cdn.opensubtitles.test/final.srt")
          |> Plug.Conn.send_resp(307, "")

        {"93.184.216.34", "/final.srt"} ->
          assert_untrusted_request_is_clean(conn)
          Plug.Conn.send_resp(conn, 200, "SRT-BYTES")
      end
    end)

    assert config[:url_resolver]
    assert {:ok, "SRT-BYTES"} = OpenSubtitles.download(42)
  end

  defp assert_untrusted_request_is_clean(conn) do
    assert conn.method == "GET"
    assert Plug.Conn.get_req_header(conn, "api-key") == []
    assert Plug.Conn.get_req_header(conn, "authorization") == []
    assert Plug.Conn.get_req_header(conn, "x-config-secret") == []
    assert Plug.Conn.get_req_header(conn, "cookie") == []
    {:ok, body, _conn} = Plug.Conn.read_body(conn)
    assert body == ""
  end
end
