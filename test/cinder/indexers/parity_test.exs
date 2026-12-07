defmodule Cinder.Indexers.ParityTest do
  # Every input is hand-written (#1624 point 1): no recorded body from a real site.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.AnimePreferences
  alias Cinder.Acquisition.IndexerSource.{Prowlarr, Report}
  alias Cinder.Catalog.Series
  alias Cinder.Indexers.Parity
  alias Cinder.Indexers.Parity.Picks
  alias Cinder.ProwlarrHistoryFixtures

  @gb 1_000_000_000
  @t0 ~U[2026-11-25 10:00:00Z]
  @old ~U[2026-11-01 10:00:00Z]
  @key "SYNTHETICKEY123"

  # Two configured indexers, Alpha (1) and Bravo (2), Prowlarr's 11 and 12.
  @alpha 1
  @bravo 2
  @map %{11 => @alpha, 12 => @bravo}

  defp movie_context,
    do: %{imdb_id: nil, title: "Dune", year: 2021, aliases: [], localized_titles: []}

  # A row as a source returns it; Native's carries the configured id, Prowlarr's its own.
  defp row(title, side, indexer, attrs \\ []) do
    id = if side == :native, do: indexer, else: prowlarr_id(indexer)

    Map.merge(
      %{
        title: title,
        size: 4 * @gb,
        download_url: "https://#{side}.example/#{indexer}/#{title}?apikey=#{@key}",
        protocol: :usenet,
        indexer_id: id,
        indexer_name: if(indexer == @alpha, do: "Alpha", else: "Bravo"),
        indexer_source: Atom.to_string(side),
        published_at: @old,
        category_ids: [2040]
      },
      Map.new(attrs)
    )
  end

  defp prowlarr_id(@alpha), do: 11
  defp prowlarr_id(@bravo), do: 12

  defp native_report(outcomes) do
    Enum.reduce(outcomes, Report.new(), fn {cid, outcome}, report ->
      Report.put(report, {"native", cid}, "indexer #{cid}", outcome)
    end)
  end

  defp call(callback, args, outcome, started_at \\ @t0),
    do: %{callback: callback, args: args, started_at: started_at, outcome: outcome}

  @movie_call {:search_movie_query, ["Dune 2021", []]}

  # One movie-by-title try: each side's rows, Native's report asked of both indexers.
  defp movie_try(p_rows, n_rows, opts \\ []) do
    {callback, args} = @movie_call
    native_outcomes = Keyword.get(opts, :native_outcomes, [{@alpha, :asked}, {@bravo, :asked}])
    p_outcome = Keyword.get(opts, :prowlarr_outcome, {:ok, p_rows})
    n_outcome = Keyword.get(opts, :native_outcome, {:ok, n_rows, native_report(native_outcomes)})

    %{
      prowlarr: side([call(callback, args, p_outcome)], Keyword.get(opts, :prowlarr_stops, [])),
      native:
        side(
          [call(callback, args, n_outcome, DateTime.add(@t0, 30))],
          Keyword.get(opts, :native_stops, [])
        )
    }
  end

  defp side(calls, stops),
    do: %{
      calls: calls,
      finished_at: DateTime.add(List.last(calls).started_at, 10),
      stops: stops,
      result: nil
    }

  defp search(label, kind, target, tries, opts \\ []) do
    search = %{
      label: label,
      kind: kind,
      first: :prowlarr,
      target: target,
      opts: Keyword.put(opts, :now, @t0),
      tries: tries
    }

    %{search | tries: Enum.map(tries, &record_results(search, &1))}
  end

  # Each side's recorded result is what its caller gave over the rows it saw.
  defp record_results(search, try) do
    Map.new(try, fn {name, side} ->
      result = side.result || elem(Picks.replay(search, search.opts, side.calls), 0)
      {name, %{side | result: result}}
    end)
  end

  defp movie_search(label, tries),
    do: search(label, :movie_title, %{context: movie_context()}, tries)

  # What Prowlarr's history writes for the movie call's request (`@movie_call`): its term, type,
  # categories and ids, as `ProwlarrReads.history/3` keeps them.
  @movie_query %{query: "Dune 2021", query_type: "search", categories: [2000], ids: %{}}

  # A successful history entry per indexer, inside the Prowlarr side's window, of the movie call's
  # request unless `query:` names the fields of another.
  defp history(pids, opts \\ []) do
    for {pid, n} <- Enum.with_index(pids) do
      Map.merge(
        %{
          id: n + 1,
          indexer_id: pid,
          date: Keyword.get(opts, :date, DateTime.add(@t0, 2)),
          successful: Keyword.get(opts, :successful, true),
          query_results: 2,
          source: "Prowlarr",
          paging: %{}
        },
        Keyword.get(opts, :query, @movie_query)
      )
    end
  end

  # The history entries Prowlarr writes for `calls`, one per request of each call and Prowlarr
  # indexer of `pids`, with the fields `ProwlarrReads.history/3` keeps
  # (`Cinder.ProwlarrHistoryFixtures`).
  defp prowlarr_entries(calls, pids) do
    entries =
      for %{callback: callback, args: args} <- calls,
          request <- Prowlarr.requests(callback, args),
          pid <- pids,
          do: Map.put(written(request), :indexer_id, pid)

    for {entry, n} <- Enum.with_index(entries, 1),
        do:
          Map.merge(entry, %{
            id: n,
            date: DateTime.add(@t0, 2),
            successful: true,
            query_results: 1,
            cached: false,
            source: "Prowlarr",
            paging: %{}
          })
  end

  defp written(%{query: query, type: type, categories: categories}) do
    {term, ids} = ProwlarrHistoryFixtures.written(query, type)
    %{query: term, query_type: type, categories: categories, ids: ids}
  end

  defp run(searches, attrs \\ []) do
    Map.merge(
      %{
        seed: 42,
        window: {@t0, DateTime.add(@t0, 3600)},
        indexers: [
          %{id: @alpha, name: "Alpha", kinds: [:movie_title], link_check: :passed},
          %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
        ],
        prowlarr_map: @map,
        history: history([11, 12]),
        statuses: [],
        searches: searches
      },
      Map.new(attrs)
    )
  end

  # Matching rows on both indexers: the base of most cases.
  defp matching_try do
    movie_try(
      [
        row("Dune.2021.1080p.WEB-DL-AAA", :prowlarr, @alpha),
        row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)
      ],
      [
        row("Dune.2021.1080p.WEB-DL-AAA", :native, @alpha),
        row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)
      ]
    )
  end

  defp lines(report), do: String.split(report, "\n")

  defp assert_line(report, fragment) do
    assert Enum.any?(lines(report), &String.contains?(&1, fragment)),
           "no line holds #{inspect(fragment)} in:\n#{report}"
  end

  defp refute_line(report, fragment) do
    refute Enum.any?(lines(report), &String.contains?(&1, fragment)),
           "a line holds #{inspect(fragment)} in:\n#{report}"
  end

  describe "the verdict" do
    test "a run with nothing in it is inconclusive, never pass" do
      assert %{verdict: :inconclusive, reasons: reasons} =
               Parity.compare(run([], indexers: [], prowlarr_map: %{}))

      assert :no_search in reasons
      assert :no_indexer in reasons
    end
  end

  describe "the mapping" do
    test "two Prowlarr ids mapped to one configured indexer are reported, and its cells uncovered" do
      result =
        Parity.compare(
          run([movie_search("Dune", [matching_try()])],
            prowlarr_map: %{11 => @alpha, 12 => @bravo, 13 => @bravo},
            history: history([11, 12, 13])
          )
        )

      assert result.verdict == :inconclusive
      assert {:ambiguous_map, @bravo, [12, 13]} in result.reasons
      assert {:cell_uncovered, @bravo, :movie_title, :ambiguous_map} in result.reasons
      assert_line(result.report, "Prowlarr indexers 12, 13 all map to Bravo (#2)")
      # Alpha's cell is not touched.
      assert_line(result.report, "Alpha (#1) movie_title: covered")
    end
  end

  @office_title "The.Office.S01.1080p.WEB-DL-GRP"

  defp office_row(side, attrs, indexer \\ @alpha),
    do: row(@office_title, side, indexer, Keyword.put(attrs, :category_ids, [5040]))

  # A season search of The Office: one search_tv/3 call with a TVDB id on each side, Native's
  # report with `outcomes` for the indexers, and Prowlarr's history of the two queries that call
  # sends each.
  defp office_season(p_rows, n_rows, outcomes) do
    series = struct(%Series{tvdb_id: 123, title: "The Office"}, [])

    context = %{
      series: series,
      season_number: 1,
      episode_count: 2,
      episodes: [
        %{id: 1, episode_number: 1, state: :wanted},
        %{id: 2, episode_number: 2, state: :wanted}
      ],
      native_seasons: MapSet.new([1]),
      mappings: []
    }

    args = [123, "The Office", 1]

    try = %{
      prowlarr: side([call(:search_tv, args, {:ok, p_rows})], []),
      native:
        side(
          [
            call(
              :search_tv,
              args,
              {:ok, n_rows, native_report(outcomes)}
            )
          ],
          []
        )
    }

    s = search("Office S1", :season, %{context: context, wanted_numbers: [1, 2]}, [try])

    indexers = [
      %{id: @alpha, name: "Alpha", kinds: [:season], link_check: :passed},
      %{id: @bravo, name: "Bravo", kinds: [:season], link_check: :passed}
    ]

    # A search_tv call with a TVDB id sends each indexer two queries: by id (ids 1 and 3), then by
    # title (2 and 4), each written as Prowlarr's history writes it.
    by_id = %{query: "", query_type: "tvsearch", ids: %{"tvdbId" => "123", "season" => "1"}}
    by_title = %{query: "The Office", query_type: "tvsearch", ids: %{"season" => "1"}}

    history =
      for {pid, n, query} <- [
            {11, 1, by_id},
            {11, 2, by_title},
            {12, 3, by_id},
            {12, 4, by_title}
          ],
          do:
            Map.merge(
              %{
                id: n,
                indexer_id: pid,
                date: DateTime.add(@t0, 2),
                successful: true,
                query_results: 1,
                categories: [],
                source: "Prowlarr",
                paging: %{}
              },
              query
            )

    {s, indexers, history}
  end

  # #1933: Prowlarr 3.1's `HttpIndexerBase.Fetch(TvSearchCriteria)` skips a TV search with a
  # TVDB id for an indexer whose caps lack `tvdbid`, and writes no history entry for it.
  defp with_tvdb_search(indexers, values),
    do: Enum.map(indexers, &Map.put(&1, :tvdb_search, Map.fetch!(values, &1.id)))

  # The Office season search found by both queries on both sides, each indexer's caps listing
  # `tvdbid`, with the title query's entries written typed `search`, as Prowlarr's Newznab request
  # generator rewrites them (#1859). `bravo:` sets Bravo's Native outcome.
  defp office_rewritten(opts \\ []) do
    p_rows = [office_row(:prowlarr, query_origins: [:id_scoped, :free_text])]
    n_rows = [office_row(:native, query_origins: [:id_scoped, :free_text])]
    outcomes = [{@alpha, :asked}, {@bravo, Keyword.get(opts, :bravo, :asked)}]
    {s, indexers, history} = office_season(p_rows, n_rows, outcomes)
    indexers = with_tvdb_search(indexers, %{@alpha => true, @bravo => true})

    rewritten =
      Enum.map(history, fn entry ->
        if entry.query == "The Office", do: %{entry | query_type: "search"}, else: entry
      end)

    {s, indexers, rewritten}
  end

  # Each try's Prowlarr side as the run records it: the Prowlarr ids a request it tried to send
  # carried.
  defp with_asked_ids(search, ids),
    do: %{search | tries: Enum.map(search.tries, &put_in(&1, [:prowlarr, :asked_ids], ids))}

  # #1963: one search's run with each try's `asked_ids` and the run's Prowlarr implementations.
  defp compare_rewritten(search, indexers, history, asked_ids, implementations) do
    Parity.compare(
      run([with_asked_ids(search, asked_ids)],
        indexers: indexers,
        history: history,
        prowlarr_implementations: implementations
      )
    )
  end

  describe "the Prowlarr queries of a search_tv call with a TVDB id" do
    # The budget kept Bravo out of every request of the try: it rewrote nothing.
    test "a Newznab indexer in the map that no request of the try carried rewrites nothing" do
      {s, indexers, rewritten} = office_rewritten()

      result =
        compare_rewritten(s, indexers, rewritten, [11], %{11 => "Cardigann", 12 => "Newznab"})

      assert {:cell_uncovered, @alpha, :season, :prowlarr_not_asked} in result.reasons
    end

    # The requests a cell expects are Native's calls' (`expected_requests/3`). Here the two sides'
    # calls differ: Prowlarr's sent a `search` of the same term and categories as Native's
    # `tvsearch`, so the Prowlarr side's own entry is one of the run's, and only the rewrite rule
    # decides whether it answers Native's `tvsearch` request.
    test "an entry typed search answers a tvsearch request a cell expects only under a fan-out that could rewrite" do
      args = ["Cowboy Bebop", [categories: [5070]]]
      native_report = native_report([{@alpha, :asked}, {@bravo, {:not_asked, :caps}}])

      try = %{
        prowlarr: %{side([call(:search_movie_query, args, {:ok, []})], []) | result: :none},
        native: %{
          side([call(:search_tv_query, args, {:ok, [], native_report})], [])
          | result: :none
        }
      }

      s = search("Bebop", :season, %{}, [try])

      indexers = [
        %{id: @alpha, name: "Alpha", kinds: [:season], link_check: :passed},
        %{id: @bravo, name: "Bravo", kinds: [], link_check: :passed}
      ]

      history =
        history([11],
          query: %{query: "Cowboy Bebop", query_type: "search", categories: [5070], ids: %{}}
        )

      compare = fn implementation ->
        compare_rewritten(s, indexers, history, [11], %{11 => implementation})
      end

      cardigann = compare.("Cardigann")
      assert {:cell_uncovered, @alpha, :season, :prowlarr_not_asked} in cardigann.reasons
      # The entry is the run's own: it matched the Prowlarr side's `search` request.
      assert_line(cardigann.report, "history: Alpha (#1) 1 queries")

      newznab = compare.("Newznab")
      assert_line(newznab.report, "Alpha (#1) season: covered")
    end
  end

  describe "rows" do
    # #1916: a line held over 8,800 characters on #1690's run 2. Past 32 keys a map no longer
    # iterates in key order, so 40 titles also show the list sorted by title. An entry is one
    # title at one size, so one title at 11 sizes is 11 entries.
    test "a row difference lists at most 10 entries of a side and counts the rest" do
      titles =
        for n <- 40..1//-1, do: "Dune.2021.1080p.WEB-DL-R" <> String.pad_leading("#{n}", 2, "0")

      bravo = [row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)]
      n_bravo = [row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)]

      p_rows =
        Enum.map(titles, &row(&1, :prowlarr, @alpha)) ++
          [
            row("Dune.2021.1080p.WEB-DL-R40", :prowlarr, @alpha,
              download_url: "https://p.example/2"
            )
          ] ++
          bravo

      listed =
        Enum.map_join(1..10, ", ", fn n ->
          ~s|1 x "Dune.2021.1080p.WEB-DL-R#{String.pad_leading("#{n}", 2, "0")}" (4000000000)|
        end)

      result = Parity.compare(run([movie_search("Dune", [movie_try(p_rows, n_bravo)])]))

      assert_line(
        result.report,
        ~s|difference: rows of Alpha (#1) in call 1 (search_movie_query): Prowlarr 41 rows, Native 0 rows; Prowlarr only #{listed}, and 30 more entries (41 rows in all); Native only none|
      )

      ten = Enum.filter(titles, &(&1 <= "Dune.2021.1080p.WEB-DL-R10"))
      p_ten = Enum.map(ten, &row(&1, :prowlarr, @alpha)) ++ bravo
      result = Parity.compare(run([movie_search("Dune", [movie_try(p_ten, n_bravo)])]))

      assert_line(
        result.report,
        ~s|difference: rows of Alpha (#1) in call 1 (search_movie_query): Prowlarr 10 rows, Native 0 rows; Prowlarr only #{listed}; Native only none|
      )

      p_eleven = [row("Dune.2021.1080p.WEB-DL-R11", :prowlarr, @alpha) | p_ten]
      result = Parity.compare(run([movie_search("Dune", [movie_try(p_eleven, n_bravo)])]))

      assert_line(
        result.report,
        ~s|Prowlarr 11 rows, Native 0 rows; Prowlarr only #{listed}, and 1 more entry (11 rows in all); Native only none|
      )

      one = "Dune.2021.1080p.WEB-DL-ONE"
      p_sizes = for n <- 1..11, do: row(one, :prowlarr, @alpha, size: n * @gb)
      result = Parity.compare(run([movie_search("Dune", [movie_try(p_sizes ++ bravo, n_bravo)])]))

      assert_line(
        result.report,
        ~s|(10000000000), and 1 more entry (11 rows in all); Native only none|
      )
    end
  end

  describe "coverage" do
    test "an indexer Native's report does not name is uncovered" do
      try =
        movie_try(
          [
            row("Dune.2021.1080p.WEB-DL-AAA", :prowlarr, @alpha),
            row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)
          ],
          [
            row("Dune.2021.1080p.WEB-DL-AAA", :native, @alpha),
            row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)
          ],
          native_outcomes: [{@alpha, :asked}]
        )

      result = Parity.compare(run([movie_search("Dune", [try])]))
      assert {:cell_uncovered, @bravo, :movie_title, :native_no_answer} in result.reasons
    end

    # A movie-by-IMDb search: one `search_movie/3` call per side. Alpha's caps take the id; Bravo's
    # do not, so Prowlarr asks Bravo nothing and Native asks it by "Title Year" (#1632).
    defp imdb_run(p_rows, n_rows) do
      imdb_context = %{movie_context() | imdb_id: "tt1160419"}
      args = ["tt1160419", "Dune 2021", []]
      report = native_report([{@alpha, :asked}, {@bravo, :asked}])

      imdb_try = %{
        prowlarr: side([call(:search_movie, args, {:ok, p_rows}, DateTime.add(@t0, 100))], []),
        native:
          side([call(:search_movie, args, {:ok, n_rows, report}, DateTime.add(@t0, 130))], [])
      }

      imdb =
        search(
          "Dune by id",
          :movie_imdb,
          %{imdb_id: "tt1160419", context: imdb_context},
          [imdb_try]
        )

      indexers = [
        %{id: @alpha, name: "Alpha", kinds: [:movie_title, :movie_imdb], link_check: :passed},
        %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
      ]

      imdb_history = [
        %{
          id: 7,
          indexer_id: 11,
          date: DateTime.add(@t0, 102),
          successful: true,
          query_results: 1,
          query: "",
          query_type: "movie",
          categories: [],
          ids: %{"imdbId" => "tt1160419"},
          source: "Prowlarr",
          paging: %{}
        }
      ]

      Parity.compare(
        run([movie_search("Dune", [matching_try()]), imdb],
          indexers: indexers,
          history: history([11, 12]) ++ imdb_history
        )
      )
    end

    test "an indexer whose caps take no IMDb id is a not-asked cell of the movie-by-IMDb kind, its text rows left out" do
      result =
        imdb_run(
          [row("Dune.2021.720p.WEB-DL-AAA", :prowlarr, @alpha)],
          [
            row("Dune.2021.720p.WEB-DL-AAA", :native, @alpha, query_origins: [:id_scoped]),
            # Kept, it would be Native's pooled pick.
            row("Dune.2021.1080p.WEB-DL-TXT", :native, @bravo, query_origins: [:free_text])
          ]
        )

      assert result.verdict == :pass, result.report
      assert_line(result.report, "Bravo (#2) movie_imdb: not_asked")
      assert_line(result.report, "Alpha (#1) movie_imdb: covered")
      refute_line(result.report, "TXT")
    end
  end

  # #1915: a kind the run planned but drew no search of, since the library holds no candidate.
  describe "a kind the library cannot draw" do
    @alpha_tv [
      %{id: @alpha, name: "Alpha", kinds: [:movie_title, :season_zero], link_check: :passed},
      %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
    ]

    test "is not asked, names its kind in the header and keeps no verdict from pass" do
      result =
        Parity.compare(
          run([movie_search("Dune", [matching_try()])],
            indexers: @alpha_tv,
            planned: [:movie_title, :season_zero]
          )
        )

      assert result.verdict == :pass, result.report
      assert result.reasons == []
      assert "Verdict: pass" in lines(result.report)
      assert "not drawn: season_zero (no candidate in the library)" in lines(result.report)

      assert "  Alpha (#1) season_zero: not asked (no candidate in the library)" in lines(
               result.report
             )

      assert "  Alpha (#1) movie_title: covered" in lines(result.report)
      refute_line(result.report, "Bravo (#2) season_zero")
    end

    test "a run that drew nothing stays inconclusive" do
      result =
        Parity.compare(run([], indexers: @alpha_tv, planned: Picks.kinds()))

      assert result.verdict == :inconclusive
      assert :no_search in result.reasons
      assert {:no_evidence, @alpha} in result.reasons
      assert "not drawn: movie_title (no candidate in the library)" in lines(result.report)
    end
  end

  describe "the retry rule" do
    defp differing_try do
      movie_try(
        [
          row("Dune.2021.1080p.WEB-DL-AAA", :prowlarr, @alpha),
          row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)
        ],
        [row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)]
      )
    end

    test "fail outranks every inconclusive reason" do
      result =
        Parity.compare(
          run([movie_search("Dune", [differing_try(), differing_try()])],
            indexers: [
              %{id: @alpha, name: "Alpha", kinds: [:movie_title], link_check: :not_run},
              %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
            ]
          )
        )

      assert result.verdict == :fail
      assert {:link_check, @alpha, :not_run} in result.reasons
    end
  end

  describe "known differences" do
    # The search, then a search whose rows match as recorded: an explained try gives no evidence,
    # unless `:category_filter` alone explains only row gaps and the try has no inconclusive
    # reason, as recorded or once filtered (the describe block on that case).
    defp with_clean(search), do: [search, movie_search("Clean", [matching_try()])]

    test "order never explains a gap inside one indexer" do
      # Alpha's own two rows come back reversed on Native: the per-indexer pick differs, and the
      # indexer order cannot change that.
      a = "Dune.2021.1080p.WEB-DL-AAA"
      b = "Dune.2021.1080p.WEB-DL-BBB"

      try =
        movie_try(
          [
            row(b, :prowlarr, @alpha),
            row(a, :prowlarr, @alpha),
            row("Dune.2021.720p.WEB-DL-CCC", :prowlarr, @bravo)
          ],
          [
            row(a, :native, @alpha),
            row(b, :native, @alpha),
            row("Dune.2021.720p.WEB-DL-CCC", :native, @bravo)
          ]
        )

      result = Parity.compare(run([movie_search("Dune", [try, try])]))
      assert result.verdict == :fail, result.report
      assert_line(result.report, "confirmed difference: pick of Alpha (#1) alone")
    end

    # Each row-cap try holds about 1,000 Alpha rows per side. The compare replays the movie caller
    # over a try's rows with no known difference applied, then again for each subset of
    # `Parity.Rows.subsets/0` it tries, up to seven per try. Two compares hold three row-cap tries.
    # At a load near 60 the test timed out at ExUnit's 60 s default (#1896).
    @tag timeout: 300_000
    test "the row cap explains a gap only when Prowlarr held more than 1,000 rows and Native exactly 1,000" do
      filler = fn side, n ->
        for i <- 1..n, do: row("Dune.2021.480p.WEB-DL-F#{i}", side, @alpha, size: 1 * @gb)
      end

      extra = row("Dune.2021.2160p.WEB-DL-LATE", :prowlarr, @alpha)
      bravo = [row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)]

      capped =
        movie_try(
          filler.(:prowlarr, 1000) ++ [extra] ++ bravo,
          filler.(:native, 1000) ++ [row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)]
        )

      result = Parity.compare(run(with_clean(movie_search("Dune", [capped]))))
      assert result.verdict == :pass, result.report
      assert_line(result.report, "explained by row_cap")

      # Native stopping at 999 is a Native bug the cap does not explain.
      short =
        movie_try(
          filler.(:prowlarr, 999) ++ [extra] ++ bravo,
          filler.(:native, 999) ++ [row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)]
        )

      result = Parity.compare(run([movie_search("Dune", [short, short])]))
      assert result.verdict == :fail
    end
  end

  describe "pooled pick" do
    test "a pooled difference only an unmapped Prowlarr indexer's rows make is inconclusive, never fail" do
      # Prowlarr's 12 maps to no configured indexer, and its 1080p row wins Prowlarr's pooled pick.
      try =
        movie_try(
          [
            row("Dune.2021.720p.WEB-DL-AAA", :prowlarr, @alpha),
            row("Dune.2021.1080p.WEB-DL-BBB", :prowlarr, @bravo)
          ],
          [row("Dune.2021.720p.WEB-DL-AAA", :native, @alpha)],
          native_outcomes: [{@alpha, :asked}]
        )

      result =
        Parity.compare(
          run([movie_search("Dune", [try, try])],
            indexers: [%{id: @alpha, name: "Alpha", kinds: [:movie_title], link_check: :passed}],
            prowlarr_map: %{11 => @alpha},
            history: history([11])
          )
        )

      assert result.verdict == :inconclusive, result.report
      assert {:unmapped_prowlarr_indexer, 12} in result.reasons
      assert {:search_inconclusive, 0, :pooled_differs_with_uncovered} in result.reasons
      assert_line(result.report, "is inconclusive: pooled_differs_with_uncovered")
      refute_line(result.report, "confirmed difference")
    end

    # Alpha's Prowlarr query failed in history, so Alpha is not covered; its Prowlarr row is the
    # pooled pick there.
    defp uncovered_alpha_history,
      do: history([11], successful: false) ++ Enum.map(history([12]), &%{&1 | id: 2})

    test "a try whose other gaps a known difference explains stays inconclusive on its pooled pick" do
      # Bravo's extra Native row has a TV category Prowlarr's filter drops; Alpha is uncovered and
      # holds Prowlarr's pooled pick.
      try =
        movie_try(
          [
            row("Dune.2021.1080p.WEB-DL-AAA", :prowlarr, @alpha),
            row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)
          ],
          [
            row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo),
            row("Dune.2021.480p.WEB-DL-TVC", :native, @bravo, category_ids: [5040])
          ]
        )

      result =
        Parity.compare(run([movie_search("Dune", [try])], history: uncovered_alpha_history()))

      assert {:search_inconclusive, 0, :pooled_differs_with_uncovered} in result.reasons
      assert_line(result.report, "explained by category_filter: rows of Bravo (#2)")
      assert result.retry == []
      # Bravo's kept rows match, but an inconclusive try gives no evidence.
      assert {:no_evidence, @bravo} in result.reasons
    end
  end

  describe "every kind" do
    # Each kind's caller, its seam calls as Replay sees them asked, in order, and two releases
    # that tie on its pick, so the order of one indexer's rows decides which it takes.
    defp kind_case(:season), do: season_case(1, "The.Office.S01.1080p.WEB-DL")
    defp kind_case(:season_zero), do: season_case(0, "The.Office.S00E01.1080p.WEB-DL")

    defp kind_case(:anime_episodes) do
      context = %{
        kind: :series,
        title: "Show",
        year: 2020,
        tvdb_id: 99,
        aliases: [],
        episodes: [%{id: 11, season_number: 1, episode_number: 1}],
        mappings: [
          %{
            identity: %{
              source: "fixture",
              scheme: "standard",
              namespace: "fixture",
              canonical_value: "S01E01"
            },
            precedence: :manual,
            episode_ids: [11],
            evidence: %{"kind" => "fixture"}
          }
        ]
      }

      %{
        target: %{context: context, wanted_ids: [11]},
        calls: [
          {:search_tv, [99, "Show", 1]},
          {:search_tv_query, ["Show", [categories: [5070]]]},
          {:search_tv_query, ["Show S01E01", [categories: [5070]]]}
        ],
        titles: {"Show.S01E01.1080p.WEB-DL-AAA", "Show.S01E01.1080p.WEB-DL-BBB"},
        attrs: [query_origins: [:id_scoped], category_ids: [5070]]
      }
    end

    defp kind_case(:anime_movie) do
      context = %{
        kind: :movie,
        title: "Your Name",
        year: 2016,
        aliases: [],
        localized_titles: [],
        profile: %{effective: :anime}
      }

      %{
        target: %{imdb_id: "tt1", context: context},
        calls: [
          {:search, ["tt1"]},
          {:search_movie_query, ["Your Name 2016", [categories: [5070]]]}
        ],
        titles: {"Your.Name.2016.1080p.BluRay-AAA", "Your.Name.2016.1080p.BluRay-BBB"},
        attrs: [query_origins: [:id_scoped], category_ids: [5070]]
      }
    end

    defp kind_case(:ebook),
      do: book_case(:search_ebook, "(epub)", "(epub) [retail]", 7020, 2_000_000)

    defp kind_case(:audiobook),
      do: book_case(:search_audiobook, "(M4B)", "(M4B) (Narrated by Jane Doe)", 3030, 100_000_000)

    defp season_case(season, title) do
      context = %{
        series: struct(%Series{tvdb_id: 123, title: "The Office"}, []),
        season_number: season,
        episode_count: 2,
        episodes: [
          %{id: 1, episode_number: 1, state: :wanted},
          %{id: 2, episode_number: 2, state: :wanted}
        ],
        native_seasons: MapSet.new([season]),
        mappings: []
      }

      %{
        target: %{context: context, wanted_numbers: [1, 2]},
        calls: [{:search_tv, [123, "The Office", season]}],
        titles: {title <> "-AAA", title <> "-BBB"},
        attrs: [query_origins: [:id_scoped], category_ids: [5040]]
      }
    end

    # Two releases the book scorer accepts; it ranks them by a full order, so no row order ties.
    defp book_case(callback, a_tail, b_tail, category, size) do
      work = %{title: "The Dispossessed", authors: ["Ursula K. Le Guin"]}

      %{
        target: %{work: work},
        calls: [
          {callback, ["Ursula K. Le Guin", "The Dispossessed", []]},
          {:"#{callback}_query", ["The Dispossessed Ursula K. Le Guin", []]}
        ],
        titles:
          {"Ursula K. Le Guin - The Dispossessed #{a_tail}",
           "Ursula K. Le Guin - The Dispossessed #{b_tail}"},
        # Both adapters tag the structured book call's rows id-scoped.
        attrs: [query_origins: [:id_scoped], category_ids: [category], size: size]
      }
    end

    # One try: the rows on the caller's first call, each later call answered with none.
    defp kind_try(%{calls: [{callback, args} | rest]}, p_rows, n_rows) do
      report = native_report([{@alpha, :asked}, {@bravo, :asked}])
      later = DateTime.add(@t0, 30)

      %{
        prowlarr:
          side(
            [
              call(callback, args, {:ok, p_rows}) | for({c, a} <- rest, do: call(c, a, {:ok, []}))
            ],
            []
          ),
        native:
          side(
            [
              call(callback, args, {:ok, n_rows, report}, later)
              | for({c, a} <- rest, do: call(c, a, {:ok, [], report}, later))
            ],
            []
          )
      }
    end

    defp kind_run(kind, tries, opts \\ []) do
      indexers =
        for {id, name} <- [{@alpha, "Alpha"}, {@bravo, "Bravo"}],
            do: %{id: id, name: name, kinds: [kind], link_check: :passed}

      # Each query of each try's Prowlarr side, written for both indexers.
      history = prowlarr_entries(Enum.flat_map(tries, & &1.prowlarr.calls), [11, 12])

      search = search("#{kind}", kind, kind_case(kind).target, tries, opts)
      {Parity.compare(run([search], indexers: indexers, history: history)), search}
    end

    defp kind_rows(kind, side, titles, attrs \\ []) do
      c = kind_case(kind)
      for {title, indexer} <- titles, do: row(title, side, indexer, c.attrs ++ attrs)
    end

    # What each caller's pick looks like over the rows of these cases, so a caller whose answer
    # no longer fits `Picks.key/2` (`{:error, :unexpected_pick}` on both sides) fails here.
    defp pick_shape?(kind, key) when kind in [:season, :season_zero],
      do: match?({:season, [_ | _]}, key)

    defp pick_shape?(:anime_episodes, key), do: match?({:anime, [_ | _], nil}, key)
    defp pick_shape?(:anime_movie, key), do: match?({:release, {_, _, _}}, key)
    defp pick_shape?(_book, key), do: match?({:books, [_, _], {_, _}}, key)

    for kind <- [:season, :season_zero, :anime_episodes, :anime_movie, :ebook, :audiobook] do
      test "#{kind}: the same rows give the same pick, and the run passes" do
        kind = unquote(kind)
        {a, b} = kind_case(kind).titles
        rows = &kind_rows(kind, &1, [{a, @alpha}, {b, @bravo}])
        try = kind_try(kind_case(kind), rows.(:prowlarr), rows.(:native))
        {result, search} = kind_run(kind, [try])

        assert result.verdict == :pass, result.report
        assert_line(result.report, "Alpha (#1) #{kind}: covered")
        assert_line(result.report, "Bravo (#2) #{kind}: covered")
        [%{prowlarr: %{result: key}}] = search.tries
        assert pick_shape?(kind, key), inspect(key)
      end
    end

    for kind <- [:season, :season_zero, :anime_episodes, :anime_movie] do
      test "#{kind}: one indexer's tied rows in another order give another pick, and the run fails" do
        kind = unquote(kind)
        {a, b} = kind_case(kind).titles
        p = kind_rows(kind, :prowlarr, [{b, @alpha}, {a, @alpha}])
        n = kind_rows(kind, :native, [{a, @alpha}, {b, @alpha}])
        try = kind_try(kind_case(kind), p, n)
        {result, _search} = kind_run(kind, [try, try])

        assert result.verdict == :fail, result.report

        assert_line(
          result.report,
          ~s|confirmed difference: pick of Alpha (#1) alone: Prowlarr|
        )

        assert_line(result.report, b)
      end
    end

    test "ebook: rows equal on {title, size} with other publication dates give another top, and the run fails" do
      # The row check reads {title, size} only; the book scorer also ranks by publication date.
      titles = [
        "Ursula K. Le Guin - The Dispossessed (epub)",
        "Ursula K. Le Guin - The Dispossessed [epub]",
        "Ursula K. Le Guin - The Dispossessed epub"
      ]

      rows = fn side, dates ->
        for {title, minutes} <- Enum.zip(titles, dates),
            do:
              row(title, side, @alpha,
                query_origins: [:id_scoped],
                category_ids: [7020],
                size: 2_000_000,
                published_at: DateTime.add(@t0, -60 * minutes)
              )
      end

      try = kind_try(kind_case(:ebook), rows.(:prowlarr, [1, 2, 3]), rows.(:native, [2, 1, 3]))
      {result, search} = kind_run(:ebook, [try, try])

      [%{prowlarr: %{result: {:books, set, p_top}}, native: %{result: {:books, set, n_top}}} | _] =
        search.tries

      assert p_top != n_top
      assert result.verdict == :fail, result.report
      assert_line(result.report, "confirmed difference: pick of Alpha (#1) alone")
    end

    test "anime_episodes: a group wait is compared by its episodes and its end" do
      # Neither release is from the preferred group, so each waits a day from its publication.
      policy = %{
        required_audio_languages: [],
        subtitle_languages: [],
        embedded_subtitle_mode: :allow,
        preferred_groups: AnimePreferences.normalize_groups(["SubsPlease"]),
        blocked_groups: [],
        group_fallback_delay: 86_400
      }

      {a, b} = kind_case(:anime_episodes).titles
      hour_ago = DateTime.add(@t0, -3600)
      rows = &kind_rows(:anime_episodes, &1, [{a, @alpha}, {b, @bravo}], published_at: &2)

      same =
        kind_try(kind_case(:anime_episodes), rows.(:prowlarr, hour_ago), rows.(:native, hour_ago))

      {result, search} = kind_run(:anime_episodes, [same], anime_policy: policy)

      assert result.verdict == :pass, result.report
      [%{prowlarr: %{result: key}}] = search.tries
      assert key == {:waiting, {[11], DateTime.add(hour_ago, 86_400)}}

      # Native read Alpha's publication an hour later: its wait ends an hour later.
      later =
        kind_rows(:anime_episodes, :native, [{a, @alpha}],
          published_at: DateTime.add(hour_ago, 3600)
        )

      other = kind_rows(:anime_episodes, :native, [{b, @bravo}], published_at: hour_ago)
      try = kind_try(kind_case(:anime_episodes), rows.(:prowlarr, hour_ago), later ++ other)
      {result, _search} = kind_run(:anime_episodes, [try, try], anime_policy: policy)

      assert result.verdict == :fail, result.report
      assert_line(result.report, "confirmed difference: pick of Alpha (#1) alone")
    end
  end

  describe "the report's text" do
    alias Cinder.Indexers.Parity.Text

    test "safe/1 escapes control characters, redacts a word with = or ://, and stops at 200 characters" do
      assert Text.safe("a\tb\u0007c") == "a\\u0009b\\u0007c"
      # A control character above U+007F prints as its code point, not its first byte.
      assert Text.safe("a\u0085b") == "a\\u0085b"
      assert Text.safe("left key=v https://x right") == "left [redacted] [redacted] right"
      assert Text.safe(String.duplicate("x", 201)) == String.duplicate("x", 200)
      assert Text.safe(String.duplicate("x", 200)) == String.duplicate("x", 200)
      assert Text.safe(nil) == "-"
      assert Text.safe(7) == "7"
      assert Text.safe({:raw, "https://x"}) == "?"
    end

    test "tag/1 prints atoms, integers and times, in tuples, and nothing else" do
      assert Text.tag({:failed, {:http_status, 401}}) == "failed http_status 401"
      assert Text.tag({:failed, "https://x?apikey=k"}) == "failed ?"
      assert Text.tag(~U[2026-11-25 10:00:00Z]) == "2026-11-25T10:00:00Z"
    end
  end

  describe "evidence" do
    # #1971: a link check of the indexer's first row with a link, when its caller picked none,
    # counts as #1624 point 14's top acceptable row: a pass passes, and both print the tag.
    test "a link check of an unpicked row counts and prints the unpicked tag" do
      for {check, verdict, text} <- [
            {{:unpicked, :passed}, :pass, "passed (unpicked row)"},
            {{:unpicked, {:failed, :bad_download_file}}, :inconclusive,
             "failed bad_download_file (unpicked row)"}
          ] do
        indexers = [
          %{id: @alpha, name: "Alpha", kinds: [:movie_title], link_check: check},
          %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
        ]

        result = Parity.compare(run([movie_search("Dune", [matching_try()])], indexers: indexers))
        assert result.verdict == verdict, result.report
        lines = lines(result.report)
        assert "  Alpha (#1): matching rows found, link check #{text}" in lines, result.report

        if verdict == :pass do
          assert result.reasons == []
        else
          assert result.reasons == [{:link_check, @alpha, check}]
          assert "  Alpha (#1) link check: #{text}" in lines, result.report
        end
      end
    end

    test "a link check reason that holds input text prints none of it" do
      dirty = "https://x.example/?apikey=#{@key}"

      for {check, text} <- [
            {{:not_run, dirty}, "not_run (other)"},
            {{:not_run, {:stopped, dirty}}, "not_run (stopped other)"},
            {{:not_run, {:picks, [{0, dirty}, dirty, {dirty, :no_match}]}},
             "not_run (pick over its own first-try rows: #0 other, other, other no_match)"},
            {{:unpicked, {:failed, dirty}}, "failed other (unpicked row)"},
            {{:unpicked, dirty}, "other"}
          ] do
        indexers = [
          %{id: @alpha, name: "Alpha", kinds: [:movie_title], link_check: check},
          %{id: @bravo, name: "Bravo", kinds: [:movie_title], link_check: :passed}
        ]

        result = Parity.compare(run([movie_search("Dune", [matching_try()])], indexers: indexers))
        refute result.report =~ @key
        refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @key
        assert "  Alpha (#1) link check: #{text}" in lines(result.report), result.report
      end
    end
  end

  # #1943: in #1687's second run, Nyaa.si's Native rows held soundtracks and artbooks outside the
  # searched categories, which Prowlarr's filter after the fetch drops (`:category_filter`).
  describe "evidence from a try that category_filter alone explains" do
    test "Prowlarr rows on a call Native errored and only off-category Native rows elsewhere give none" do
      # The row count skips a call with an error on either side, so Alpha's Prowlarr row in call
      # 2 makes no gap; Native's only Alpha row, in call 3, is off-category. Alpha keeps rows on
      # Prowlarr's side only.
      c = kind_case(:anime_episodes)
      [{cb1, a1}, {cb2, a2}, {cb3, a3}] = c.calls
      report = native_report([{@alpha, :asked}, {@bravo, :asked}])
      later = DateTime.add(@t0, 30)
      {_ta, tb} = c.titles
      id = [query_origins: [:id_scoped], category_ids: [5070]]
      ft = [query_origins: [:free_text], category_ids: [5070]]
      ost = [query_origins: [:free_text], category_ids: [3040]]

      try = %{
        prowlarr:
          side(
            [
              call(cb1, a1, {:ok, [row(tb, :prowlarr, @bravo, id)]}),
              call(cb2, a2, {:ok, [row("Unrelated Thing Artbook", :prowlarr, @alpha, ft)]}),
              call(cb3, a3, {:ok, []})
            ],
            []
          ),
        native:
          side(
            [
              call(cb1, a1, {:ok, [row(tb, :native, @bravo, id)], report}, later),
              call(cb2, a2, {:error, :timeout}, later),
              call(cb3, a3, {:ok, [row("Show OST FLAC", :native, @alpha, ost)], report}, later)
            ],
            []
          )
      }

      {result, _search} = kind_run(:anime_episodes, [try])
      assert {:no_evidence, @alpha} in result.reasons, result.report
      assert_line(result.report, "Alpha (#1): covered")
      assert_line(result.report, "explained by category_filter: rows of Alpha (#1) in call 3")
      assert_line(result.report, "Alpha (#1): matching rows none")
    end
  end

  describe "the replay" do
    test "a map entry that names an indexer the run does not check keeps the run from pass" do
      result =
        Parity.compare(
          run([movie_search("Dune", [matching_try()])], prowlarr_map: Map.put(@map, 13, 9))
        )

      assert result.verdict == :inconclusive, result.report
      assert result.reasons == [{:map_names_unknown_indexer, 13, 9}]

      assert_line(
        result.report,
        "the map sends Prowlarr indexer 13 to configured indexer 9, which the run does not check"
      )
    end
  end

  describe "blocks" do
    test "a block scoped to Prowlarr with no twin for the mapped Native indexer keeps the run from pass" do
      s =
        search("Dune", :movie_title, %{context: movie_context()}, [matching_try()],
          release_blocklist: [{"Some.Release", {"prowlarr", 11}}]
        )

      result = Parity.compare(run([s]))
      assert {:block_without_twin, 0} in result.reasons

      twinned =
        search("Dune", :movie_title, %{context: movie_context()}, [matching_try()],
          release_blocklist: [
            {"Some.Release", {"prowlarr", 11}},
            {"some.release", {"native", @alpha}}
          ]
        )

      assert %{verdict: :pass} = Parity.compare(run([twinned]))
    end
  end

  describe "the report" do
    test "a synthetic key in every input field that can hold text never appears, and the clean text does" do
      dirty = "apikey=#{@key}"
      amp = "&r=#{@key}"
      title_a = "Dune.2021.1080p.WEB-DL-AAA #{dirty}"
      title_b = "Dune.2021.720p.WEB-DL-BBB#{amp}"

      # A row difference prints Alpha's title.
      rows_try =
        movie_try(
          [
            row(title_a, :prowlarr, @alpha,
              indexer_name: "Alpha #{dirty}",
              download_url: "https://p.example/?#{dirty}#{amp}",
              info_url: "https://p.example/i?#{dirty}"
            ),
            row(title_b, :prowlarr, @bravo)
          ],
          [row(title_b, :native, @bravo, download_url: "https://n.example/#{@key}?#{dirty}")]
        )

      # Error terms with the key on both sides, and a stop.
      args = ["Dune 2021", []]

      failed =
        native_report([{@alpha, {:failed, {:http_status, 401}}}, {@bravo, {:failed, :timeout}}])

      errors_try = %{
        prowlarr:
          side(
            [call(:search_movie_query, args, {:error, "boom https://x.example/?#{dirty}#{amp}"})],
            [%{indexer_id: @alpha, reason: :budget}, %{indexer_id: @bravo, reason: dirty}]
          ),
        native:
          side([call(:search_movie_query, args, {:error, {:no_indexer_answered, failed}})], [])
      }

      # A Prowlarr row whose indexer id is no id at all.
      odd_row = row("Dune.2021.1080p.WEB-DL-ODD", :prowlarr, @alpha, indexer_id: dirty)

      raw_try =
        movie_try([row("Dune.2021.1080p.WEB-DL-AAA", :prowlarr, @alpha), odd_row], [],
          native_outcome: {:error, {:raw, "https://x.example/?#{dirty}"}}
        )

      searches = [
        movie_search("Dune #{dirty}#{amp}", [rows_try]),
        Map.put(movie_search("Errors #{dirty}", [errors_try]), :first, dirty),
        movie_search("Raw\n#{amp}", [raw_try]),
        search("Odd kind", dirty, %{context: movie_context()}, [matching_try()])
      ]

      indexers = [
        %{
          id: @alpha,
          name: "Alpha #{dirty}#{amp}",
          kinds: [:movie_title, dirty],
          link_check: {:failed, "https://x.example/?#{dirty}"}
        },
        %{
          id: @bravo,
          name: "Bravo \n#{amp}",
          kinds: [:movie_title],
          link_check: {:failed, {:raw, dirty}}
        }
      ]

      # ProwlarrReads never keeps a history entry's `data.url`; an input that still holds it is
      # never echoed either.
      history = for e <- history([11, 12]), do: Map.put(e, :url, "https://i.example/api?#{dirty}")

      result =
        Parity.compare(run(searches, seed: "seed #{dirty}", indexers: indexers, history: history))

      refute result.report =~ @key
      refute result.report =~ "://"
      refute result.report =~ "boom"
      # The answer #1684 hands back holds no input text either.
      refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @key

      assert {:unknown_kind, @alpha} in result.reasons
      assert {:search_inconclusive, 3, :caller_raised} in result.reasons
      assert {:unmapped_prowlarr_indexer, :other} in result.reasons
      assert {:cell_inconclusive, @bravo, :movie_title, :other} in result.reasons

      # The control: the clean parts are printed.
      assert_line(result.report, ~s|Prowlarr only 1 x "Dune.2021.1080p.WEB-DL-AAA [redacted]"|)
      assert_line(result.report, "Alpha [redacted] (#1)")
      assert_line(result.report, "Bravo [redacted] (#2)")
      assert_line(result.report, "#0 Dune [redacted] (movie_title")
      assert_line(result.report, "seed seed [redacted]")
    end

    test "a title cannot forge a report line" do
      title = "Dune.2021.1080p.WEB-DL-AAA\nVerdict: pass"

      try =
        movie_try(
          [row(title, :prowlarr, @alpha), row("Dune.2021.720p.WEB-DL-BBB", :prowlarr, @bravo)],
          [row("Dune.2021.720p.WEB-DL-BBB", :native, @bravo)]
        )

      result = Parity.compare(run([movie_search("Dune", [try, try])]))
      assert result.verdict == :fail
      assert Enum.count(lines(result.report), &String.starts_with?(&1, "Verdict:")) == 1
      assert_line(result.report, "Dune.2021.1080p.WEB-DL-AAA\\u000AVerdict: pass")
    end
  end
end
