defmodule Cinder.Download.Client.QBittorrentTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.Client.{Fetch, QBittorrent}

  # 40 hex chars; the impl lowercases what it extracts.
  @hash "0123456789ABCDEF0123456789ABCDEF01234567"

  # Serves the login round-trip (setting the SID cookie), then delegates the
  # action request to `action_fun`.
  defp stub_qbit(action_fun) do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case conn.request_path do
        "/api/v2/auth/login" ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        _ ->
          action_fun.(conn)
      end
    end)
  end

  test "add/1 accepts a v2 btmh magnet and returns qBittorrent's truncated id" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      Req.Test.text(conn, "Ok.")
    end)

    v2 = String.duplicate("AB", 32)
    magnet = "magnet:?xt=urn:btmh:1220#{v2}&dn=Movie"
    expected = String.duplicate("ab", 20)

    assert {:ok, ^expected} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 rejects a btmh with an unsupported multihash algorithm" do
    magnet = "magnet:?xt=urn:btmh:1114#{String.duplicate("ab", 20)}&dn=Movie"
    assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 accepts the qBittorrent 5.1+ JSON add-response and returns the hash" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"

      Req.Test.json(conn, %{
        "added_torrent_ids" => [@hash],
        "success_count" => 1,
        "failure_count" => 0,
        "pending_count" => 0
      })
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: magnet})
  end

  test "find_by_operation_key/1 returns the tagged torrent's infohash" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/app/webapiVersion" ->
          Req.Test.text(conn, "2.8.3")

        "/api/v2/torrents/info" ->
          assert conn.params["tag"] == "cinder-op-123"
          Req.Test.json(conn, [%{"hash" => "abc123", "tags" => "other,cinder-op-123"}])
      end
    end)

    assert {:ok, "abc123"} = QBittorrent.find_by_operation_key("op-123")
  end

  test "find_by_operation_key/1 returns :not_found for an unused tag" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/app/webapiVersion" -> Req.Test.text(conn, "2.8.3")
        "/api/v2/torrents/info" -> Req.Test.json(conn, [])
      end
    end)

    assert :not_found = QBittorrent.find_by_operation_key("missing")
  end

  defp stub_torrent_flow(torrent_bytes) do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          Req.Test.text(conn, "Ok.")

        _ ->
          flunk("unexpected request: #{conn.request_path}")
      end
    end)
  end

  test "add/1 rejects an unsupported download_url scheme without calling qBittorrent" do
    assert {:error, :unsupported_download_url} =
             QBittorrent.add(%{download_url: "udp://tracker.test/announce"})

    assert {:error, :unsupported_download_url} =
             QBittorrent.add(%{download_url: nil})
  end

  test "add/2 fetches a v2-only .torrent and returns qBittorrent's truncated id" do
    infoval =
      "d9:file treed5:M.mkvd0:d6:lengthi5e11:pieces root32:#{String.duplicate("x", 32)}eee" <>
        "12:meta versioni2e4:name5:M.mkv12:piece lengthi16384ee"

    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha256, infoval) |> binary_part(0, 20) |> Base.encode16(case: :lower)
    stub_torrent_flow(torrent_bytes)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/v2.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  # Each of these cut torrents passes the fetch's check, since `Torrent.infohash/1` reads its
  # whole `info` dictionary, and `Torrent.sanitize_embedded_urls/2` refuses it before any request
  # to qBittorrent (#1763).
  for {name, body} <- [
        {"whose top dictionary never closes", "d4:infode"},
        {"cut in an announce value after its info dictionary",
         "d4:infod6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee8:announce11:http://x"}
      ] do
    @body body

    test "add/2 answers :bad_torrent for a torrent #{name}, with no request to qBittorrent" do
      test_pid = self()

      Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
        send(test_pid, {:request, conn.host, conn.request_path})

        case conn.request_path do
          "/api/v2/auth/login" ->
            conn
            |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
            |> Req.Test.text("Ok.")

          "/api/v2/" <> _ ->
            Req.Test.text(conn, "Ok.")

          _fetch ->
            Req.Test.text(conn, @body)
        end
      end)

      assert {:error, :bad_torrent} ==
               QBittorrent.add(%{download_url: "https://tracker.test/dl/cut"},
                 fetch: &Fetch.bytes/3
               )

      assert drain_requests() == [{"93.184.216.34", "/dl/cut"}]
    end
  end

  defp drain_requests(acc \\ []) do
    receive do
      {:request, host, path} -> drain_requests([{host, path} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "status/1 normalizes per-download measurements" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [
        %{"state" => "downloading", "progress" => 0.42, "dlspeed" => 1_500_000, "eta" => 90}
      ])
    end)

    assert {:ok, %{state: :downloading, progress: 0.42, speed: 1_500_000, eta: 90}} =
             QBittorrent.status("abc123")
  end

  test "status/1 returns :not_found when qBittorrent knows no such torrent" do
    stub_qbit(fn conn -> Req.Test.json(conn, []) end)

    assert {:error, :not_found} = QBittorrent.status("missing")
  end

  test "status/1 classifies a relocating (moving) torrent as still downloading" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [%{"state" => "moving", "progress" => 1.0}])
    end)

    assert {:ok, %{state: :downloading}} = QBittorrent.status("abc123")
  end

  test "health/0 rejects old and malformed WebAPI versions" do
    for version <- ["2.8.2", "not-a-version"] do
      stub_qbit(fn conn -> Req.Test.text(conn, version) end)

      assert {:error, {:unsupported_webapi_version, ^version}} = QBittorrent.health()
    end
  end

  test "add/2 adopts an already-present torrent on a 409 duplicate response (magnet path)" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/torrents/add" ->
          Plug.Conn.send_resp(conn, 409, "")

        "/api/v2/torrents/info" ->
          assert conn.params["hashes"] == "0123456789abcdef0123456789abcdef01234567"
          Req.Test.json(conn, [%{"hash" => "0123456789abcdef0123456789abcdef01234567"}])

        "/api/v2/torrents/addTags" ->
          assert conn.params["hashes"] == "0123456789abcdef0123456789abcdef01234567"
          assert conn.params["tags"] == "cinder-op-999"
          Req.Test.text(conn, "Ok.")
      end
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: magnet}, operation_key: "op-999")
  end

  test "add/1 parks (does not retry forever) when a 409 torrent can't be found by infohash" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/torrents/add" -> Plug.Conn.send_resp(conn, 409, "")
        "/api/v2/torrents/info" -> Req.Test.json(conn, [])
      end
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"
    assert {:error, :add_rejected} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/2 adopts an already-present .torrent-URL-fetched release on a 409" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          Plug.Conn.send_resp(conn, 409, "")

        {_, "/api/v2/torrents/info"} ->
          assert conn.params["hashes"] == expected
          Req.Test.json(conn, [%{"hash" => expected}])
      end
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 accepts a base32 magnet and returns its lowercase-hex infohash" do
    raw = :crypto.hash(:sha, "phase5")
    b32 = Base.encode32(raw, padding: false)
    expected = Base.encode16(raw, case: :lower)

    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      Req.Test.text(conn, "Ok.")
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "magnet:?xt=urn:btih:#{b32}&dn=x"})
  end

  test "remove/2 logs in and posts the hash with deleteFiles=true by default" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/delete"
      assert Plug.Conn.get_req_header(conn, "cookie") == ["SID=testsid"]
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      assert params["hashes"] == "abc123"
      assert params["deleteFiles"] == "true"
      Req.Test.text(conn, "")
    end)

    assert :ok = QBittorrent.remove("abc123", [])
  end

  test "remove/2 surfaces a login failure" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn -> Req.Test.text(conn, "Fails.") end)
    assert {:error, :login_failed} = QBittorrent.remove("abc123", [])
  end

  test "add/2 rejects a redirect to a non-http scheme" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "ftp://tracker.test/file.torrent")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert {:error, :unsupported_download_url} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123"},
               fetch: &Fetch.bytes/3
             )
  end

  defp login(conn) do
    conn
    |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
    |> Req.Test.text("Ok.")
  end

  test "login cools down after a definitive auth failure: one attempt per process" do
    parent = self()

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      send(parent, :login_attempted)
      Req.Test.text(conn, "Fails.")
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}"

    assert {:error, :login_failed} = QBittorrent.add(%{download_url: magnet})
    assert_received :login_attempted

    # Second call in the same (poller-like) process skips the login entirely.
    assert {:error, :login_failed} = QBittorrent.add(%{download_url: magnet})
    refute_received :login_attempted
  end

  test "login does not forward credentials across redirects" do
    parent = self()

    for status <- [301, 302, 303, 307, 308] do
      Process.delete({QBittorrent, :login_cooldown})

      Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
        if conn.host == "attacker.test" do
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(parent, {:attacker_called, body})
          Req.Test.text(conn, "Fails.")
        else
          conn
          |> Plug.Conn.put_resp_header("location", "https://attacker.test/login")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:qbittorrent_status, ^status}} = QBittorrent.health()
      refute_received {:attacker_called, _}
    end
  end

  test "add/2 still adds the magnet that a sixth redirect names" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/hop/5"} ->
          conn
          |> Plug.Conn.put_resp_header("location", "magnet:?xt=urn:btih:#{@hash}&dn=Movie")
          |> Plug.Conn.send_resp(302, "")

        {"93.184.216.34", "/hop/" <> n} ->
          conn
          |> Plug.Conn.put_resp_header("location", "/hop/#{String.to_integer(n) + 1}")
          |> Plug.Conn.send_resp(302, "")

        {_, "/api/v2/auth/login"} ->
          login(conn)

        {_, "/api/v2/torrents/add"} ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: "https://tracker.test/hop/0"}, fetch: &Fetch.bytes/3)
  end

  test "add/2 rejects an unsafe torrent URL before the request" do
    assert {:error, :forbidden_address} =
             QBittorrent.add(%{download_url: "http://127.0.0.1/private.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 strips a magnet tracker that resolves to a forbidden address" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      refute conn.params["urls"] =~ "127.0.0.1"
      assert conn.params["urls"] =~ "tracker.example"
      Req.Test.text(conn, "Ok.")
    end)

    bad = URI.encode_www_form("http://127.0.0.1/ann")
    good = URI.encode_www_form("udp://tracker.example:1337/announce")
    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie&tr=#{bad}&tr=#{good}"

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 strips a forbidden non-HTTP (udp) magnet tracker, keeping the xt" do
    stub_qbit(fn conn ->
      refute conn.params["urls"] =~ "127.0.0.1"
      assert conn.params["urls"] =~ @hash
      Req.Test.text(conn, "Ok.")
    end)

    tracker = URI.encode_www_form("udp://127.0.0.1:1337/announce")
    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie&tr=#{tracker}"

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 strips a magnet web-seed (ws) that resolves to a forbidden address" do
    stub_qbit(fn conn ->
      refute conn.params["urls"] =~ "169.254.169.254"
      Req.Test.text(conn, "Ok.")
    end)

    magnet =
      "magnet:?xt=urn:btih:#{@hash}&dn=Movie&ws=" <>
        URI.encode_www_form("http://169.254.169.254/latest/meta-data/")

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 strips a magnet acceptable-source (as) that resolves to a forbidden address" do
    stub_qbit(fn conn ->
      refute conn.params["urls"] =~ "10.0.0.5"
      Req.Test.text(conn, "Ok.")
    end)

    magnet =
      "magnet:?xt=urn:btih:#{@hash}&dn=Movie&as=" <>
        URI.encode_www_form("http://10.0.0.5/file.iso")

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/2 strips a .torrent announce that resolves to a forbidden address" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    torrent_bytes =
      "d8:announce20:http://127.0.0.1/ann4:info" <> infoval <> "e"

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          %Plug.Upload{path: path} = conn.params["torrents"]
          assert File.read!(path) == "d4:info" <> infoval <> "e"
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/2 strips a .torrent url-list web seed that resolves to a forbidden address" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    torrent_bytes =
      "d4:info" <>
        infoval <>
        "8:url-listl29:http://169.254.169.254/latestee"

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          %Plug.Upload{path: path} = conn.params["torrents"]
          assert File.read!(path) == "d4:info" <> infoval <> "e"
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/2 never restores indexer-origin trust after a cross-origin redirect" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"127.0.0.1", "/file/1"} ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://tracker.test/step")
          |> Plug.Conn.send_resp(302, "")

        {"93.184.216.34", "/step"} ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://127.0.0.1:9696/private.torrent")
          |> Plug.Conn.send_resp(302, "")

        {"127.0.0.1", "/private.torrent"} ->
          flunk("an untrusted redirect chain must not regain private-origin access")
      end
    end)

    assert {:error, :forbidden_address} =
             QBittorrent.add(
               %{
                 download_url: "https://127.0.0.1:9696/file/1",
                 download_url_origin: "https://127.0.0.1:9696"
               },
               fetch: &Fetch.bytes/3
             )
  end

  test "add/2 revalidates and rejects an unsafe torrent redirect" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      if conn.host == "127.0.0.1" do
        flunk("unsafe redirect destination must not be requested")
      else
        conn
        |> Plug.Conn.put_resp_header("location", "https://127.0.0.1/private.torrent")
        |> Plug.Conn.send_resp(302, "")
      end
    end)

    assert {:error, :forbidden_address} =
             QBittorrent.add(%{download_url: "https://tracker.test/start.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "files/1 returns the torrent's file names" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/files"
      assert conn.params["hash"] == "abc123"

      Req.Test.json(conn, [
        %{"name" => "Movie/Movie.mkv", "size" => 1},
        %{"name" => "Movie/Movie.srt", "size" => 2},
        %{"size" => 3}
      ])
    end)

    assert {:ok, ["Movie/Movie.mkv", "Movie/Movie.srt"]} = QBittorrent.files("abc123")
  end

  test "files/1 treats an unknown hash as no opinion, not a failure" do
    stub_qbit(fn conn -> Plug.Conn.send_resp(conn, 404, "Torrent hash was not found") end)

    assert {:ok, []} = QBittorrent.files("gone")
  end

  test "list_managed/0 reports only cinder-tagged torrents, with their state" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/info"
      # No tag filter: qBittorrent can't filter on a tag *prefix*, so the whole list comes back.
      refute conn.params["tag"]

      Req.Test.json(conn, [
        %{"hash" => "aaa", "tags" => "cinder-op-1", "state" => "downloading", "progress" => 0.3},
        %{
          "hash" => "bbb",
          "tags" => "other, cinder-op-2",
          "state" => "uploading",
          "progress" => 1.0
        },
        %{"hash" => "ccc", "tags" => "cinder-op-3", "state" => "error", "progress" => 0.5},
        # The household's own torrent — never Cinder's business.
        %{"hash" => "ddd", "tags" => "manual", "state" => "downloading", "progress" => 0.1},
        %{"hash" => "eee", "tags" => "", "state" => "downloading", "progress" => 0.1}
      ])
    end)

    assert {:ok, entries} = QBittorrent.list_managed()

    assert entries == [
             %{
               id: "aaa",
               operation_key: "op-1",
               ratio: nil,
               seeding_time: nil,
               state: :downloading
             },
             %{
               id: "bbb",
               operation_key: "op-2",
               ratio: nil,
               seeding_time: nil,
               state: :completed
             },
             %{
               id: "ccc",
               operation_key: "op-3",
               ratio: nil,
               seeding_time: nil,
               state: :error
             }
           ]
  end

  test "list_managed/0 surfaces a transport failure rather than reporting an empty client" do
    stub_qbit(fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end)

    assert {:error, _reason} = QBittorrent.list_managed()
  end
end
