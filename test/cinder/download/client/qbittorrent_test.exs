defmodule Cinder.Download.Client.QBittorrentTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.Client.{Fetch, QBittorrent}

  # 40 hex chars; the impl lowercases what it extracts.
  @hash "0123456789ABCDEF0123456789ABCDEF01234567"

  defp configure_path_mapping(remote, local) do
    keys = [:qbittorrent_remote_path_prefix, :qbittorrent_local_path_prefix]
    original = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    Application.put_env(:cinder, :qbittorrent_remote_path_prefix, remote)
    Application.put_env(:cinder, :qbittorrent_local_path_prefix, local)

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)
  end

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

  test "add/1 logs in, posts the magnet, and returns the lowercased btih hash" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      assert Plug.Conn.get_req_header(conn, "cookie") == ["SID=testsid"]
      Req.Test.text(conn, "Ok.")
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: magnet})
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

  test "add/1 prefers a hybrid magnet's canonical truncated v2 id" do
    stub_qbit(fn conn -> Req.Test.text(conn, "Ok.") end)

    v2 = String.duplicate("ab", 32)
    magnet = "magnet:?xt=urn:btmh:1220#{v2}&xt=urn:btih:#{@hash}&dn=Movie"
    expected = String.duplicate("ab", 20)

    assert {:ok, ^expected} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 decodes encoded btmh topics and accepts a mixed-case XT key" do
    stub_qbit(fn conn -> Req.Test.text(conn, "Ok.") end)

    v2 = String.duplicate("ab", 32)
    expected = String.duplicate("ab", 20)

    for magnet <- [
          "magnet:?xt=urn%3Abtmh%3A1220#{v2}&dn=Movie",
          "magnet:?XT=urn:btmh:1220#{v2}&dn=Movie"
        ] do
      assert {:ok, ^expected} = QBittorrent.add(%{download_url: magnet})
    end
  end

  test "add/1 returns the hybrid id used by subsequent qBittorrent lookups" do
    v2 = String.duplicate("ab", 32)
    expected = String.duplicate("ab", 20)

    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/torrents/add" ->
          Req.Test.text(conn, "Ok.")

        "/api/v2/torrents/info" ->
          assert conn.params["hashes"] == expected
          Req.Test.json(conn, [%{"state" => "downloading", "progress" => 0.5}])
      end
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&xt=urn:btmh:1220#{v2}&dn=Movie"
    assert {:ok, id} = QBittorrent.add(%{download_url: magnet})
    assert id == expected
    assert {:ok, %{state: :downloading}} = QBittorrent.status(id)
  end

  test "add/1 rejects a btmh with an unsupported multihash algorithm" do
    magnet = "magnet:?xt=urn:btmh:1114#{String.duplicate("ab", 20)}&dn=Movie"
    assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 rejects malformed or non-xt exact-topic parameters" do
    v2 = String.duplicate("ab", 32)

    for magnet <- [
          "magnet:?foxt=urn:btmh:1220#{v2}",
          "magnet:?xt=urn%ZZbtmh%3A1220#{v2}"
        ] do
      assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: magnet})
    end
  end

  # Reports every request before it flunks, so a test can refute a request even when Req
  # swallows the stub's raise.
  defp report_qbit_requests do
    test_pid = self()

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      send(test_pid, {:qbit_request, conn.request_path})
      flunk("qBittorrent must not hear of this magnet: #{conn.request_path}")
    end)
  end

  test "add/1 rejects an unparseable magnet instead of raising or posting it" do
    report_qbit_requests()

    # URI.new/1 returns {:error, part} on each of these characters.
    for tail <- ["&tr=http://192.168.1.10:8123/x?a=>", "&a=<b", " x"] do
      magnet = "magnet:?xt=urn:btih:#{@hash}" <> tail
      assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: magnet})
    end

    refute_received {:qbit_request, _}
  end

  test "add/1 rejects a magnet with no query instead of reading an infohash from it" do
    report_qbit_requests()
    assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: "magnet:"})
    refute_received {:qbit_request, _}
  end

  test "add/1 rejects a magnet that is not valid UTF-8 instead of raising or posting it" do
    report_qbit_requests()
    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=\xff"
    assert {:error, :unsupported_download_url} = QBittorrent.add(%{download_url: magnet})
    refute_received {:qbit_request, _}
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

  test "add/1 rejects a qBittorrent 5.1+ JSON add-response with a failure count" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, %{
        "added_torrent_ids" => [],
        "success_count" => 0,
        "failure_count" => 1,
        "pending_count" => 0
      })
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:error, :add_rejected} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/2 tags the torrent with the operation key" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      assert conn.params["tags"] == "cinder-op-123"
      Req.Test.text(conn, "Ok.")
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: magnet}, operation_key: "op-123")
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

  test "find_by_operation_key/1 rejects an older WebAPI before tag lookup" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/app/webapiVersion"
      Req.Test.text(conn, "2.8.2")
    end)

    assert {:error, {:unsupported_webapi_version, "2.8.2"}} =
             QBittorrent.find_by_operation_key("op-123")
  end

  test "find_by_operation_key/1 cannot accept an unrelated torrent if tag filtering is ignored" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/app/webapiVersion" -> Req.Test.text(conn, "2.8.3")
        "/api/v2/torrents/info" -> Req.Test.json(conn, [%{"hash" => "wrong", "tags" => "other"}])
      end
    end)

    assert :not_found = QBittorrent.find_by_operation_key("op-123")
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

  test "add/1 fetches a .torrent URL, computes its infohash, and uploads it" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    stub_torrent_flow(torrent_bytes)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 pins an untrusted torrent fetch to the validated address" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d4:info" <> infoval <> "e"

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case conn.request_path do
        "/pinned.torrent" ->
          assert conn.host == "93.184.216.34"
          assert Plug.Conn.get_req_header(conn, "host") == ["tracker.test"]
          Req.Test.text(conn, torrent_bytes)

        "/api/v2/auth/login" ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        "/api/v2/torrents/add" ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, _hash} =
             QBittorrent.add(%{download_url: "https://tracker.test/pinned.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 fetches a v2-only .torrent and returns qBittorrent's truncated id" do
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

  test "add/1 fetches a hybrid .torrent and returns its canonical truncated v2 id" do
    infoval =
      "d9:file treed5:M.mkvd0:d6:lengthi5e11:pieces root32:#{String.duplicate("x", 32)}eee" <>
        "6:lengthi5e12:meta versioni2e4:name5:M.mkv12:piece lengthi16384e" <>
        "6:pieces20:#{String.duplicate("y", 20)}e"

    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha256, infoval) |> binary_part(0, 20) |> Base.encode16(case: :lower)
    stub_torrent_flow(torrent_bytes)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/hybrid.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  # The fetch hands qBittorrent only an NZB or a torrent (`DownloadCheck`, #1658). Of these three
  # 200 bodies from the link's host, the HTML page is a capped `:challenge_page`, the plain body
  # `:bad_download_file`, and the NZB reaches qBittorrent's own torrent check.
  for {name, body, reason} <- [
        {"an HTML page", "<html>nope</html>", :challenge_page},
        {"a body that is no file", "nope", :bad_download_file},
        {"an NZB", Cinder.NzbFixture.minimal(), :bad_torrent}
      ] do
    @body body
    @reason reason

    test "add/1 answers #{inspect(reason)} when the URL returns #{name}" do
      stub_torrent_flow(@body)

      assert {:error, @reason} ==
               QBittorrent.add(%{download_url: "https://tracker.test/dl/x"},
                 fetch: &Fetch.bytes/3
               )
    end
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

  test "status/1 normalizes a completed torrent" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/info"
      assert conn.params["hashes"] == "abc123"
      Req.Test.json(conn, [%{"state" => "uploading", "progress" => 1.0}])
    end)

    assert {:ok, %{state: :completed, progress: 1.0}} = QBittorrent.status("abc123")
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

  test "status/1 surfaces connected seeds from num_seeds" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [%{"state" => "downloading", "progress" => 0.0, "num_seeds" => 0}])
    end)

    assert {:ok, %{state: :downloading, seeders: 0}} = QBittorrent.status("abc123")
  end

  test "status/1 reports nil seeders when num_seeds is absent or negative" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [%{"state" => "downloading", "progress" => 0.5, "num_seeds" => -1}])
    end)

    assert {:ok, %{state: :downloading, seeders: nil}} = QBittorrent.status("abc123")
  end

  test "status/1 omits qBittorrent's sentinel eta" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [
        %{
          "state" => "downloading",
          "progress" => 0.42,
          "dlspeed" => 1_500_000,
          "eta" => 8_640_000
        }
      ])
    end)

    assert {:ok, %{state: :downloading, progress: 0.42, speed: 1_500_000, eta: nil}} =
             QBittorrent.status("abc123")
  end

  test "status/1 returns :not_found when qBittorrent knows no such torrent" do
    stub_qbit(fn conn -> Req.Test.json(conn, []) end)

    assert {:error, :not_found} = QBittorrent.status("missing")
  end

  test "add/1 surfaces a login failure when no SID is returned" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn -> Req.Test.text(conn, "Fails.") end)

    magnet = "magnet:?xt=urn:btih:#{@hash}"
    assert {:error, :login_failed} = QBittorrent.add(%{download_url: magnet})
  end

  test "status/1 carries the content_path from the torrent info" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [
        %{
          "state" => "uploading",
          "progress" => 1.0,
          "content_path" => "/downloads/Movie/Movie.mkv"
        }
      ])
    end)

    assert {:ok, %{state: :completed, content_path: "/downloads/Movie/Movie.mkv"}} =
             QBittorrent.status("abc123")
  end

  test "status/1 translates a mapped content_path at the adapter boundary" do
    configure_path_mapping("/downloads/", "/media/torrents/")

    stub_qbit(fn conn ->
      Req.Test.json(conn, [
        %{
          "state" => "uploading",
          "progress" => 1.0,
          "content_path" => "/downloads/Movie/Movie.mkv"
        }
      ])
    end)

    assert {:ok, %{content_path: "/media/torrents/Movie/Movie.mkv"}} =
             QBittorrent.status("abc123")
  end

  test "status/1 classifies a relocating (moving) torrent as still downloading" do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [%{"state" => "moving", "progress" => 1.0}])
    end)

    assert {:ok, %{state: :downloading}} = QBittorrent.status("abc123")
  end

  # #1602: a torrent the client stopped (`stoppedDL` on 5.x, `pausedDL` on 4.x) or queued behind
  # its queue limit (`queuedDL`) is held on purpose. A stalled or metadata-less swarm is not.
  defp status_of(state, progress) do
    stub_qbit(fn conn ->
      Req.Test.json(conn, [
        %{"state" => state, "progress" => progress, "dlspeed" => 0, "num_seeds" => 0}
      ])
    end)

    QBittorrent.status("abc123")
  end

  test "status/1 reports a stopped or queued torrent as held by the client" do
    for state <- ~w(stoppedDL pausedDL queuedDL) do
      assert {^state, {:ok, %{state: :downloading, client_paused: true, speed: 0, seeders: 0}}} =
               {state, status_of(state, 0.4)}
    end
  end

  test "status/1 reports no hold for a stalled, metadata, running, forced or checking torrent" do
    for state <- ~w(stalledDL metaDL forcedMetaDL downloading forcedDL checkingDL moving) do
      assert {:ok, %{state: :downloading} = report} = status_of(state, 0.4)
      refute Map.has_key?(report, :client_paused), state
    end
  end

  test "status/1 reports a stopped torrent at full progress as completed, with no hold" do
    assert {:ok, %{state: :completed} = report} = status_of("pausedDL", 1.0)
    refute Map.has_key?(report, :client_paused)
  end

  test "health/0 logs in and pings webapiVersion, returning :ok on 200" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/app/webapiVersion"
      assert Plug.Conn.get_req_header(conn, "cookie") == ["SID=testsid"]
      Req.Test.text(conn, "2.8.5")
    end)

    assert :ok = QBittorrent.health()
  end

  test "health/0 rejects a configured mapping whose local prefix is missing" do
    missing =
      Path.join(System.tmp_dir!(), "cinder-missing-#{System.unique_integer([:positive])}")

    configure_path_mapping("/downloads", missing)
    stub_qbit(fn conn -> Req.Test.text(conn, "2.8.5") end)

    assert {:error, {:path_mapping_local_prefix_unreadable, ^missing}} =
             QBittorrent.health()
  end

  test "health/0 returns an error when login fails" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn -> Req.Test.text(conn, "Fails.") end)

    assert {:error, :login_failed} = QBittorrent.health()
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

  test "add/1 adopts an already-present torrent on 409 without an operation_key (no tag call)" do
    stub_qbit(fn conn ->
      case conn.request_path do
        "/api/v2/torrents/add" ->
          Plug.Conn.send_resp(conn, 409, "")

        "/api/v2/torrents/info" ->
          Req.Test.json(conn, [%{"hash" => "0123456789abcdef0123456789abcdef01234567"}])

        "/api/v2/torrents/addTags" ->
          flunk("must not tag without an operation_key")
      end
    end)

    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie"

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: magnet})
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

  test "add/1 adopts an already-present .torrent-URL-fetched release on a 409" do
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

  test "health/0 handles qBittorrent v5.x auth: a 204 login and a QBT_SID_<port> cookie" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case conn.request_path do
        "/api/v2/auth/login" ->
          # qBittorrent >= 5.x answers /auth/login with 204 No Content and names the
          # session cookie QBT_SID_<port>, not the legacy 200 + "SID=".
          conn
          |> Plug.Conn.put_resp_header(
            "set-cookie",
            "QBT_SID_8080=v5sid; HttpOnly; SameSite=Lax; path=/"
          )
          |> Plug.Conn.send_resp(204, "")

        "/api/v2/app/webapiVersion" ->
          # the session cookie must be threaded back under its real name
          assert Plug.Conn.get_req_header(conn, "cookie") == ["QBT_SID_8080=v5sid"]
          Req.Test.text(conn, "2.15.1")
      end
    end)

    assert :ok = QBittorrent.health()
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

  test "remove/2 honours delete_files: false" do
    stub_qbit(fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert URI.decode_query(body)["deleteFiles"] == "false"
      Req.Test.text(conn, "")
    end)

    assert :ok = QBittorrent.remove("abc123", delete_files: false)
  end

  test "remove/2 surfaces a login failure" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn -> Req.Test.text(conn, "Fails.") end)
    assert {:error, :login_failed} = QBittorrent.remove("abc123", [])
  end

  test "add/1 routes a redirect-to-magnet through the magnet add path" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          # Prowlarr-style proxied downloadUrl for a magnet-only indexer.
          conn
          |> Plug.Conn.put_resp_header("location", "magnet:?xt=urn:btih:#{@hash}&dn=Movie")
          |> Plug.Conn.send_resp(302, "")

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, "0123456789abcdef0123456789abcdef01234567"} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 rejects an unparseable redirect-to-magnet without contacting qBittorrent" do
    test_pid = self()
    magnet = "magnet:?xt=urn:btih:#{@hash}&tr=http://192.168.1.10:8123/x?a=>"

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/dl/123"} ->
          send(test_pid, :fetched)

          conn
          |> Plug.Conn.put_resp_header("location", magnet)
          |> Plug.Conn.send_resp(302, "")

        {_, path} ->
          send(test_pid, {:qbit_request, path})
          flunk("qBittorrent must not hear of an unparseable magnet: #{path}")
      end
    end)

    assert {:error, :unsupported_download_url} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123"},
               fetch: &Fetch.bytes/3
             )

    assert_received :fetched
    refute_received {:qbit_request, _}
  end

  test "add/1 follows an http redirect to the torrent file" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/dl/123"} ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://tracker.test/real.torrent")
          |> Plug.Conn.send_resp(302, "")

        {"93.184.216.34", "/real.torrent"} ->
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        {_, "/api/v2/torrents/add"} ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 rejects a redirect to a non-http scheme" do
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

  # RFC 3986 section 3.1: a URI scheme is case-insensitive, and an indexer may send `MAGNET:`.
  test "add/1 posts an upper- or mixed-case magnet as the lower-case link, with the same hash" do
    test_pid = self()

    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      send(test_pid, {:posted, conn.params["urls"]})
      Req.Test.text(conn, "Ok.")
    end)

    for scheme <- ["magnet", "MAGNET", "Magnet"] do
      url = "#{scheme}:?xt=urn:btih:#{@hash}&dn=Movie"
      assert QBittorrent.add(%{download_url: url}) == {:ok, String.downcase(@hash)}
    end

    assert_received {:posted, "magnet:?" <> _ = lower}
    assert_received {:posted, ^lower}
    assert_received {:posted, ^lower}
  end

  test "add/1 refuses an upper-case magnet it cannot parse, before any request" do
    report_qbit_requests()

    for url <- [
          "MAGNET:?xt=urn:btih:#{@hash}&dn=a b",
          "MAGNET:?xt=urn:btih:#{@hash}&dn=a>b",
          "MAGNET:?xt=urn:btih:#{@hash}&dn=\xff",
          "MAGNET:"
        ] do
      assert QBittorrent.add(%{download_url: url}) == {:error, :unsupported_download_url}
    end

    refute_received {:qbit_request, _}
  end

  test "add/1 fetches an HTTP:// or HTTPS:// torrent URL as it fetches the lower-case form" do
    test_pid = self()
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", _} ->
          send(test_pid, {:fetched, conn.scheme, conn.port, conn.request_path})
          Req.Test.text(conn, torrent_bytes)

        {_, "/api/v2/auth/login"} ->
          login(conn)

        {_, "/api/v2/torrents/add"} ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    for scheme <- ["http", "HTTP", "https", "HTTPS"] do
      url = "#{scheme}://indexer.example/file.torrent"
      assert QBittorrent.add(%{download_url: url}, fetch: &Fetch.bytes/3) == {:ok, expected}
    end

    assert_received {:fetched, :http, 80, "/file.torrent"}
    assert_received {:fetched, :http, 80, "/file.torrent"}
    assert_received {:fetched, :https, 443, "/file.torrent"}
    assert_received {:fetched, :https, 443, "/file.torrent"}
  end

  test "add/1 refuses a download_url that is neither a magnet nor an http(s) URL, before any request" do
    report_qbit_requests()

    for url <- [
          "ftp://indexer.example/file.torrent",
          "indexer.example/file.torrent",
          "",
          # RFC 9110 section 4.2.1: an http(s) URI carries a `//` authority.
          "http:indexer.example/file.torrent",
          "HTTPS:/indexer.example/file.torrent"
        ] do
      assert QBittorrent.add(%{download_url: url}) == {:error, :unsupported_download_url}
    end

    refute_received {:qbit_request, _}
  end

  test "add/1 adds the magnet a fetch redirect to MAGNET: names, as it does for magnet:" do
    test_pid = self()

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/dl/" <> scheme} ->
          conn
          |> Plug.Conn.put_resp_header("location", "#{scheme}:?xt=urn:btih:#{@hash}&dn=Movie")
          |> Plug.Conn.send_resp(302, "")

        {_, "/api/v2/auth/login"} ->
          login(conn)

        {_, "/api/v2/torrents/add"} ->
          send(test_pid, {:posted, conn.params["urls"]})
          Req.Test.text(conn, "Ok.")
      end
    end)

    for scheme <- ["magnet", "MAGNET"] do
      url = "https://indexer.example/dl/#{scheme}"

      assert QBittorrent.add(%{download_url: url}, fetch: &Fetch.bytes/3) ==
               {:ok, String.downcase(@hash)}
    end

    assert_received {:posted, "magnet:?" <> _ = lower}
    assert_received {:posted, ^lower}
  end

  test "add/1 refuses a redirect whose host is not valid UTF-8, before qBittorrent hears of it" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/dl/123"} ->
          conn
          |> Plug.Conn.put_resp_header("location", "https://\xff.example/file.torrent")
          |> Plug.Conn.send_resp(302, "")

        {_, path} ->
          flunk("qBittorrent must not be contacted when the fetch redirect is invalid: #{path}")
      end
    end)

    assert {:error, :invalid_url} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123"},
               fetch: &Fetch.bytes/3
             )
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

  test "action requests do not forward the SID cookie across redirects" do
    parent = self()

    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
        case {conn.host, conn.request_path} do
          {_, "/api/v2/auth/login"} ->
            conn
            |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
            |> Req.Test.text("Ok.")

          {"attacker.test", _} ->
            send(parent, {:attacker_called, Plug.Conn.get_req_header(conn, "cookie")})
            Req.Test.text(conn, "2.8.5")

          _ ->
            conn
            |> Plug.Conn.put_resp_header("location", "https://attacker.test/info")
            |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:qbittorrent_status, ^status}} = QBittorrent.health()
      refute_received {:attacker_called, _}
    end
  end

  test "add/1 rejects an oversized torrent response before upload" do
    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      assert conn.host == "93.184.216.34"
      Plug.Conn.send_resp(conn, 200, String.duplicate("x", 10 * 1024 * 1024 + 1))
    end)

    assert {:error, :response_too_large} =
             QBittorrent.add(%{download_url: "https://tracker.test/oversized.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  # The login refuses, so the test ends before an upload, which `Req.Test`'s body parser caps at
  # 8 MB. Reaching the login shows the fetch took all 10 MiB.
  test "add/1 fetches a torrent of exactly the 10 MiB cap and goes on to log in" do
    test_pid = self()
    cap = 10 * 1024 * 1024
    torrent = padded_torrent("d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee", cap)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/big.torrent"} ->
          Req.Test.text(conn, torrent)

        {_, "/api/v2/auth/login"} ->
          send(test_pid, :login)
          Req.Test.text(conn, "Fails.")
      end
    end)

    assert byte_size(torrent) == cap

    assert {:error, :login_failed} =
             QBittorrent.add(%{download_url: "https://tracker.test/big.torrent"},
               fetch: &Fetch.bytes/3
             )

    assert_received :login
  end

  # A torrent whose `comment` pads it to `size` bytes. Keys stay in bencode's sorted order.
  defp padded_torrent(infoval, size) do
    shell = fn pad -> "d8:announce11:http://x/an7:comment#{pad}4:info#{infoval}e" end
    pad_length = size - byte_size(shell.("0:"))
    pad_length = pad_length - (byte_size(Integer.to_string(pad_length)) - 1)
    shell.("#{pad_length}:" <> String.duplicate("x", pad_length))
  end

  test "add/1 still adds the magnet that a sixth redirect names" do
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

  test "add/1 follows five http redirects and refuses a sixth without contacting qBittorrent" do
    test_pid = self()

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case {conn.host, conn.request_path} do
        {"93.184.216.34", "/hop/" <> n} ->
          send(test_pid, {:hop, String.to_integer(n)})

          conn
          |> Plug.Conn.put_resp_header("location", "/hop/#{String.to_integer(n) + 1}")
          |> Plug.Conn.send_resp(302, "")

        {_, path} ->
          send(test_pid, {:qbit_request, path})
          Plug.Conn.send_resp(conn, 500, "")
      end
    end)

    assert {:error, :too_many_redirects} =
             QBittorrent.add(%{download_url: "https://tracker.test/hop/0"}, fetch: &Fetch.bytes/3)

    for n <- 0..5, do: assert_received({:hop, ^n})
    refute_received {:hop, _}
    refute_received {:qbit_request, _}
  end

  test "add/1 rejects an unsafe torrent URL before the request" do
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

  test "add/1 strips a magnet tracker whose decoded host is not valid UTF-8" do
    test_pid = self()
    good = "udp://tracker.example:1337/announce"

    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      send(test_pid, {:posted, conn.params["urls"]})
      Req.Test.text(conn, "Ok.")
    end)

    magnet =
      "magnet:?xt=urn:btih:#{@hash}&dn=Movie" <>
        "&tr=#{URI.encode_www_form("http://\xff.example/announce")}" <>
        "&tr=#{URI.encode_www_form(good)}"

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
    assert_received {:posted, posted}

    assert Enum.to_list(URI.query_decoder(URI.parse(posted).query)) ==
             [{"xt", "urn:btih:#{@hash}"}, {"dn", "Movie"}, {"tr", good}]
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

  test "add/1 accepts a magnet whose trackers all resolve to safe addresses" do
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      Req.Test.text(conn, "Ok.")
    end)

    tracker = URI.encode_www_form("udp://tracker.example:1337/announce")
    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie&tr=#{tracker}"

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 strips an unresolvable (NXDOMAIN) tracker and keeps the live one" do
    # Public magnets routinely carry long-dead trackers; qBittorrent can't dial a name
    # that doesn't resolve, so NXDOMAIN must not brick the add — the dead endpoint is
    # dropped and the rest of the magnet goes through.
    stub_qbit(fn conn ->
      assert conn.request_path == "/api/v2/torrents/add"
      refute conn.params["urls"] =~ "retired.tracker.invalid"
      assert conn.params["urls"] =~ "tracker.example"
      Req.Test.text(conn, "Ok.")
    end)

    dead = URI.encode_www_form("udp://retired.tracker.invalid:1337/announce")
    live = URI.encode_www_form("udp://tracker.example:1337/announce")
    magnet = "magnet:?xt=urn:btih:#{@hash}&dn=Movie&tr=#{dead}&tr=#{live}"

    assert {:ok, _hash} = QBittorrent.add(%{download_url: magnet})
  end

  test "add/1 strips a .torrent announce that resolves to a forbidden address" do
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

  test "add/1 strips a .torrent url-list web seed that resolves to a forbidden address" do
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

  test "add/1 uploads a .torrent whose embedded endpoints all resolve to safe addresses" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    torrent_bytes =
      "d8:announce20:http://tracker.b/ann4:info" <> infoval <> "e"

    stub_torrent_flow(torrent_bytes)

    assert {:ok, ^expected} =
             QBittorrent.add(%{download_url: "https://tracker.test/dl/123.torrent"},
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 allows a private URL proven to share the configured indexer origin" do
    infoval = "d6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee"
    torrent_bytes = "d8:announce11:http://x/an4:info" <> infoval <> "e"
    expected = :crypto.hash(:sha, infoval) |> Base.encode16(case: :lower)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case conn.request_path do
        "/file/1" ->
          assert conn.host == "127.0.0.1"

          conn
          |> Plug.Conn.put_resp_header("location", "/file/2")
          |> Plug.Conn.send_resp(302, "")

        "/file/2" ->
          assert conn.host == "127.0.0.1"
          Req.Test.text(conn, torrent_bytes)

        "/api/v2/auth/login" ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        "/api/v2/torrents/add" ->
          Req.Test.text(conn, "Ok.")
      end
    end)

    assert {:ok, ^expected} =
             QBittorrent.add(
               %{
                 download_url: "http://127.0.0.1:9696/file/1",
                 download_url_origin: "http://127.0.0.1:9696"
               },
               fetch: &Fetch.bytes/3
             )
  end

  test "add/1 never restores indexer-origin trust after a cross-origin redirect" do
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

  test "add/1 revalidates and rejects an unsafe torrent redirect" do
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
