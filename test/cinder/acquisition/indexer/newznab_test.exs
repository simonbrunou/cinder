defmodule Cinder.Acquisition.Indexer.NewznabTest do
  # The request half of the Newznab and Torznab adapters (#1652): which requests each seam call
  # plans from an indexer's caps, read through the caps table. Every planned request is sent
  # through `Cinder.Acquisition.Indexer.request/3` to the `Cinder.NewznabStub` plug, and the
  # assertions read the query the stub received, `apikey` and URL encoding included. Each case of
  # the request table runs once per adapter, since Torznab shares Newznab's generator; the caps
  # fetch cases run through Newznab alone.
  #
  # Not async: the caps table's clock is Native's global config.
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog

  alias Cinder.Acquisition.Indexer
  alias Cinder.Acquisition.Indexer.{Newznab, Torznab}
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerCaps
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @key "nzb-key-0123456789"
  # The planned parameters of `{:search_movie_query, "Dune", []}` against `caps_body/0`, as sent.
  @dune "t=search&q=Dune&cat=2000%2C2040"
  @seven_days_s 7 * 24 * 60 * 60

  @modes %{
    "search" => ~s(available="yes" supportedParams="q"),
    "tv-search" => ~s(available="yes" supportedParams="q,season,ep,tvdbid"),
    "movie-search" => ~s(available="yes" supportedParams="q,imdbid"),
    "book-search" => ~s(available="yes" supportedParams="q,title,author")
  }

  @categories [2000, 2040, 3000, 3030, 5000, 5070, 7000, 7020]

  setup do
    now = ~U[2026-11-26 12:00:00.000000Z]
    ConfigCase.put_env(Native, clock: fn -> now end)
    %{now: now}
  end

  defp caps_body(opts \\ []) do
    modes = Keyword.get(opts, :modes, @modes)
    categories = Keyword.get(opts, :categories, @categories)
    mode_lines = for {name, attrs} <- Enum.sort(modes), attrs, do: "<#{name} #{attrs}/>"

    category_lines =
      for entry <- categories,
          do: if(is_binary(entry), do: entry, else: Cinder.NewznabFixtures.category(entry))

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <caps><searching>#{mode_lines}</searching><categories>#{category_lines}</categories></caps>
    """
  end

  defp indexer!(type, overrides \\ %{}, secrets \\ %{"api_key" => @key}) do
    attrs =
      Map.merge(
        %{
          name: "Indexer #{System.unique_integer([:positive])}",
          type: type,
          base_url: "https://indexer.example",
          api_path: "/api"
        },
        overrides
      )

    {:ok, row} = Indexers.create(nil, attrs, secrets)
    {:ok, indexer} = Indexers.fetch_with_secrets(row.id)
    indexer
  end

  defp context, do: %{deadline_at: System.monotonic_time(:millisecond) + 90_000}

  # Answers `t=caps` with `caps` (a body, or a function of the conn) and every other request with
  # an empty RSS document, and reports each request's path and decoded query to the test.
  defp stub(caps) do
    test_pid = self()

    Req.Test.stub(Cinder.NewznabStub, fn conn ->
      send(test_pid, {:request, conn.request_path, conn.query_params})

      case {conn.query_params, caps} do
        {%{"t" => "caps"}, fun} when is_function(fun, 1) -> fun.(conn)
        {%{"t" => "caps"}, body} -> Plug.Conn.send_resp(conn, 200, body)
        _search -> Plug.Conn.send_resp(conn, 200, "<rss/>")
      end
    end)
  end

  # Plans one seam call against an indexer whose caps the stub answers, sends every planned
  # request, and answers each one's decoded query (the caps fetch left out) with its origin.
  defp planned(adapter, query, opts \\ []) do
    indexer = Keyword.get_lazy(opts, :indexer, fn -> indexer!(type(adapter)) end)
    stub(caps_body(opts))

    case adapter.plan(indexer, query, context()) do
      {:ok, planned} ->
        drain_caps_requests()

        for %{params: params, origin: origin} <- planned do
          options = adapter.request_options(indexer, params)
          assert {:ok, %Req.Response{status: 200}} = Indexer.request(context(), options)
          assert_received {:request, "/api", query}
          {query, origin}
        end

      other ->
        other
    end
  end

  defp type(Newznab), do: :newznab
  defp type(Torznab), do: :torznab

  defp drain_caps_requests do
    receive do
      {:request, _path, %{"t" => "caps"}} -> drain_caps_requests()
    after
      0 -> :ok
    end
  end

  defp key(query), do: Map.put(query, "apikey", @key)

  for adapter <- [Newznab, Torznab] do
    @adapter adapter
    @name adapter |> Module.split() |> List.last()

    describe "#{@name}: search/1 (an IMDb id)" do
      test "plans nothing for an id that is not digits, with or without a leading tt" do
        for id <- ["nm0000123", "tt", "", "tt0133093x"] do
          assert planned(@adapter, {:search, id}) == {:not_asked, :caps}
        end
      end
    end

    describe "#{@name}: search_tv/3" do
      test "with no tv-search falls back to t=search scoped to TV, and to nothing without it" do
        modes = %{@modes | "tv-search" => nil}

        assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 2}, modes: modes) ==
                 [
                   {key(%{
                      "extended" => "1",
                      "t" => "search",
                      "q" => "Breaking Bad",
                      "cat" => "5000,5070"
                    }), :free_text}
                 ]

        for {modes, categories} <- [
              {%{modes | "search" => ~s(available="yes" supportedParams="tvdbid")}, @categories},
              {%{modes | "search" => nil}, @categories},
              {modes, [2000, 7020]}
            ] do
          assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 2},
                   modes: modes,
                   categories: categories
                 ) == {:not_asked, :caps}
        end
      end
    end

    describe "#{@name}: requests" do
      test "carry no apikey for an indexer with no key" do
        indexer = indexer!(type(@adapter), %{}, %{})

        assert planned(@adapter, {:search, "tt0133093"}, indexer: indexer) ==
                 [{%{"t" => "movie", "imdbid" => "0133093", "extended" => "1"}, :id_scoped}]
      end
    end
  end

  # Plans `query` for `indexer` against a stub that answers `caps_body/0` and reports each raw
  # query string, then sends every planned request: `{caps, searches}`, the query strings of the
  # caps fetch and of the planned requests in order. A raw string shows a duplicate key and the
  # encoding that the decoded `conn.query_params` hides.
  defp query_strings(adapter, indexer, query) do
    query_string_stub()
    assert {:ok, planned} = adapter.plan(indexer, query, context())
    caps = received_query_strings()

    for %{params: params} <- planned do
      assert {:ok, %Req.Response{status: 200}} =
               Indexer.request(context(), adapter.request_options(indexer, params))
    end

    {caps, received_query_strings()}
  end

  defp query_string_stub do
    test_pid = self()

    Req.Test.stub(Cinder.NewznabStub, fn conn ->
      send(test_pid, {:query_string, conn.query_string})

      case conn.query_params do
        %{"t" => "caps"} -> Plug.Conn.send_resp(conn, 200, caps_body())
        _search -> Plug.Conn.send_resp(conn, 200, "<rss><channel/></rss>")
      end
    end)
  end

  defp received_query_strings do
    receive do
      {:query_string, query_string} -> [query_string | received_query_strings()]
    after
      0 -> []
    end
  end

  describe "extended=1 and the additional parameters (#1742)" do
    test "with no key, caps go out as t=caps alone and a search ends in the stored pairs" do
      indexer =
        indexer!(:newznab, %{settings: %{"additional_parameters" => "&maxage=5"}}, %{})

      assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
               {["t=caps"], ["#{@dune}&extended=1&maxage=5"]}

      assert query_strings(
               Torznab,
               indexer!(:torznab, %{}, %{}),
               {:search_movie_query, "Dune", []}
             ) ==
               {["t=caps"], ["#{@dune}&extended=1"]}
    end

    # Each name the request table, the scope, the answer format, paging and the key rest on.
    # Leaving any of the first 13 out of the drop turns its row red. `apikey` and `passkey` are
    # refused whole by the write check's reading before the drop sees them, so the pair beside them
    # goes too, and taking those two out of the drop leaves their rows green.
    for {name, tail} <- [
          {"t", "&maxage=5"},
          {"o", "&maxage=5"},
          {"q", "&maxage=5"},
          {"cat", "&maxage=5"},
          {"imdbid", "&maxage=5"},
          {"tvdbid", "&maxage=5"},
          {"season", "&maxage=5"},
          {"ep", "&maxage=5"},
          {"title", "&maxage=5"},
          {"author", "&maxage=5"},
          {"extended", "&maxage=5"},
          {"limit", "&maxage=5"},
          {"offset", "&maxage=5"},
          {"apikey", ""},
          {"passkey", ""}
        ] do
      @reserved name
      @tail tail

      @outcome if(tail == "", do: "drops the whole value", else: "is dropped")

      test "a stored #{name}= #{@outcome}, in a capitalised, spaced or percent-encoded spelling too" do
        encoded =
          @reserved |> String.to_charlist() |> Enum.map_join(&"%#{Integer.to_string(&1, 16)}")

        for spelling <- [@reserved, String.upcase(@reserved), "+#{@reserved}+", encoded] do
          indexer = %{
            indexer!(:newznab)
            | settings: %{"additional_parameters" => "&#{spelling}=0&maxage=5"}
          }

          assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
                   {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1#{@tail}&apikey=#{@key}"]},
                 spelling
        end
      end
    end

    test "a value that names a credential sends none of its pairs, and the key only as stored" do
      for value <- [
            "&ApiKey=evil",
            "&a=1;apikey=evil",
            "&passkey=evil",
            "&%61pikey=evil",
            "&apikey[]=evil&passkey[x]=evil&maxage=5"
          ] do
        keyed = %{indexer!(:newznab) | settings: %{"additional_parameters" => value}}

        assert query_strings(Newznab, keyed, {:search_movie_query, "Dune", []}) ==
                 {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&apikey=#{@key}"]},
               value

        keyless = %{indexer!(:newznab, %{}, %{}) | settings: %{"additional_parameters" => value}}

        assert query_strings(Newznab, keyless, {:search_movie_query, "Dune", []}) ==
                 {["t=caps"], ["#{@dune}&extended=1"]},
               value
      end
    end
  end

  describe "the caps fetch" do
    test "a failed fetch with an expired or stale row present fails and plans nothing", %{
      now: now
    } do
      for stale <- [:expired, :version] do
        indexer = indexer!(:newznab)
        stub(caps_body())
        assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())

        case stale do
          :expired -> age(indexer, now, @seven_days_s + 1)
          :version -> Repo.update_all(IndexerCaps, set: [config_version: 0])
        end

        stub(&Plug.Conn.send_resp(&1, 503, "down"))

        assert Newznab.plan(indexer, {:search, "tt0133093"}, context()) ==
                 {:failed, {:http_status, 503}}

        refute_received {:request, _path, %{"t" => "movie"}}
      end
    end

    for {name, answer, tag} <- [
          {"a refused connection", {:transport, :econnrefused}, :connection_refused},
          {"an unknown host", {:transport, :nxdomain}, :dns},
          {"a redirect", {:status, 302, ""}, {:http_status, 302}},
          {"an <error> answer on HTTP 200",
           {:status, 200, ~s(<error code="100" description="Incorrect user credentials"/>)},
           {:rejected_credentials, {:code, 100}}},
          {"an RSS answer to a caps request", {:status, 200, ~s(<rss><channel/></rss>)},
           :bad_response},
          {"a JSON body labelled JSON on HTTP 401", {:json_status, 401, "{apikey=x"},
           {:rejected_credentials, {:http_status, 401}}},
          {"an HTML page on HTTP 200", {:status, 200, "<html><body>Login</body></html>"},
           :bad_response},
          {"a body that is not XML", {:status, 200, "oops"}, :bad_response},
          {"a JSON body", {:json, %{"caps" => true}}, :bad_response},
          {"a declaration in a caps body", {:status, 200, "<!DOCTYPE caps>" <> "<caps/>"},
           :bad_response}
        ] do
      @answer answer
      @tag_name tag

      test "#{name} fails the indexer with #{inspect(tag)}" do
        indexer = indexer!(:newznab)

        stub(fn conn ->
          case @answer do
            {:transport, reason} -> Req.Test.transport_error(conn, reason)
            {:status, status, body} -> Plug.Conn.send_resp(conn, status, body)
            {:json, body} -> Req.Test.json(conn, body)
            {:json_status, status, body} -> json_resp(conn, status, body)
          end
        end)

        assert Newznab.plan(indexer, {:search, "tt0133093"}, context()) == {:failed, @tag_name}
        refute Repo.get(IndexerCaps, indexer.id)
      end
    end

    test "an HTTP 500 that echoes the key leaves no trace of it in the error or the log" do
      indexer = indexer!(:newznab)

      stub(fn conn ->
        Plug.Conn.send_resp(
          conn,
          500,
          "bad key #{conn.query_params["apikey"]} at #{conn.request_path}"
        )
      end)

      log =
        capture_log([level: :debug], fn ->
          send(self(), {:answer, Newznab.plan(indexer, {:search, "tt0133093"}, context())})
        end)

      assert_received {:answer, {:failed, {:http_status, 500}} = answer}
      # The control: the stub got the key, so a leak would have a key to carry.
      assert_received {:request, "/api", %{"apikey" => @key}}
      refute inspect(answer, limit: :infinity) =~ @key
      refute log =~ @key
    end

    test "with no time left sends nothing and reads as the deadline" do
      indexer = indexer!(:newznab)
      stub(caps_body())

      spent = %{deadline_at: System.monotonic_time(:millisecond) - 1}
      assert Newznab.plan(indexer, {:search, "tt0133093"}, spent) == {:failed, :deadline}

      refute_received {:request, _path, _query}
    end
  end

  defp json_resp(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, body)
  end

  defp age(indexer, now, seconds) do
    {1, _rows} =
      IndexerCaps
      |> where(configured_indexer_id: ^indexer.id)
      |> Repo.update_all(set: [fetched_at: DateTime.add(now, -seconds, :second)])
  end
end
