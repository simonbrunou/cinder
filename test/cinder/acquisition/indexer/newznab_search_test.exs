defmodule Cinder.Acquisition.Indexer.NewznabSearchTest do
  # The per-type contract loop (#1624 point 2, #1653) over the Newznab and Torznab adapters, each
  # configured indexer behind the `Cinder.NewznabStub` plug (`Cinder.NewznabFixtures.route/1`):
  # required fields, the 1,000-row cap, the per-answer dedupe, the answer classes, caps that cannot
  # take the query, and the key-echo case. The class cases run through the real
  # `Cinder.Acquisition.IndexerSource.Native`, so each asserts the reason the report carries, and
  # call the parser directly beside it. The Cardigann adapter (#1671) has its own file,
  # `cardigann_search_test.exs`, since its answers are HTML pages.
  #
  # Not async: Native's clock and the caps table's clock are Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures
  import ExUnit.CaptureLog

  alias Cinder.Acquisition.Indexer.{Newznab, NewznabAnswer, Torznab}
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @now ~U[2026-11-26 12:00:00Z]

  @adapters [{Newznab, :newznab, :usenet}, {Torznab, :torznab, :torrent}]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp context, do: %{deadline_at: System.monotonic_time(:millisecond) + 90_000}

  defp link(:newznab, url), do: {:nzb, url}
  defp link(:torznab, url), do: {:torrent, url}

  defp delete!(indexer), do: :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  # The Cardigann adapter's contract cases are in `cardigann_search_test.exs`: its pages are HTML.
  test "Native's adapter map names the three adapters, as config/config.exs sets it" do
    assert Application.fetch_env!(:cinder, :indexer_adapters) == %{
             newznab: Newznab,
             torznab: Torznab,
             cardigann: Cinder.Acquisition.Indexer.Cardigann
           }
  end

  for {adapter, type, protocol} <- @adapters do
    @adapter adapter
    @type_name type
    @protocol protocol

    describe "#{inspect(adapter)}" do
      test "a search answers rows with the type's protocol and the request's query origin" do
        indexer = indexer!(@type_name, "a.example")

        route(%{
          "a.example" => fn _conn, query ->
            if query["t"] == "movie",
              do: rss([item("Movie.1999.1080p", link(@type_name, "https://a.example/1"))]),
              else: :default
          end
        })

        assert {[row], :asked} = @adapter.search(indexer, {:search, "tt0133093"}, context())

        assert row == %{
                 title: "Movie.1999.1080p",
                 download_url: "https://a.example/1",
                 download_url_origin: "https://a.example",
                 protocol: @protocol,
                 # The fixture's enclosure length.
                 size: 1,
                 category_ids: nil,
                 published_at: ~U[2026-11-25 10:30:00Z],
                 tvdb_id: nil,
                 query_origins: [:id_scoped]
               }

        # One request per query, with no limit or offset.
        assert [%{"t" => "movie", "imdbid" => "0133093"} = sent] = searches("a.example")
        refute Map.has_key?(sent, "limit") or Map.has_key?(sent, "offset")
      end

      test "a row missing a required field is dropped and the others kept" do
        indexer = indexer!(@type_name, "a.example")

        body =
          rss([
            item("", link(@type_name, "https://a.example/blank")),
            item(String.duplicate("a", 1025), link(@type_name, "https://a.example/long")),
            "<item><title>No.Link</title></item>",
            item("Kept", link(@type_name, "https://a.example/kept"))
          ])

        route(%{
          "a.example" => fn _conn, query -> if query["t"] == "movie", do: body, else: :default end
        })

        assert {[%{title: "Kept"}], :asked} =
                 @adapter.search(indexer, {:search, "tt0133093"}, context())
      end

      test "at most 1,000 rows per query, and a repeated link inside one answer is dropped" do
        indexer = indexer!(@type_name, "a.example")

        items =
          [item("First", link(@type_name, "https://a.example/0"))] ++
            for(n <- 0..1000, do: item("N#{n}", link(@type_name, "https://a.example/#{n}")))

        route(%{
          "a.example" => fn _conn, query ->
            if query["t"] == "movie", do: rss(items), else: :default
          end
        })

        assert {rows, :asked} = @adapter.search(indexer, {:search, "tt0133093"}, context())
        assert length(rows) == 1000
        assert hd(rows).title == "First"
        assert rows |> Enum.map(& &1.download_url) |> Enum.uniq() |> length() == 1000
        assert List.last(rows).download_url == "https://a.example/999"
      end

      test "caps that cannot take the query make the indexer not asked, beside a positive control" do
        no_imdb = indexer!(@type_name, "a.example")
        imdb = indexer!(@type_name, "b.example")
        movie_q_only = %{"movie-search" => ~s(available="yes" supportedParams="q")}

        route(%{
          "a.example" => fn _conn, query ->
            if query["t"] == "caps", do: caps(modes: movie_q_only), else: flunk("asked")
          end,
          "b.example" => fn _conn, _query -> :default end
        })

        assert @adapter.search(no_imdb, {:search, "tt0133093"}, context()) ==
                 {[], {:not_asked, :caps}}

        assert searches("a.example") == []

        assert {[], :asked} = @adapter.search(imdb, {:search, "tt0133093"}, context())
        assert [%{"t" => "movie"}] = searches("b.example")
      end

      test "a query error on the text query keeps the id-scoped rows and fails the indexer" do
        indexer = indexer!(@type_name, "a.example")

        route(%{
          "a.example" => fn _conn, query ->
            case query do
              %{"t" => "tvsearch", "tvdbid" => "81189"} ->
                rss([item("Show.S01E01", link(@type_name, "https://a.example/id"))])

              %{"t" => "tvsearch", "q" => "Show"} ->
                {400, error(201, "Incorrect parameter (q)")}

              _caps ->
                :default
            end
          end
        })

        assert {[%{title: "Show.S01E01", query_origins: [:id_scoped]}],
                {:failed, {:indexer_error, 201}}} =
                 @adapter.search(indexer, {:search_tv, 81_189, "Show", 1}, context())

        assert length(searches("a.example")) == 2
      end

      test "a query error on the id query still sends the text query" do
        indexer = indexer!(@type_name, "a.example")

        route(%{
          "a.example" => fn _conn, query ->
            case query do
              %{"tvdbid" => _id} ->
                error(300, "No such item")

              %{"q" => "Show"} ->
                rss([item("Show.S01E01", link(@type_name, "https://a.example/q"))])

              _caps ->
                :default
            end
          end
        })

        assert {[%{query_origins: [:free_text]}], {:failed, {:indexer_error, 300}}} =
                 @adapter.search(indexer, {:search_tv, 81_189, "Show", 1}, context())
      end

      test "any other failure stops the search, keeps earlier rows and outranks a query error" do
        indexer = indexer!(@type_name, "a.example")

        for {id_answer, text_answer, titles, outcome} <- [
              {rss([item("Id", link(@type_name, "https://a.example/id"))]), {503, "down"}, ["Id"],
               {:failed, {:http_status, 503}}},
              {error(201, "Incorrect parameter"), {401, ""}, [],
               {:failed, :rejected_credentials}},
              {error(201, "Incorrect parameter"), {429, [{"retry-after", "60"}], ""}, [],
               {:failed, {:limit, ~U[2026-11-26 12:01:00Z]}}}
            ] do
          route(%{
            "a.example" => fn _conn, query ->
              case query do
                %{"tvdbid" => _id} -> id_answer
                %{"q" => _q} -> text_answer
                _caps -> :default
              end
            end
          })

          assert {rows, ^outcome} =
                   @adapter.search(indexer, {:search_tv, 81_189, "Show", 1}, context())

          assert Enum.map(rows, & &1.title) == titles
          # Each failure backs the indexer off; the next case asks it from a clean state.
          clear_status!(indexer)
        end

        # A stop on the id query sends no text query.
        route(%{
          "a.example" => fn _conn, query ->
            case query do
              %{"tvdbid" => _id} -> {401, ""}
              %{"q" => _q} -> flunk("text query sent")
              _caps -> :default
            end
          end
        })

        _drained = searches("a.example")

        assert {[], {:failed, :rejected_credentials}} =
                 @adapter.search(indexer, {:search_tv, 81_189, "Show", 1}, context())

        assert [%{"tvdbid" => "81189"}] = searches("a.example")
      end

      test "a deadline after a query error keeps the query error, so the indexer reads failed" do
        indexer = indexer!(@type_name, "a.example")
        test_pid = self()

        # The caps go in the table first, so the timed search sends only its two queries.
        route(%{"a.example" => fn _conn, _query -> :default end})
        assert {[], :asked} = @adapter.search(indexer, {:search, "tt0133093"}, context())

        deadline_at = System.monotonic_time(:millisecond) + 2_000

        # The id query answers at once; the text query never answers, so the deadline cuts it.
        route(%{
          "a.example" => fn _conn, query ->
            case query do
              %{"tvdbid" => _id} ->
                error(201, "Incorrect parameter")

              %{"q" => _q} ->
                send(test_pid, :text_sent)
                Process.sleep(:infinity)
            end
          end
        })

        assert {[], {:failed, {:indexer_error, 201}}} =
                 @adapter.search(indexer, {:search_tv, 81_189, "Show", 1}, %{
                   deadline_at: deadline_at
                 })

        # The control: the text query was sent, so the deadline, not a stop, ended it.
        assert_received :text_sent
      end

      test "a search answer labelled JSON is read as its status, not decoded" do
        indexer = indexer!(@type_name, "a.example")

        route(%{
          "a.example" => fn _conn, query ->
            if query["t"] == "caps",
              do: :default,
              else: {401, [{"content-type", "application/json"}], "{apikey=x"}
          end
        })

        assert @adapter.search(indexer, {:search, "tt0133093"}, context()) ==
                 {[], {:failed, :rejected_credentials}}
      end

      test "caps and a search answer in the ISO-8859-1 their declaration names read as text (#1754)" do
        indexer = indexer!(@type_name, "a.example")

        latin1 = fn body ->
          body
          |> String.replace(~s(encoding="UTF-8"), ~s(encoding="ISO-8859-1"))
          |> :unicode.characters_to_binary(:utf8, :latin1)
        end

        body = rss([item("Amélie.2001.1080p", link(@type_name, "https://a.example/1"))])

        route(%{
          "a.example" => fn _conn, query ->
            answer = if query["t"] == "caps", do: caps(), else: body
            # The header's charset is never read: the declaration alone names it.
            {200, [{"content-type", "application/xml; charset=utf-8"}], latin1.(answer)}
          end
        })

        assert {[row], :asked} = @adapter.search(indexer, {:search, "tt0211915"}, context())
        assert row.title == "Amélie.2001.1080p"
        # The per-indexer Test refetches the caps, then sends its own search.
        assert @adapter.test(indexer, context(), & &1) == {:ran, :test_success}
        # The control: the wire body holds the byte 0xE9, which is not UTF-8.
        assert latin1.(body) =~ <<0xE9>>
        refute String.valid?(latin1.(body))
      end

      test "the key-echo case: neither the error, the report nor the log holds the key" do
        indexer = indexer!(@type_name, "a.example")
        test_pid = self()

        route(%{
          "a.example" => fn conn, query ->
            send(test_pid, {:key, query["apikey"]})

            case query do
              %{"t" => "caps"} ->
                :default

              %{"t" => "movie"} ->
                {429, [{"x-key", query["apikey"]}], error(500, "limit #{query["apikey"]}")}

              _later ->
                Req.Test.transport_error(conn, :econnrefused)
            end
          end
        })

        log =
          capture_log([level: :debug], fn ->
            # Native asks first. The limit it records would make each later request skip the
            # indexer, so the state is cleared before each of the adapter's own searches below.
            send(self(), {:native, Native.search("tt0133093")})
            clear_status!(indexer)
            send(self(), {:first, @adapter.search(indexer, {:search, "tt0133093"}, context())})
            clear_status!(indexer)

            send(
              self(),
              {:later, @adapter.search(indexer, {:search_tv_query, "Show", []}, context())}
            )
          end)

        # The control: the stub got the key, so a leak would have a key to carry.
        assert_received {:key, key}
        assert key == key()

        assert_received {:first, {[], {:failed, {:limit, ~U[2026-11-26 13:00:00Z]}}} = first}
        assert_received {:native, {:error, {:no_indexer_answered, report}}}
        assert_received {:later, {[], {:failed, :connection_refused}} = later}

        for term <- [first, report, later] do
          refute inspect(term, limit: :infinity, printable_limit: :infinity) =~ key()
        end

        refute log =~ key()
      end
    end
  end

  # One row per class case: the answer the failing indexer gives, its class as the parser gives
  # it, and the reason Native's report carries. A transport row's class is the tag
  # `Cinder.Acquisition.Indexer.request/3` gives.
  @class_cases [
    {"HTTP 401", {401, [], ""}, {:rejected_credentials, {:http_status, 401}},
     :rejected_credentials},
    {"HTTP 429 disabled till, with Retry-After",
     {429, [{"retry-after", "600"}],
      error(429, "Indexer is disabled till 11/26/2026 13:00:00 due to recent failures.")},
     {:disabled_till, ~U[2026-11-26 12:10:00Z]}, {:http_status, 429}},
    {"HTTP 429 with Retry-After: 120", {429, [{"retry-after", "120"}], ""},
     {:limit, ~U[2026-11-26 12:02:00Z]}, {:limit, ~U[2026-11-26 12:02:00Z]}},
    {"HTTP 429 with an HTTP-date Retry-After",
     {429, [{"retry-after", "Thu, 26 Nov 2026 15:30:00 GMT"}], ""},
     {:limit, ~U[2026-11-26 15:30:00Z]}, {:limit, ~U[2026-11-26 15:30:00Z]}},
    {"HTTP 429 with Retry in 7 minutes",
     {429, [], error(500, "Request limit reached. Retry in 7 minutes.")},
     {:limit, ~U[2026-11-26 12:07:00Z]}, {:limit, ~U[2026-11-26 12:07:00Z]}},
    {"HTTP 429 with no wait", {429, [], ""}, {:limit, nil}, {:limit, ~U[2026-11-26 13:00:00Z]}},
    {"HTTP 410", {410, [], error(410, "Indexer is disabled")}, {:http_status, 410},
     {:http_status, 410}},
    {"HTTP 404", {404, [], ""}, {:http_status, 404}, {:http_status, 404}},
    {"code 100", {200, [], error(100, "Incorrect user credentials")},
     {:rejected_credentials, {:code, 100}}, :rejected_credentials},
    {"code 101", {200, [], error(101, "Account suspended")},
     {:rejected_credentials, {:code, 101}}, :rejected_credentials},
    {"code 102", {200, [], error(102, "Insufficient privileges")},
     {:rejected_credentials, {:code, 102}}, :rejected_credentials},
    {"code 910", {200, [], error(910, "API disabled")}, {:rejected_credentials, {:code, 910}},
     :rejected_credentials},
    {"code 500 with Request limit reached", {200, [], error(500, "Request limit reached")},
     {:limit, nil}, {:limit, ~U[2026-11-26 13:00:00Z]}},
    {"code 500 without limit", {200, [], error(500, "Internal error")}, {:indexer_error, 500},
     {:indexer_error, 500}},
    {"code 201", {400, [], error(201, "Incorrect parameter")}, {:query_error, 201},
     {:indexer_error, 201}},
    {"code 300", {200, [], error(300, "No such item")}, {:query_error, 300},
     {:indexer_error, 300}},
    {"code 900", {200, [], error(900, "Unknown error")}, {:indexer_error, 900},
     {:indexer_error, 900}},
    {"HTTP 200 with an HTML page", {200, [], "<html><body><form>Login</form></body></html>"},
     :bad_response, :bad_response},
    {"HTTP 503", {503, [], "down"}, {:http_status, 503}, {:http_status, 503}},
    {"HTTP 408", {408, [], ""}, {:http_status, 408}, {:http_status, 408}},
    {"HTTP 403", {403, [], "forbidden"}, {:http_status, 403}, {:http_status, 403}},
    {"a redirect", {302, [{"location", "https://elsewhere.example/login"}], ""},
     {:http_status, 302}, {:http_status, 302}},
    {"a body over 4 MiB", {200, [], String.duplicate(" ", 4 * 1024 * 1024 + 1)}, :too_large,
     :too_large},
    {"a refused connection", {:transport, :econnrefused}, :connection_refused,
     :connection_refused},
    {"an NXDOMAIN", {:transport, :nxdomain}, :dns, :dns},
    {"a TLS failure", {:transport, {:tls_alert, {:handshake_failure, ~c"handshake failure"}}},
     :connection_failed, :connection_failed}
  ]

  describe "the answer classes, through the parser and through Native beside a success" do
    for {name, answer, class, reason} <- @class_cases do
      @answer answer
      @reason reason

      # One test body per answer shape, so the type checker sees no branch a literal cannot take.
      case answer do
        # `Indexer.request/3` (#1651) names the transport failure, and the parser passes the
        # tag through, so only the Native half has something to check here.
        {:transport, _reason} ->
          test name do
            assert_native_reason(@answer, @reason)
          end

        {_status, _headers, _body} ->
          @class class

          test name do
            {status, headers, body} = @answer
            headers = Map.new(headers, fn {name, value} -> {name, [value]} end)
            assert NewznabAnswer.classify(status, headers, body, @now) == {:error, @class}
            assert_native_reason(@answer, @reason)
          end
      end
    end
  end

  # Searches a failing indexer answering `answer` beside a healthy one, through each adapter.
  defp assert_native_reason(answer, reason) do
    for {_adapter, type, _protocol} <- @adapters do
      failing = indexer!(type, "fail-#{type}.example")
      healthy = indexer!(type, "ok-#{type}.example")

      route(%{
        "fail-#{type}.example" => fn conn, query ->
          if query["t"] == "caps", do: :default, else: respond(conn, answer)
        end,
        "ok-#{type}.example" => fn _conn, query ->
          if query["t"] == "movie",
            do: rss([item("Healthy", link(type, "https://ok-#{type}.example/1"))]),
            else: :default
        end
      })

      assert {:ok, [%{title: "Healthy"} = row], report} = Native.search("tt0133093")
      assert row.indexer_id == healthy.id

      assert outcomes(report) == %{failing.id => {:failed, reason}, healthy.id => :asked}
      assert Report.incomplete?(report)

      delete!(failing)
      delete!(healthy)
    end
  end

  describe "a caps answer through the same ladder" do
    test "a caps fetch that fails reports its class's reason, and plans nothing" do
      for {answer, reason} <- [
            {{429, [{"retry-after", "60"}], error(429, "Indexer is disabled till later")},
             {:http_status, 429}},
            {{400, [], error(201, "Incorrect parameter")}, {:indexer_error, 201}},
            {{200, [], error(100, "Incorrect user credentials")}, :rejected_credentials},
            {{429, [], ""}, {:limit, ~U[2026-11-26 13:00:00Z]}}
          ] do
        indexer = indexer!(:newznab, "a.example")

        route(%{
          "a.example" => fn _conn, query ->
            if query["t"] == "caps", do: answer, else: flunk("searched")
          end
        })

        assert {answer, Newznab.search(indexer, {:search, "tt0133093"}, context())} ==
                 {answer, {[], {:failed, reason}}}

        delete!(indexer)
      end
    end
  end

  # #1632's three Newznab indexers: A's movie-search takes `imdbid`, B's only `q` with a search
  # that takes `q` and lists only category 2000, C's search is off and its movie-search lacks
  # `imdbid`. Each answers every search request with rows of its own.
  defp three_movie_indexers do
    a = indexer!(:newznab, "a.example")
    b = indexer!(:newznab, "b.example")
    c = indexer!(:newznab, "c.example")

    route(%{
      "a.example" => fn _conn, query ->
        if query["t"] == "caps",
          do: :default,
          else: rss([item("Dune.2021.1080p.WEB-DL-A", {:nzb, "https://a.example/1"})])
      end,
      "b.example" => fn _conn, query ->
        if query["t"] == "caps",
          do:
            caps(
              modes: %{
                "search" => ~s(available="yes" supportedParams="q"),
                "movie-search" => ~s(available="yes" supportedParams="q")
              },
              categories: [2000]
            ),
          else:
            rss([
              item("Dune.2021.1080p.BluRay.x264-GRP", {:nzb, "https://b.example/1"}),
              item("Dune.Part.Two.2024.1080p.WEB-DL-GRP", {:nzb, "https://b.example/2"})
            ])
      end,
      "c.example" => fn _conn, query ->
        if query["t"] == "caps",
          do:
            caps(
              modes: %{
                "search" => ~s(available="no" supportedParams="q"),
                "movie-search" => ~s(available="yes" supportedParams="q")
              }
            ),
          else: rss([item("Dune.2021.720p-C", {:nzb, "https://c.example/1"})])
      end
    })

    {a, b, c}
  end

  # Each host received one caps fetch and exactly the search requests `expected` lists for it,
  # the key left out.
  defp assert_movie_requests(expected) do
    sent = receive_requests([])

    for {host, searches} <- expected do
      queries = for {^host, query} <- sent, do: Map.delete(query, "apikey")
      assert Enum.count(queries, &(&1["t"] == "caps")) == 1, host
      assert Enum.reject(queries, &(&1["t"] == "caps")) == searches, host
    end
  end

  defp receive_requests(acc) do
    receive do
      {:newznab_request, host, query} -> receive_requests([{host, query} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The raw query strings a route reported for `host`, in order.
  defp query_strings(host) do
    receive do
      {:query_string, ^host, query_string} -> [query_string | query_strings(host)]
    after
      0 -> []
    end
  end

  describe "through Native" do
    # The raw query strings (#1742), which show a duplicate key and the encoding that the decoded
    # query hides: each search of a Newznab row carries `extended=1` then its stored pairs, a
    # Torznab row's `extended=1` alone, and the caps fetch neither.
    test "search_tv/3 sends extended=1 and a Newznab row's stored pairs on each search request" do
      newznab =
        indexer!(:newznab, "a.example", %{settings: %{"additional_parameters" => "&maxage=5"}})

      torznab = indexer!(:torznab, "b.example")
      test_pid = self()

      raw = fn conn, _query ->
        send(test_pid, {:query_string, conn.host, conn.query_string})
        :default
      end

      route(%{"a.example" => raw, "b.example" => raw})

      assert {:ok, [], report} = Native.search_tv(81_189, "Show", 2)
      assert outcomes(report) == %{newznab.id => :asked, torznab.id => :asked}

      for {host, extra} <- [{"a.example", "&maxage=5"}, {"b.example", ""}] do
        assert {host, query_strings(host)} ==
                 {host,
                  [
                    "t=caps&apikey=#{key()}",
                    "t=tvsearch&tvdbid=81189&season=2&extended=1#{extra}&apikey=#{key()}",
                    "t=tvsearch&q=Show&season=2&extended=1#{extra}&apikey=#{key()}"
                  ]}
      end
    end

    test "search_tv/3 with one Newznab indexer answers its rows, id-scoped first, and a report" do
      indexer = indexer!(:newznab, "a.example")

      route(%{
        "a.example" => fn _conn, query ->
          case query do
            %{"t" => "tvsearch", "q" => "Show"} ->
              rss([item("Show.S01E02", {:nzb, "https://a.example/text"})])

            %{"t" => "tvsearch", "tvdbid" => "81189"} ->
              rss([item("Show.S01E01", {:nzb, "https://a.example/id"})])

            _caps ->
              :default
          end
        end
      })

      assert {:ok, rows, report} = Native.search_tv(81_189, "Show", 1)

      assert Enum.map(rows, &{&1.title, &1.query_origins, &1.indexer_id, &1.indexer_source}) == [
               {"Show.S01E01", [:id_scoped], indexer.id, "native"},
               {"Show.S01E02", [:free_text], indexer.id, "native"}
             ]

      assert outcomes(report) == %{indexer.id => :asked}
    end

    # #1914: on prod, NZBgeek reported a result's TVDB id only on a request with `extended=1`, and
    # with no reported id the title guard refused its yearless names, so Native's season pick read
    # `no_match` where Prowlarr's did not. This stub answers the attribute only under `extended=1`.
    test "search_tv/3 rows carry the tvdbid attribute an indexer answers only under extended=1" do
      indexer!(:newznab, "a.example")

      route(%{
        "a.example" => fn _conn, query ->
          attrs = if query["extended"] == "1", do: [tvdbid: 81_189], else: []

          case query do
            %{"t" => "tvsearch", "tvdbid" => "81189"} ->
              rss([item("Show.AKA.S01E01", {:nzb, "https://a.example/id"}, attrs)])

            %{"t" => "tvsearch", "q" => "Show"} ->
              rss([item("Show.S01E02", {:nzb, "https://a.example/text"}, attrs)])

            _caps ->
              :default
          end
        end
      })

      assert {:ok, rows, _report} = Native.search_tv(81_189, "Show", 1)

      assert Enum.map(rows, &{&1.title, &1.query_origins, Map.get(&1, :tvdb_id)}) == [
               {"Show.AKA.S01E01", [:id_scoped], 81_189},
               {"Show.S01E02", [:free_text], 81_189}
             ]
    end

    test "the same link from two indexers gives two rows, each with its indexer" do
      a = indexer!(:torznab, "a.example")
      b = indexer!(:torznab, "b.example")
      magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"

      answer = fn _conn, query ->
        if query["t"] == "movie", do: rss([item("M", {:magnet, magnet})]), else: :default
      end

      route(%{"a.example" => answer, "b.example" => answer})

      assert {:ok, rows, _report} = Native.search("tt0133093")
      assert Enum.map(rows, &{&1.download_url, &1.indexer_id}) == [{magnet, a.id}, {magnet, b.id}]
    end

    test "a query error on one indexer's text query keeps its id-scoped rows beside another" do
      failing = indexer!(:newznab, "a.example")
      other = indexer!(:newznab, "b.example")

      route(%{
        "a.example" => fn _conn, query ->
          case query do
            %{"tvdbid" => _id} -> rss([item("Show.S01E01", {:nzb, "https://a.example/id"})])
            %{"q" => _q} -> {400, error(201, "Incorrect parameter")}
            _caps -> :default
          end
        end,
        "b.example" => fn _conn, _query -> :default end
      })

      assert {:ok, [%{title: "Show.S01E01"} = row], report} = Native.search_tv(81_189, "Show", 1)
      assert row.indexer_id == failing.id

      assert outcomes(report) == %{
               failing.id => {:failed, {:indexer_error, 201}},
               other.id => :asked
             }
    end

    test "search_movie/3 asks each indexer at most once: by id when it takes imdbid, else by text (#1632)" do
      {a, b, c} = three_movie_indexers()

      assert {:ok, rows, report} = Native.search_movie("tt1160419", "Dune 2021", [])

      assert outcomes(report) == %{a.id => :asked, b.id => :asked, c.id => {:not_asked, :caps}}

      assert Enum.map(rows, &{&1.title, &1.query_origins, &1.indexer_id}) == [
               {"Dune.2021.1080p.WEB-DL-A", [:id_scoped], a.id},
               {"Dune.2021.1080p.BluRay.x264-GRP", [:free_text], b.id},
               {"Dune.Part.Two.2024.1080p.WEB-DL-GRP", [:free_text], b.id}
             ]

      assert_movie_requests(%{
        "a.example" => [%{"t" => "movie", "imdbid" => "1160419", "extended" => "1"}],
        "b.example" => [
          %{"t" => "search", "q" => "Dune 2021", "cat" => "2000", "extended" => "1"}
        ],
        "c.example" => []
      })
    end

    test "search/1 against the same three indexers asks only the one that takes imdbid" do
      {a, b, c} = three_movie_indexers()

      assert {:ok, [%{indexer_id: a_id}], report} = Native.search("tt1160419")
      assert a_id == a.id

      assert outcomes(report) == %{
               a.id => :asked,
               b.id => {:not_asked, :caps},
               c.id => {:not_asked, :caps}
             }

      assert_movie_requests(%{
        "a.example" => [%{"t" => "movie", "imdbid" => "1160419", "extended" => "1"}],
        "b.example" => [],
        "c.example" => []
      })
    end

    test "a lone indexer with a query error keeps the rows of its other query (#1738)" do
      indexer = indexer!(:newznab, "a.example")

      route(%{
        "a.example" => fn _conn, query ->
          case query do
            %{"tvdbid" => _id} -> rss([item("Show.S01E01", {:nzb, "https://a.example/id"})])
            %{"q" => _q} -> {400, error(201, "Incorrect parameter")}
            _caps -> :default
          end
        end
      })

      assert {:ok, [%{title: "Show.S01E01"}], report} = Native.search_tv(81_189, "Show", 1)
      assert outcomes(report) == %{indexer.id => {:failed, {:indexer_error, 201}}}
    end
  end
end
