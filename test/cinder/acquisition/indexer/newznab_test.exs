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

  defp caps_requests do
    receive do
      {:request, _path, %{"t" => "caps"}} -> 1 + caps_requests()
    after
      0 -> 0
    end
  end

  defp key(query), do: Map.put(query, "apikey", @key)

  for adapter <- [Newznab, Torznab] do
    @adapter adapter
    @name adapter |> Module.split() |> List.last()

    describe "#{@name}: search/1 (an IMDb id)" do
      test "asks t=movie with the id's digits, id-scoped, with no category" do
        assert planned(@adapter, {:search, "tt0133093"}) ==
                 [{key(%{"extended" => "1", "t" => "movie", "imdbid" => "0133093"}), :id_scoped}]
      end

      test "pads a 6-digit id to 7 and cuts tt; a longer id goes out whole" do
        for {id, digits} <- [
              {"tt133093", "0133093"},
              {"133093", "0133093"},
              {"tt12345678", "12345678"}
            ] do
          assert planned(@adapter, {:search, id}) ==
                   [{key(%{"extended" => "1", "t" => "movie", "imdbid" => digits}), :id_scoped}]
        end
      end

      test "is not asked, with no text query in its place, when movie-search lacks imdbid" do
        for attrs <- [
              ~s(available="yes" supportedParams="q"),
              ~s(available="no" supportedParams="q,imdbid"),
              nil
            ] do
          assert planned(@adapter, {:search, "tt0133093"},
                   modes: %{@modes | "movie-search" => attrs}
                 ) == {:not_asked, :caps}
        end
      end

      test "plans nothing for an id that is not digits, with or without a leading tt" do
        for id <- ["nm0000123", "tt", "", "tt0133093x"] do
          assert planned(@adapter, {:search, id}) == {:not_asked, :caps}
        end
      end
    end

    describe "#{@name}: search_movie/3 (a standard movie, #1632)" do
      test "asks only t=movie by the id when movie-search lists imdbid, and no t=search" do
        assert planned(@adapter, {:search_movie, "tt0133093", "The Matrix 1999", []}) ==
                 [{key(%{"extended" => "1", "t" => "movie", "imdbid" => "0133093"}), :id_scoped}]
      end

      test "asks t=search with the text, scoped to 2000, when movie-search lacks imdbid" do
        for attrs <- [
              ~s(available="yes" supportedParams="q"),
              ~s(available="no" supportedParams="q,imdbid"),
              nil
            ] do
          assert planned(@adapter, {:search_movie, "tt0133093", "The Matrix 1999", []},
                   modes: %{@modes | "movie-search" => attrs}
                 ) ==
                   [
                     {key(%{
                        "extended" => "1",
                        "t" => "search",
                        "q" => "The Matrix 1999",
                        "cat" => "2000,2040"
                      }), :free_text}
                   ]
        end
      end

      test "takes the caller's categories for the text request" do
        assert planned(
                 @adapter,
                 {:search_movie, "tt0133093", "The Matrix 1999", [categories: [5070]]},
                 modes: %{@modes | "movie-search" => nil}
               ) ==
                 [
                   {key(%{
                      "extended" => "1",
                      "t" => "search",
                      "q" => "The Matrix 1999",
                      "cat" => "5070"
                    }), :free_text}
                 ]
      end

      test "sends no text to an indexer that lists imdbid, though the id is not digits" do
        for id <- ["nm0000123", "", "tt0133093x"] do
          assert planned(@adapter, {:search_movie, id, "The Matrix 1999", []}) ==
                   {:not_asked, :caps}
        end
      end

      test "is not asked without imdbid when search lacks q or its categories cover no movie" do
        no_imdbid = %{@modes | "movie-search" => ~s(available="yes" supportedParams="q")}

        assert planned(@adapter, {:search_movie, "tt0133093", "The Matrix 1999", []},
                 modes: %{no_imdbid | "search" => ~s(available="yes" supportedParams="imdbid")}
               ) == {:not_asked, :caps}

        assert planned(@adapter, {:search_movie, "tt0133093", "The Matrix 1999", []},
                 modes: no_imdbid,
                 categories: [5000, 7020]
               ) == {:not_asked, :caps}
      end

      test "a blank query plans no text request, and the id request still goes out" do
        for query <- ["", "   "] do
          assert planned(@adapter, {:search_movie, "tt0133093", query, []},
                   modes: %{@modes | "movie-search" => nil}
                 ) == {:not_asked, :caps}

          assert planned(@adapter, {:search_movie, "tt0133093", query, []}) ==
                   [
                     {key(%{"extended" => "1", "t" => "movie", "imdbid" => "0133093"}),
                      :id_scoped}
                   ]
        end
      end
    end

    describe "#{@name}: search_tv/3" do
      test "asks the TVDB id with its season, and the title with its season, in that order" do
        assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 2}) == [
                 {key(%{
                    "extended" => "1",
                    "t" => "tvsearch",
                    "tvdbid" => "81189",
                    "season" => "2"
                  }), :id_scoped},
                 {key(%{
                    "extended" => "1",
                    "t" => "tvsearch",
                    "q" => "Breaking Bad",
                    "season" => "2"
                  }), :free_text}
               ]
      end

      test "sends season 0 as 00 on both requests" do
        assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 0}) == [
                 {key(%{
                    "extended" => "1",
                    "t" => "tvsearch",
                    "tvdbid" => "81189",
                    "season" => "00"
                  }), :id_scoped},
                 {key(%{
                    "extended" => "1",
                    "t" => "tvsearch",
                    "q" => "Breaking Bad",
                    "season" => "00"
                  }), :free_text}
               ]
      end

      test "leaves season off the id request, and falls back to t=search, when tv-search lacks season" do
        modes = %{@modes | "tv-search" => ~s(available="yes" supportedParams="q,tvdbid")}

        assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 2}, modes: modes) == [
                 {key(%{"extended" => "1", "t" => "tvsearch", "tvdbid" => "81189"}), :id_scoped},
                 {key(%{
                    "extended" => "1",
                    "t" => "search",
                    "q" => "Breaking Bad",
                    "cat" => "5000,5070"
                  }), :free_text}
               ]
      end

      test "falls back to t=search for the title when tv-search lacks q" do
        modes = %{@modes | "tv-search" => ~s(available="yes" supportedParams="season,tvdbid")}

        assert planned(@adapter, {:search_tv, nil, "Breaking Bad", 2}, modes: modes) ==
                 [
                   {key(%{
                      "extended" => "1",
                      "t" => "search",
                      "q" => "Breaking Bad",
                      "cat" => "5000,5070"
                    }), :free_text}
                 ]
      end

      test "with no TVDB id asks only the title" do
        assert planned(@adapter, {:search_tv, nil, "Breaking Bad", 2}) ==
                 [
                   {key(%{
                      "extended" => "1",
                      "t" => "tvsearch",
                      "q" => "Breaking Bad",
                      "season" => "2"
                    }), :free_text}
                 ]
      end

      test "asks only the title when tv-search lacks tvdbid" do
        modes = %{@modes | "tv-search" => ~s(available="yes" supportedParams="q,season")}

        assert planned(@adapter, {:search_tv, 81_189, "Breaking Bad", 2}, modes: modes) ==
                 [
                   {key(%{
                      "extended" => "1",
                      "t" => "tvsearch",
                      "q" => "Breaking Bad",
                      "season" => "2"
                    }), :free_text}
                 ]
      end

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

      test "both queries share one caps fetch" do
        indexer = indexer!(type(@adapter))
        stub(caps_body())

        assert {:ok, [_by_id, _by_title]} =
                 @adapter.plan(indexer, {:search_tv, 81_189, "Breaking Bad", 2}, context())

        assert caps_requests() == 1
      end
    end

    describe "#{@name}: the free-text calls" do
      # `{call, default scope, the cat the default sends}`: the cat holds each id the caps list
      # (`@categories`) that the scope takes in.
      for {call, default, cat} <- [
            {:search_movie_query, "2000", "2000,2040"},
            {:search_tv_query, "5000", "5000,5070"},
            {:search_ebook_query, "7020", "7020"},
            {:search_audiobook_query, "3030", "3030"}
          ] do
        @call call
        @cat cat

        test "#{call} asks t=search scoped to #{default}, or to the caller's categories" do
          for opts <- [[], [categories: []]] do
            assert planned(@adapter, {@call, "Dune: Part Two", opts}) ==
                     [
                       {key(%{
                          "extended" => "1",
                          "t" => "search",
                          "q" => "Dune: Part Two",
                          "cat" => @cat
                        }), :free_text}
                     ],
                   inspect(opts)
          end

          assert planned(@adapter, {@call, "Dune", categories: [5070]}) ==
                   [
                     {key(%{"extended" => "1", "t" => "search", "q" => "Dune", "cat" => "5070"}),
                      :free_text}
                   ]
        end

        test "#{call} is not asked when search lacks q or the categories cover none of the scope" do
          assert planned(@adapter, {@call, "Dune", []},
                   modes: %{@modes | "search" => ~s(available="yes" supportedParams="imdbid")}
                 ) == {:not_asked, :caps}

          assert planned(@adapter, {@call, "Dune", []}, categories: [1000, 8000]) ==
                   {:not_asked, :caps}
        end
      end

      test "a 5070 scope reaches an indexer that lists TV/Anime under its own id, and sends that id" do
        tv_anime = ~s(<category id="5000" name="TV"><subcat id="5999" name="Anime"/></category>)

        assert planned(@adapter, {:search_tv_query, "Frieren", categories: [5070]},
                 categories: [tv_anime]
               ) ==
                 [
                   {key(%{"extended" => "1", "t" => "search", "q" => "Frieren", "cat" => "5999"}),
                    :free_text}
                 ]

        assert [{%{"cat" => "5000,5999"}, :free_text}] =
                 planned(@adapter, {:search_tv_query, "Frieren", categories: [5000]},
                   categories: [tv_anime]
                 )
      end

      test "a category maps by its name before its id" do
        movies = ~s(<category id="10000" name="Movies"/>)
        tv = ~s(<category id="2000" name="TV"/>)

        assert [{%{"cat" => "10000"}, :free_text}] =
                 planned(@adapter, {:search_movie_query, "Dune", []}, categories: [movies])

        assert planned(@adapter, {:search_movie_query, "Dune", []}, categories: [tv]) ==
                 {:not_asked, :caps}

        assert [{%{"cat" => "2000"}, :free_text}] =
                 planned(@adapter, {:search_tv_query, "Frieren", []}, categories: [tv])
      end

      test "a 2000 scope reaches an indexer that lists only 2040 and sends it 2040, and a 5070 scope one that lists only 5000 does not" do
        assert [{%{"cat" => "2040"}, :free_text}] =
                 planned(@adapter, {:search_movie_query, "Dune", []}, categories: [2040])

        assert planned(@adapter, {:search_tv_query, "Frieren", categories: [5070]},
                 categories: [5000]
               ) == {:not_asked, :caps}
      end
    end

    describe "#{@name}: the book calls" do
      for {call, default} <- [{:search_ebook, "7020"}, {:search_audiobook, "3030"}] do
        @call call
        @default default

        test "#{call} asks t=book with title and author, scoped to #{default}" do
          for opts <- [[], [categories: []]] do
            assert planned(@adapter, {@call, "Frank Herbert", "Dune", opts}) == [
                     {key(%{
                        "extended" => "1",
                        "t" => "book",
                        "title" => "Dune",
                        "author" => "Frank Herbert",
                        "cat" => @default
                      }), :id_scoped}
                   ],
                   inspect(opts)
          end
        end

        test "#{call} with a nil author asks the title alone, even when book-search lacks author" do
          modes = %{@modes | "book-search" => ~s(available="yes" supportedParams="title")}

          for modes <- [@modes, modes] do
            assert planned(@adapter, {@call, nil, "Dune", []}, modes: modes) ==
                     [
                       {key(%{
                          "extended" => "1",
                          "t" => "book",
                          "title" => "Dune",
                          "cat" => @default
                        }), :id_scoped}
                     ]
          end
        end

        test "#{call} takes the caller's categories" do
          assert [{%{"cat" => "7000,7020"}, :id_scoped}] =
                   planned(@adapter, {@call, nil, "Dune", categories: [7000]})
        end

        test "#{call} plans no request at all when book-search cannot take it" do
          for {author, attrs} <- [
                {nil, ~s(available="no" supportedParams="q,title,author")},
                {nil, nil},
                {nil, ~s(available="yes" supportedParams="q,author")},
                {"Frank Herbert", ~s(available="yes" supportedParams="q,title")}
              ] do
            assert planned(@adapter, {@call, author, "Dune", []},
                     modes: %{@modes | "book-search" => attrs}
                   ) == {:not_asked, :caps}
          end
        end

        test "#{call} is not asked when the categories cover none of its scope" do
          assert planned(@adapter, {@call, nil, "Dune", []}, categories: [2000, 5000]) ==
                   {:not_asked, :caps}
        end
      end
    end

    describe "#{@name}: requests" do
      test "keep the base URL's own path before the API path" do
        indexer =
          indexer!(type(@adapter), %{base_url: "https://host/prowlarr", api_path: "/5/api"})

        stub(caps_body())

        assert {:ok, [%{params: params}]} =
                 @adapter.plan(indexer, {:search, "tt0133093"}, context())

        assert_received {:request, "/prowlarr/5/api", %{"t" => "caps", "apikey" => @key}}

        assert {:ok, _response} =
                 Indexer.request(context(), @adapter.request_options(indexer, params))

        assert_received {:request, "/prowlarr/5/api", %{"t" => "movie", "apikey" => @key}}
      end

      test "carry no pinned certificates, whatever the configured Req options set (#1678)" do
        options = @adapter.request_options(indexer!(type(@adapter)), t: "caps")
        # The positive control: the options are the configured ones, with the stub plug.
        assert Keyword.fetch!(options, :plug) == {Req.Test, Cinder.NewznabStub}
        refute Keyword.has_key?(Keyword.get(options, :connect_options, []), :certificate_pins)
        refute Keyword.has_key?(options, :adapter)
      end

      test "go out as a GET whatever method the configured Req options set" do
        config = Application.get_env(:cinder, Newznab)
        req_options = Keyword.put(Keyword.fetch!(config, :req_options), :method, :post)
        ConfigCase.put_env(Newznab, Keyword.put(config, :req_options, req_options))

        options = @adapter.request_options(indexer!(type(@adapter)), t: "caps")
        assert Keyword.fetch!(options, :method) == :get
        assert Keyword.fetch!(options, :plug) == {Req.Test, Cinder.NewznabStub}
      end

      test "carry no apikey for an indexer with no key" do
        indexer = indexer!(type(@adapter), %{}, %{})

        assert planned(@adapter, {:search, "tt0133093"}, indexer: indexer) ==
                 [{%{"t" => "movie", "imdbid" => "0133093", "extended" => "1"}, :id_scoped}]
      end

      test "the planned requests hold no key" do
        indexer = indexer!(type(@adapter))
        stub(caps_body())

        assert {:ok, [_by_id, _by_title] = planned} =
                 @adapter.plan(indexer, {:search_tv, 81_189, "Breaking Bad", 2}, context())

        refute inspect(planned, limit: :infinity) =~ @key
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
    test "a Newznab search ends in extended=1, the stored pairs re-encoded, then the key; caps sends neither" do
      indexer =
        indexer!(:newznab, %{settings: %{"additional_parameters" => "&maxage=5&x=a%20b&flag"}})

      assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
               {["t=caps&apikey=#{@key}"],
                ["t=search&q=Dune&cat=2000%2C2040&extended=1&maxage=5&x=a+b&flag=&apikey=#{@key}"]}
    end

    test "a Torznab search ends in extended=1 then the key, and its caps send neither" do
      assert query_strings(Torznab, indexer!(:torznab), {:search_movie_query, "Dune", []}) ==
               {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&apikey=#{@key}"]}
    end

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

    test "every planned request carries them, an id-scoped one included" do
      indexer = indexer!(:newznab, %{settings: %{"additional_parameters" => "&maxage=5"}})

      assert query_strings(Newznab, indexer, {:search_tv, 81_189, "Breaking Bad", 2}) ==
               {["t=caps&apikey=#{@key}"],
                [
                  "t=tvsearch&tvdbid=81189&season=2&extended=1&maxage=5&apikey=#{@key}",
                  "t=tvsearch&q=Breaking+Bad&season=2&extended=1&maxage=5&apikey=#{@key}"
                ]}
    end

    test "a stored pair may not set a name the request relies on, capitalised or percent-encoded" do
      # Built past the write check, which lets these names through anyway.
      indexer = %{
        indexer!(:newznab)
        | settings: %{
            "additional_parameters" => "&t=caps&Cat=1&%71=x&o=json&limit=100&maxage=5"
          }
      }

      assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
               {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&maxage=5&apikey=#{@key}"]}
    end

    # PHP's `parse_str/2` reads `cat=2000&cat[]=5000` as `cat => ["5000"]`, so a bracketed name
    # would replace the planned value on a PHP Newznab server. The write check passes these; it
    # refuses a bracketed `apikey` or `passkey`, whose value sends no pair (the test below).
    test "a stored pair may not set a name the request relies on as a PHP array either" do
      for value <- [
            "&cat[]=5000&T[0]=x&o[]=json&maxage=5",
            "&%63at%5B%5D=5000&+cat+[]=1&maxage=5"
          ] do
        indexer = %{indexer!(:newznab) | settings: %{"additional_parameters" => value}}

        assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
                 {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&maxage=5&apikey=#{@key}"]},
               value
      end

      # The control: a bracketed name that is no reserved one goes out.
      indexer = %{indexer!(:newznab) | settings: %{"additional_parameters" => "&tags[]=a"}}

      assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
               {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&tags%5B%5D=a&apikey=#{@key}"]}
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

    test "a Torznab row sends no stored pair, whatever its settings hold" do
      indexer = %{indexer!(:torznab) | settings: %{"additional_parameters" => "&maxage=5"}}

      assert query_strings(Torznab, indexer, {:search_movie_query, "Dune", []}) ==
               {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1&apikey=#{@key}"]}
    end

    # `{stored value, the query string's tail before the key}`, one row per way the reading splits,
    # decodes, drops or refuses a value.
    for {value, tail} <- [
          {:none, ""},
          {"", ""},
          {"  ", ""},
          {"&&=x&", ""},
          {nil, ""},
          {5, ""},
          {"&a=1#x", ""},
          {"&%00=1", ""},
          {"?maxage=5", "&maxage=5"},
          {"??maxage=5&?a=1", "&maxage=5&a=1"},
          {"&a=1;b=2", "&a=1&b=2"},
          {"&a=b=c", "&a=b%3Dc"},
          {"&flag", "&flag="},
          {"&a=1+2&b=%C3%A9", "&a=1+2&b=%C3%A9"},
          {"&+maxage+=5", "&+maxage+=5"},
          {"&MaxAge=5", "&MaxAge=5"}
        ] do
      @value value
      @value_tail tail

      test "a stored #{inspect(value)} adds #{inspect(tail)}" do
        settings = if @value == :none, do: %{}, else: %{"additional_parameters" => @value}
        indexer = %{indexer!(:newznab) | settings: settings}

        assert query_strings(Newznab, indexer, {:search_movie_query, "Dune", []}) ==
                 {["t=caps&apikey=#{@key}"], ["#{@dune}&extended=1#{@value_tail}&apikey=#{@key}"]}
      end
    end

    test "search/3 sends them on the wire, after the planned parameters" do
      indexer = indexer!(:newznab, %{settings: %{"additional_parameters" => "&maxage=5"}})
      query_string_stub()

      assert {[], :asked} = Newznab.search(indexer, {:search_movie_query, "Dune", []}, context())

      assert received_query_strings() == [
               "t=caps&apikey=#{@key}",
               "#{@dune}&extended=1&maxage=5&apikey=#{@key}"
             ]
    end
  end

  describe "the caps fetch" do
    test "goes out as t=caps with the key, and its caps are stored", %{now: now} do
      indexer = indexer!(:newznab)
      stub(caps_body())

      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert_received {:request, "/api", %{"t" => "caps", "apikey" => @key}}

      assert %IndexerCaps{config_version: 1, fetched_at: ^now, caps: caps} =
               Repo.get!(IndexerCaps, indexer.id)

      assert %{"modes" => %{"movie-search" => ["q", "imdbid"]}, "categories" => categories} = caps

      assert categories == [
               %{"id" => 2000, "name" => "Movies", "subcats" => []},
               %{"id" => 2040, "name" => "Movies/HD", "subcats" => []},
               %{"id" => 3000, "name" => "Audio", "subcats" => []},
               %{"id" => 3030, "name" => "Audio/Audiobook", "subcats" => []},
               %{"id" => 5000, "name" => "TV", "subcats" => []},
               %{"id" => 5070, "name" => "TV/Anime", "subcats" => []},
               %{"id" => 7000, "name" => "Books", "subcats" => []},
               %{"id" => 7020, "name" => "Books/EBook", "subcats" => []}
             ]
    end

    test "a row 7 days minus one second old is used with no caps request", %{now: now} do
      indexer = indexer!(:newznab)
      stub(caps_body())
      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert caps_requests() == 1

      age(indexer, now, @seven_days_s - 1)
      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert caps_requests() == 0
    end

    test "a row 7 days plus one second old is fetched again before the request", %{now: now} do
      indexer = indexer!(:newznab)
      stub(caps_body())
      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert caps_requests() == 1

      age(indexer, now, @seven_days_s + 1)
      stub(caps_body(modes: %{@modes | "movie-search" => nil}))
      assert Newznab.plan(indexer, {:search, "tt0133093"}, context()) == {:not_asked, :caps}
      assert caps_requests() == 1
      assert %IndexerCaps{fetched_at: ^now} = Repo.get!(IndexerCaps, indexer.id)
    end

    test "a row stored under an older config_version is fetched again" do
      indexer = indexer!(:newznab)
      stub(caps_body())
      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert caps_requests() == 1

      {:ok, _row} = Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/api2"})
      {:ok, edited} = Indexers.fetch_with_secrets(indexer.id)
      assert edited.config_version == 2

      assert {:ok, _planned} = Newznab.plan(edited, {:search, "tt0133093"}, context())
      assert_received {:request, "/api2", %{"t" => "caps"}}
      assert %IndexerCaps{config_version: 2} = Repo.get!(IndexerCaps, indexer.id)

      # The control: the same version reads the row it just stored.
      assert {:ok, _planned} = Newznab.plan(edited, {:search, "tt0133093"}, context())
      assert caps_requests() == 0
    end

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

    test "deleting the configured indexer deletes its caps row" do
      indexer = indexer!(:newznab)
      stub(caps_body())
      assert {:ok, _planned} = Newznab.plan(indexer, {:search, "tt0133093"}, context())
      assert Repo.get(IndexerCaps, indexer.id)

      assert :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      refute Repo.get(IndexerCaps, indexer.id)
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
