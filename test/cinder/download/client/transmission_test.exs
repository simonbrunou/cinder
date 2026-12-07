defmodule Cinder.Download.Client.TransmissionTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.Client.{Fetch, Transmission}

  @hash "0123456789abcdef0123456789abcdef01234567"

  defp stub_rpc(handler), do: Req.Test.stub(Cinder.TransmissionStub, &serve_rpc(&1, handler))

  defp serve_rpc(conn, handler) do
    assert Plug.Conn.get_req_header(conn, "authorization") != []

    case Plug.Conn.get_req_header(conn, "x-transmission-session-id") do
      ["test-session"] ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        handler.(conn, Jason.decode!(body))

      [] ->
        conn
        |> Plug.Conn.put_resp_header("x-transmission-session-id", "test-session")
        |> Plug.Conn.send_resp(409, "")
    end
  end

  defp success(conn, arguments),
    do: Req.Test.json(conn, %{"result" => "success", "arguments" => arguments})

  defp configure_path_mapping(remote, local) do
    keys = [:transmission_remote_path_prefix, :transmission_local_path_prefix]
    original = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    Application.put_env(:cinder, :transmission_remote_path_prefix, remote)
    Application.put_env(:cinder, :transmission_local_path_prefix, local)

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)
  end

  test "add/2 submits a magnet and preserves existing labels while adding the operation marker" do
    stub_rpc(fn conn, request ->
      case request["method"] do
        "torrent-add" ->
          assert request["arguments"]["filename"] =~ "magnet:?"
          success(conn, %{"torrent-added" => %{"hashString" => @hash}})

        "torrent-get" ->
          assert request["arguments"]["ids"] == [@hash]
          success(conn, %{"torrents" => [%{"labels" => ["household"]}]})

        "torrent-set" ->
          assert Enum.sort(request["arguments"]["labels"]) ==
                   ["cinder-op-123", "household"]

          success(conn, %{})
      end
    end)

    assert {:ok, @hash} =
             Transmission.add(
               %{download_url: "magnet:?xt=urn:btih:#{@hash}&dn=Movie"},
               operation_key: "op-123"
             )
  end

  test "add/1 rejects an unparseable magnet instead of forwarding it raw" do
    stub_rpc(fn _conn, _request ->
      flunk("an unparseable magnet must never reach Transmission")
    end)

    bad = "magnet:?xt=urn:btih:#{@hash}&tr=http://192.168.1.10:8123/x?a=>"
    assert {:error, :unsupported_download_url} = Transmission.add(%{download_url: bad})
  end

  test "add/1 submits a magnet without a tracker whose decoded host is not valid UTF-8" do
    test_pid = self()
    good = "udp://good.example:1/a"

    stub_rpc(fn conn, request ->
      case request["method"] do
        "torrent-add" ->
          send(test_pid, {:submitted, request["arguments"]["filename"]})
          success(conn, %{"torrent-added" => %{"hashString" => @hash}})
      end
    end)

    magnet =
      "magnet:?xt=urn:btih:#{@hash}&dn=Movie" <>
        "&tr=#{URI.encode_www_form("http://\xff.example/announce")}" <>
        "&tr=#{URI.encode_www_form(good)}"

    assert {:ok, @hash} = Transmission.add(%{download_url: magnet})
    assert_received {:submitted, submitted}

    assert Enum.to_list(URI.query_decoder(URI.parse(submitted).query)) ==
             [{"xt", "urn:btih:#{@hash}"}, {"dn", "Movie"}, {"tr", good}]
  end

  # Each of these cut torrents passes the fetch's check, since `Torrent.infohash/1` reads its
  # whole `info` dictionary, and `Torrent.sanitize_embedded_urls/2` refuses it before any request
  # to Transmission (#1763).
  for {name, body} <- [
        {"whose top dictionary never closes", "d4:infode"},
        {"cut in an announce value after its info dictionary",
         "d4:infod6:lengthi5e4:name5:M.mkv12:piece lengthi16384ee8:announce11:http://x"}
      ] do
    @body body

    test "add/2 answers :bad_torrent for a torrent #{name}, with no request to Transmission" do
      test_pid = self()

      Req.Test.stub(Cinder.TransmissionStub, fn conn ->
        send(test_pid, {:request, conn.host, conn.request_path})

        if conn.host == "93.184.216.34",
          do: Req.Test.text(conn, @body),
          else: serve_rpc(conn, fn conn, _request -> success(conn, %{}) end)
      end)

      assert {:error, :bad_torrent} ==
               Transmission.add(%{download_url: "https://tracker.test/cut.torrent"},
                 operation_key: "op-123",
                 fetch: &Fetch.bytes/3
               )

      assert_received {:request, "93.184.216.34", "/cut.torrent"}
      refute_received {:request, _host, _path}
    end
  end

  test "find_by_operation_key/1 and list_managed/0 use exact Cinder labels" do
    stub_rpc(fn conn, %{"method" => "torrent-get", "arguments" => arguments} ->
      if arguments["fields"] == ["hashString", "labels"] do
        success(conn, %{
          "torrents" => [
            %{"hashString" => @hash, "labels" => ["cinder-op-123"]},
            %{"hashString" => "other", "labels" => ["not-cinder-op-123"]}
          ]
        })
      else
        success(conn, %{
          "torrents" => [
            %{
              "hashString" => @hash,
              "labels" => ["cinder-op-123"],
              "status" => 6,
              "percentDone" => 1.0,
              "error" => 0,
              "uploadRatio" => 1.75,
              "secondsSeeding" => 7200
            },
            %{"hashString" => "manual", "labels" => []}
          ]
        })
      end
    end)

    assert {:ok, @hash} = Transmission.find_by_operation_key("op-123")

    assert {:ok,
            [
              %{
                id: @hash,
                operation_key: "op-123",
                state: :completed,
                ratio: 1.75,
                seeding_time: 7200
              }
            ]} = Transmission.list_managed()
  end

  test "status/1 keeps a downloading torrent active despite a tracker warning" do
    stub_rpc(fn conn, %{"method" => "torrent-get"} ->
      success(conn, %{
        "torrents" => [
          %{
            "hashString" => @hash,
            "status" => 4,
            "percentDone" => 0.4,
            "rateDownload" => 5000,
            "eta" => 120,
            "peersSendingToUs" => 2,
            "error" => 1,
            "errorString" => "Tracker warning: bad announce",
            "downloadDir" => "/downloads",
            "name" => "Movie"
          }
        ]
      })
    end)

    assert {:ok, %{state: :downloading, reason: "Tracker warning: bad announce"}} =
             Transmission.status(@hash)
  end

  # #1602: status 0 below 100% is a stop of this torrent or of all of them, and status 3 waits
  # behind the download queue limit. Both are held on purpose; a local error (3) still fails.
  defp torrent(fields) do
    Map.merge(
      %{
        "hashString" => @hash,
        "percentDone" => 0.4,
        "rateDownload" => 0,
        "eta" => -1,
        "peersSendingToUs" => 0,
        "error" => 0,
        "errorString" => "",
        "downloadDir" => "/downloads",
        "name" => "Movie"
      },
      fields
    )
  end

  defp status_of(fields) do
    stub_rpc(fn conn, %{"method" => "torrent-get"} ->
      success(conn, %{"torrents" => [torrent(fields)]})
    end)

    Transmission.status(@hash)
  end

  test "status/1 reports a torrent waiting in the download queue as held" do
    assert {:ok, %{state: :downloading, client_paused: true}} = status_of(%{"status" => 3})
  end

  test "status/1 keeps a local error on a stopped torrent an error, with its reason" do
    assert {:ok, %{state: :error, reason: "No space left on device"} = report} =
             status_of(%{"status" => 0, "error" => 3, "errorString" => "No space left on device"})

    refute Map.has_key?(report, :client_paused)

    assert {:ok, %{state: :error, reason: "Stopped by the download client before completion."}} =
             status_of(%{"status" => 0, "error" => 3})
  end

  test "list_managed/0 lists a stopped torrent as downloading" do
    stub_rpc(fn conn, %{"method" => "torrent-get"} ->
      success(conn, %{
        "torrents" => [torrent(%{"status" => 0, "labels" => ["cinder-key-1"]})]
      })
    end)

    assert {:ok, [%{id: @hash, operation_key: "key-1", state: :downloading}]} =
             Transmission.list_managed()
  end

  test "files/1 and remove/2 implement the behavior contract" do
    stub_rpc(fn conn, request ->
      case request["method"] do
        "torrent-get" ->
          success(conn, %{
            "torrents" => [%{"files" => [%{"name" => "Movie/video.mkv"}]}]
          })

        "torrent-remove" ->
          assert request["arguments"] == %{
                   "ids" => [@hash],
                   "delete-local-data" => false
                 }

          success(conn, %{})
      end
    end)

    assert {:ok, ["Movie/video.mkv"]} = Transmission.files(@hash)
    assert :ok = Transmission.remove(@hash, delete_files: false)
  end

  test "health/0 requires label-capable Transmission and validates path mapping" do
    configure_path_mapping(nil, nil)

    stub_rpc(fn conn, %{"method" => "session-get"} ->
      success(conn, %{"version" => "4.0.6", "rpc-version" => 17})
    end)

    assert :ok = Transmission.health()
  end
end
