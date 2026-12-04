defmodule Cinder.Indexers.Parity.HistoryMatchTest do
  # Every entry is hand-written in the shape `ProwlarrReads.history/3` returns, with the fields
  # Prowlarr 3.1.0.5799's `HistoryService` writes (#1859).
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.Indexers.Parity.HistoryMatch

  defp entry(query, query_type, categories, ids \\ %{}),
    do: %{
      id: 1,
      indexer_id: 4,
      date: ~U[2026-11-27 13:20:12Z],
      successful: true,
      query_results: 0,
      cached: false,
      query: query,
      query_type: query_type,
      categories: categories,
      ids: ids,
      source: "Prowlarr",
      paging: %{}
    }

  defp expected(callback, args),
    do: Enum.map(Prowlarr.requests(callback, args), &HistoryMatch.expected/1)

  describe "expected/1" do
    test "strips the brace tokens of the request's type, trims the term and reads the ids" do
      assert expected(:search_tv, [76_885, "Cowboy Bebop", 1]) == [
               %{
                 term: "",
                 type: "tvsearch",
                 categories: [],
                 ids: %{"tvdbId" => 76_885, "season" => 1}
               },
               %{term: "Cowboy Bebop", type: "tvsearch", categories: [], ids: %{"season" => 1}}
             ]

      assert expected(:search_tv, [nil, "Cowboy Bebop", 0]) == [
               %{term: "Cowboy Bebop", type: "tvsearch", categories: [], ids: %{"season" => 0}}
             ]

      assert expected(:search, ["tt0119282"]) == [
               %{term: "", type: "movie", categories: [], ids: %{"imdbId" => 119_282}}
             ]

      assert expected(:search_ebook, ["Philip K. Dick", "Beyond Lies the Wub", []]) == [
               %{
                 term: "",
                 type: "book",
                 categories: [7020],
                 ids: %{"author" => "Philip K. Dick", "title" => "Beyond Lies the Wub"}
               }
             ]

      assert expected(:search_tv_query, ["Cowboy Bebop", [categories: [5070]]]) == [
               %{term: "Cowboy Bebop", type: "tvsearch", categories: [5070], ids: %{}}
             ]
    end

    test "a basic search keeps its tokens in the term, and a token's name reads in any case" do
      assert [%{term: "Dune {Season:1}", ids: ids}] =
               expected(:search_movie_query, ["Dune {Season:1}", []])

      assert ids == %{}

      assert HistoryMatch.expected(%{
               query: " {SEASON:2}{tvdbid:5} x ",
               type: "tvsearch",
               categories: []
             }) ==
               %{
                 term: "x",
                 type: "tvsearch",
                 categories: [],
                 ids: %{"season" => 2, "tvdbId" => 5}
               }
    end

    test "an id Prowlarr cannot parse is not written, as Prowlarr drops it" do
      assert HistoryMatch.expected(%{
               query: "{TvdbId:abc}{ImdbId:tt0}",
               type: "tvsearch",
               categories: []
             }) ==
               %{term: "", type: "tvsearch", categories: [], ids: %{}}
    end
  end

  describe "matches?/3" do
    # Each row: a request, the entry its own query wrote, and one entry per field that the rule
    # reads, each changed alone from the own entry, which must not match. Each is matched with a
    # fan-out that could rewrite the type (a Newznab or Torznab indexer in the request, #1963), as
    # the two rows "rewritten to search" need.
    @rows [
      {"TVDB id", :search_tv, [76_885, "Cowboy Bebop", 1], 0,
       {"", "tvsearch", [], %{"tvdbId" => "76885", "season" => "1"}}},
      {"title", :search_tv, [76_885, "Cowboy Bebop", 1], 1,
       {"Cowboy Bebop", "tvsearch", [], %{"season" => "1"}}},
      {"title rewritten to search", :search_tv, [76_885, "Cowboy Bebop", 1], 1,
       {"Cowboy Bebop", "search", [], %{"season" => "1"}}},
      {"anime free text rewritten to search", :search_tv_query,
       ["Cowboy Bebop", [categories: [5070]]], 0, {"Cowboy Bebop", "search", [5070], %{}}},
      {"IMDb id", :search, ["tt0119282"], 0, {"", "movie", [], %{"imdbId" => "tt0119282"}}},
      {"movie title", :search_movie_query, ["Bridget Jones: The Edge of Reason 2004", []], 0,
       {"Bridget Jones: The Edge of Reason 2004", "search", [2000], %{}}},
      {"ISBN", :search_ebook_query, ["9781775414742", []], 0,
       {"9781775414742", "search", [7020], %{}}},
      {"structured book", :search_ebook, ["Philip K. Dick", "Beyond Lies the Wub", []], 0,
       {"", "book", [7020], %{"author" => "Philip K. Dick", "title" => "Beyond Lies the Wub"}}}
    ]

    test "the entry a request wrote matches it, and one with another term, type, category set, id, source or paging, or an id missing, does not" do
      for {label, callback, args, index, {query, type, categories, ids}} <- @rows do
        request = Enum.at(expected(callback, args), index)
        own = entry(query, type, categories, ids)
        assert HistoryMatch.matches?(own, request, true), label

        fields = [
          {:term, %{own | query: own.query <> " Kai"}},
          {:type, %{own | query_type: "music"}},
          {:categories, %{own | categories: [5000 | categories]}},
          {:extra_id, %{own | ids: Map.put(ids, "tmdbId", "1")}},
          # An id the entry holds but no request can carry matches none.
          {:unreadable_id, %{own | ids: Map.put(ids, "tvMazeId", "abc")}},
          # A Sonarr linked to Prowlarr, through `NewznabController`, and a paged request.
          {:source, %{own | source: "Sonarr"}},
          {:offset, %{own | paging: %{"offset" => "100"}}},
          {:limit, %{own | paging: %{"limit" => "100"}}}
        ]

        other_ids =
          for {field, value} <- ids, do: {field, %{own | ids: %{ids | field => value <> "9"}}}

        missing_ids =
          for {field, _value} <- ids,
              do: {{:missing, field}, %{own | ids: Map.delete(ids, field)}}

        for {what, entry} <- fields ++ other_ids ++ missing_ids, rewrites? <- [true, false] do
          refute HistoryMatch.matches?(entry, request, rewrites?), "#{label}: #{inspect(what)}"
        end
      end
    end

    test "a live poller's entries, shaped as those of run 2's prod history, match none of the run's requests" do
      run =
        Enum.flat_map(
          [
            {:search_tv, [76_885, "Cowboy Bebop", 1]},
            {:search_tv_query, ["Cowboy Bebop", [categories: [5070]]]},
            {:search_ebook_query, ["9781775414742", []]},
            {:search_ebook_query, ["Beyond Lies the Wub Philip K. Dick", []]},
            {:search_audiobook_query, ["Project Hail Mary Andy Weir", []]}
          ],
          fn {callback, args} -> expected(callback, args) end
        )

      poller = [
        entry("Dragon Ball Z Kai", "tvsearch", [], %{"season" => "6"}),
        entry("", "tvsearch", [], %{"tvdbId" => "88031", "season" => "6"}),
        entry("Dragon Ball Z Kai", "search", [5070]),
        entry("Cowboy Bebop", "search", [5070, 5000]),
        entry("Cowboy Bebop", "tvsearch", [], %{"season" => "6"})
      ]

      # Matched as the run's Newznab fan-out reads them, the widest rule (#1963).
      for e <- poller,
          do: refute(Enum.any?(run, &HistoryMatch.matches?(e, &1, true)), inspect(e))

      # The control: the run's own entries match.
      own = [entry("Cowboy Bebop", "search", [5070]), entry("9781775414742", "search", [7020])]
      for e <- own, do: assert(Enum.any?(run, &HistoryMatch.matches?(e, &1, true)), inspect(e))
    end

    # #1963: Prowlarr rewrites a `tvsearch`, `movie` or `book` request's type to `search` only
    # through the Newznab request generator, which only a Newznab or Torznab indexer of the
    # request runs.
    test "with a fan-out that cannot rewrite, an entry typed search matches only a search request" do
      rewritten = [
        # Both tvsearch requests of Cowboy Bebop's season 1: by TVDB id, then by title.
        {:search_tv, [76_885, "Cowboy Bebop", 1], 0,
         {"", [], %{"tvdbId" => "76885", "season" => "1"}}},
        {:search_tv, [76_885, "Cowboy Bebop", 1], 1, {"Cowboy Bebop", [], %{"season" => "1"}}},
        {:search, ["tt0119282"], 0, {"", [], %{"imdbId" => "tt0119282"}}},
        {:search_ebook, ["Philip K. Dick", "Beyond Lies the Wub", []], 0,
         {"", [7020], %{"author" => "Philip K. Dick", "title" => "Beyond Lies the Wub"}}}
      ]

      for {callback, args, index, {query, categories, ids}} <- rewritten do
        request = Enum.at(expected(callback, args), index)
        assert request.type in ["tvsearch", "movie", "book"]
        label = "#{callback} #{request.type}"

        refute HistoryMatch.matches?(entry(query, "search", categories, ids), request, false),
               label

        assert HistoryMatch.matches?(entry(query, "search", categories, ids), request, true),
               label

        # The entry of the request's own type matches either way.
        for rewrites? <- [true, false] do
          assert HistoryMatch.matches?(
                   entry(query, request.type, categories, ids),
                   request,
                   rewrites?
                 ),
                 label
        end
      end

      # A request typed search matches an entry typed search either way.
      [request] = expected(:search_movie_query, ["Bridget Jones: The Edge of Reason 2004", []])
      own = entry("Bridget Jones: The Edge of Reason 2004", "search", [2000])

      for rewrites? <- [true, false] do
        assert HistoryMatch.matches?(own, request, rewrites?)
      end
    end
  end

  describe "rewrites?/1" do
    test "a fan-out with a Newznab or Torznab indexer can rewrite; Cardigann, others, unknown and none cannot" do
      for implementations <- [
            ["Newznab"],
            ["Torznab"],
            ["Cardigann", "Newznab"],
            [nil, "Torznab"]
          ] do
        assert HistoryMatch.rewrites?(implementations), inspect(implementations)
      end

      for implementations <- [[], ["Cardigann"], ["Cardigann", "Nyaa"], [nil], ["newznab"]] do
        refute HistoryMatch.rewrites?(implementations), inspect(implementations)
      end
    end
  end
end
