defmodule Cinder.Indexers.Parity.RowsTest do
  # Hand-written rows (#1624 point 1). The engine's own tests (`Cinder.Indexers.ParityTest`) run
  # these rules through `compare/1`; these pin each limit of one rule.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Parity.Rows

  # Prowlarr's 11 and 12 are the configured 1 and 2.
  @map %{11 => 1, 12 => 2}

  defp row(title, indexer_id, attrs \\ []),
    do:
      Map.merge(
        %{
          title: title,
          size: 1,
          download_url: "u/#{indexer_id}/#{title}",
          indexer_id: indexer_id
        },
        Map.new(attrs)
      )

  defp call(callback, args, rows),
    do: %{callback: callback, args: args, started_at: nil, outcome: {:ok, rows}}

  defp native(pair),
    do: pair |> elem(1) |> Map.fetch!(:outcome) |> Rows.rows() |> Enum.map(& &1.title)

  defp prowlarr(pair),
    do: pair |> elem(0) |> Map.fetch!(:outcome) |> Rows.rows() |> Enum.map(& &1.title)

  defp apply_one(
         difference,
         p_rows,
         n_rows,
         callback \\ :search_movie_query,
         args \\ ["Dune 2021", []]
       ) do
    [pair] =
      Rows.apply_differences(
        [{call(callback, args, p_rows), call(callback, args, n_rows)}],
        [difference],
        @map
      )

    pair
  end

  describe ":category_filter" do
    test "keeps a row with no category, an equal one, or a child of a searched parent, on a call that sent categories" do
      n = [
        row("none", 1, category_ids: []),
        row("nil", 1),
        row("movie", 1, category_ids: [2000]),
        row("movie child", 1, category_ids: [2040]),
        row("next parent", 1, category_ids: [3000]),
        row("tv", 1, category_ids: [5040]),
        row("one of two", 1, category_ids: [5040, 2045])
      ]

      assert native(apply_one(:category_filter, [], n)) == [
               "none",
               "nil",
               "movie",
               "movie child",
               "one of two"
             ]

      # An explicit category is not a parent: 2040 does not reach 2041.
      assert native(
               apply_one(
                 :category_filter,
                 [],
                 [row("sibling", 1, category_ids: [2041])],
                 :search_movie_query,
                 ["Dune", [categories: [2040]]]
               )
             ) == []

      # Book calls default to their own category.
      assert native(
               apply_one(
                 :category_filter,
                 [],
                 [row("book", 1, category_ids: [7020]), row("audio", 1, category_ids: [3030])],
                 :search_ebook_query,
                 ["Dune", []]
               )
             ) == ["book"]

      assert native(
               apply_one(
                 :category_filter,
                 [],
                 [row("book", 1, category_ids: [7020]), row("audio", 1, category_ids: [3030])],
                 :search_audiobook_query,
                 ["Dune", []]
               )
             ) == ["audio"]
    end
  end

  describe ":row_cap" do
    # `rows/4` builds Prowlarr rows with no query origin by default, which no Prowlarr callback
    # answers since #1739: they reach `Rows`' branches for a row with no origin. Native tags every
    # row with exactly one.
    defp rows(prefix, id, n, origins \\ nil),
      do: for(i <- 1..n, do: row("#{prefix}#{i}", id, query_origins: origins))

    defp native_rows(prefix, id, n), do: rows(prefix, id, n, [:free_text])

    test "keeps the first 1,000 Prowlarr rows of a group when Prowlarr has more and Native exactly 1,000" do
      pair =
        apply_one(:row_cap, rows("P", 11, 1002) ++ rows("Q", 12, 3), native_rows("P", 1, 1000))

      assert prowlarr(pair) == Enum.map(1..1000, &"P#{&1}") ++ ["Q1", "Q2", "Q3"]
      # Native's side is never changed.
      assert length(native(pair)) == 1000

      # On search_tv/3 the group is one origin's rows.
      tv = [123, "Show", 1]
      p = rows("I", 11, 2, [:id_scoped]) ++ rows("P", 11, 1001, [:free_text])
      n = rows("I", 1, 2, [:id_scoped]) ++ native_rows("P", 1, 1000)
      titles = prowlarr(apply_one(:row_cap, p, n, :search_tv, tv))
      assert {length(titles), "P1001" in titles, "I2" in titles} == {1002, false, true}
    end

    test "caps only the group where Native has exactly 1,000" do
      p = rows("P", 11, 1001) ++ rows("Q", 12, 1001)

      pair = apply_one(:row_cap, p, native_rows("P", 1, 1000) ++ native_rows("Q", 2, 999))
      titles = prowlarr(pair)
      refute "P1001" in titles
      assert "Q1001" in titles

      # Native's count reads each recorded row, so two copies of one link count twice here.
      copies = native_rows("P", 1, 1000) ++ [row("P1000", 1, query_origins: [:free_text])]
      assert "P1001" in prowlarr(apply_one(:row_cap, rows("P", 11, 1001), copies))

      # An untagged Prowlarr group whose Native rows came from two queries has no one query, even
      # when their sum is 1,000.
      two = native_rows("P", 1, 999) ++ rows("I", 1, 1, [:id_scoped])
      assert "P1001" in prowlarr(apply_one(:row_cap, rows("P", 11, 1001), two))
    end
  end

  # The rows of one indexer in one search_tv/3 call, tagged as each source tags them: Native one
  # origin per row, Prowlarr one per row, or both on a row its adapter merged by link.
  describe "count_keys/1 and native_count_keys/2" do
    # Two releases of one title and size on one indexer: one Prowlarr merged, one it split.
    test "each merged Prowlarr row makes the copies of one Native link count once, never two" do
      both = fn link ->
        for o <- [:id_scoped, :free_text], do: row("S", 1, download_url: link, query_origins: [o])
      end

      n = both.("u/1/a") ++ both.("u/1/d")
      merged = row("S", 11, download_url: "p/a", query_origins: [:id_scoped, :free_text])
      by_id = row("S", 11, download_url: "p/b-id", query_origins: [:id_scoped])
      by_text = row("S", 11, download_url: "p/b-text", query_origins: [:free_text])

      # Prowlarr found the split release by both queries: 3 rows on each side.
      p = [merged, by_id, by_text]
      assert Rows.count_keys(p) == %{{"S", 1} => 3}
      assert Rows.native_count_keys(n, p) == %{{"S", 1} => 3}

      # Prowlarr found it by the id query only: 2 against Native's 3, a difference.
      assert Rows.native_count_keys(n, [merged, by_id]) == %{{"S", 1} => 3}
      assert Rows.count_keys([merged, by_id]) == %{{"S", 1} => 2}

      # Copies with no link never count once, even with a merged row left over for them.
      unlinked =
        for o <- [:id_scoped, :free_text], do: row("S", 1, download_url: nil, query_origins: [o])

      three = for l <- ~w(p/a p/d p/x), do: %{merged | download_url: l}
      assert Rows.native_count_keys(unlinked ++ n, three) == %{{"S", 1} => 4}
    end
  end
end
