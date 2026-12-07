defmodule Cinder.Acquisition.IndexerSource.ProwlarrTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.NzbFixture

  test "search_movie_query/2 sends the caller's categories in place of the movie category and retains anime metadata" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      assert conn.params == %{
               "query" => "Kimi no Na wa 2016",
               "type" => "search",
               "categories" => "5070"
             }

      Req.Test.json(conn, [
        nil,
        %{"title" => nil, "downloadUrl" => "http://prowlarr:9696/bad"},
        %{
          "title" => "[Group] Kimi no Na wa (2016) [1080p]",
          "size" => 8_000_000_000,
          "downloadUrl" => "http://prowlarr:9696/movie/1",
          "protocol" => "torrent",
          "categories" => [%{"id" => 5070}, %{"id" => "not-an-integer"}],
          "indexerId" => 12,
          "publishDate" => "2026-07-13T10:00:00Z"
        }
      ])
    end)

    assert {:ok, [result]} =
             Prowlarr.search_movie_query("Kimi no Na wa 2016", categories: [5070])

    assert result.category_ids == [5070]
    assert result.indexer_id == 12
    assert result.published_at == ~U[2026-07-13 10:00:00Z]
    assert result.query_origins == [:free_text]
  end

  test "search_tv_query/2 uses tvsearch and drops entries without a usable URL" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      assert conn.params["query"] == "ワンピース 1122"
      assert conn.params["type"] == "tvsearch"
      assert conn.params["categories"] == "5070"

      Req.Test.json(conn, [
        %{"title" => "No URL", "downloadUrl" => 42},
        %{
          "title" => "[Group] ワンピース - 1122 [1080p]",
          "size" => "unknown",
          "downloadUrl" => "   ",
          "magnetUrl" => "magnet:?xt=urn:btih:onepiece",
          "protocol" => %{"bad" => true},
          "categories" => "bad",
          "indexerId" => "bad",
          "publishDate" => "bad"
        }
      ])
    end)

    assert {:ok, [result]} = Prowlarr.search_tv_query("ワンピース 1122", categories: [5070])
    assert result.size == nil
    assert result.protocol == :torrent
    assert result.category_ids == []
    assert result.indexer_id == nil
    assert result.published_at == nil
    assert result.query_origins == [:free_text]
  end

  test "search_tv/3 queries tvsearch by TVDB id + title + season and normalizes results" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      assert conn.request_path == "/api/v1/search"
      assert conn.params["type"] == "tvsearch"
      assert Plug.Conn.get_req_header(conn, "x-api-key") == ["test-key"]

      case conn.params["query"] do
        "{TvdbId:1396}{Season:1}" ->
          Req.Test.json(conn, [
            %{
              "title" => "Breaking.Bad.S01E01.1080p.BluRay.x264-GRP",
              "size" => 2_000_000_000,
              "downloadUrl" => "http://prowlarr:9696/file/1",
              "seeders" => 30,
              "protocol" => "torrent",
              "tvdbId" => 1396
            }
          ])

        "Breaking Bad {Season:1}" ->
          Req.Test.json(conn, [])
      end
    end)

    assert {:ok, [result]} = Prowlarr.search_tv(1396, "Breaking Bad", 1)

    assert result == %{
             title: "Breaking.Bad.S01E01.1080p.BluRay.x264-GRP",
             size: 2_000_000_000,
             download_url: "http://prowlarr:9696/file/1",
             download_url_origin: "http://prowlarr:9696",
             protocol: :torrent,
             category_ids: [],
             indexer_id: nil,
             indexer_source: "prowlarr",
             indexer_name: nil,
             tvdb_id: 1396,
             published_at: nil,
             query_origins: [:id_scoped]
           }
  end

  test "search_tv/3 keeps one side's results when the other query fails" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      case conn.params["query"] do
        "{TvdbId:1396}{Season:1}" ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})

        "Breaking Bad {Season:1}" ->
          Req.Test.json(conn, [
            %{"title" => "BB.S01.Scraper.Only", "downloadUrl" => "http://prowlarr:9696/file/2"}
          ])
      end
    end)

    assert {:ok, [%{title: "BB.S01.Scraper.Only", query_origins: [:free_text]}]} =
             Prowlarr.search_tv(1396, "Breaking Bad", 1)
  end

  test "search_tv/3 falls back to a free-text season-0 query when tvdb_id is nil" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      assert conn.params["query"] == "Breaking Bad {Season:0}"
      assert conn.params["type"] == "tvsearch"
      Req.Test.json(conn, [])
    end)

    assert {:ok, []} = Prowlarr.search_tv(nil, "Breaking Bad", 0)
  end

  test "search_tv/3 returns an error tuple on a non-200 status" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})
    end)

    assert {:error, {:prowlarr_status, 500}} = Prowlarr.search_tv(1396, "Breaking Bad", 1)
  end

  # #1739: the movie and TV callbacks tag their rows, and an error answer passes through as it is.
  test "search_movie/3, search_movie_query/2 and search_tv_query/2 answer Prowlarr's error as it is" do
    calls = [
      fn -> Prowlarr.search_movie("tt1375666", "Inception 2010", []) end,
      fn -> Prowlarr.search_movie_query("Inception 2010", []) end,
      fn -> Prowlarr.search_tv_query("Show", categories: [5070]) end
    ]

    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})
    end)

    assert Enum.map(calls, & &1.()) == List.duplicate({:error, {:prowlarr_status, 500}}, 3)

    Req.Test.stub(Cinder.ProwlarrStub, &Req.Test.json(&1, %{"unexpected" => true}))
    assert Enum.map(calls, & &1.()) == List.duplicate({:error, :unexpected_response}, 3)
  end

  test "search/1 does not forward its API key across redirects" do
    parent = self()

    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
        if conn.host == "attacker.test" do
          send(parent, {:attacker_called, Plug.Conn.get_req_header(conn, "x-api-key")})
          Req.Test.json(conn, [])
        else
          conn
          |> Plug.Conn.put_resp_header("location", "https://attacker.test/search")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:prowlarr_status, ^status}} = Prowlarr.search("tt1375666")
      refute_received {:attacker_called, _}
    end
  end

  describe "fetch_download/3" do
    # The options a client builds, with the test seams `Cinder.Download.Client.Fetch` reads.
    defp fetch_opts(extra) do
      [
        max_bytes: 1024,
        error_tag: :torrent_fetch_status,
        allow_magnet: true,
        plug: {Req.Test, Cinder.ProwlarrFetchStub},
        resolver: fn _host -> {:ok, [{93, 184, 216, 34}]} end
      ] ++ extra
    end

    defp stub_fetch(fun) do
      test_pid = self()

      Req.Test.stub(Cinder.ProwlarrFetchStub, fn conn ->
        send(test_pid, {:fetched, conn.host, conn.request_path})
        fun.(conn)
      end)
    end

    # `Cinder.Download` adds the intent's provenance to the options; `Fetch` reads none of it.
    test "fetches the same way with the provenance keys in the options" do
      nzb = NzbFixture.minimal()
      stub_fetch(&Plug.Conn.send_resp(&1, 200, nzb))

      opts = fetch_opts(indexer_source: "prowlarr", indexer_id: 7, credentials_version: 2)

      assert {:ok, ^nzb} =
               Prowlarr.fetch_download(
                 "https://indexer.example/dl/2",
                 "https://indexer.example",
                 opts
               )

      assert_received {:fetched, "indexer.example", "/dl/2"}
    end
  end
end
