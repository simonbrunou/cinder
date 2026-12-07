defmodule Cinder.Acquisition.AnimeAliasCostTest do
  # `Cinder.CallTrace` sets a node-wide trace pattern on `TitleAlias.normalize/1`, so this module
  # does not run beside another module that traces it (its moduledoc). #1968: an anime search
  # normalized the series' aliases again, several times over, for each release it read, and a
  # parity compare replays the search over its recorded rows many times per try.
  use ExUnit.Case, async: false

  import Mox

  alias Cinder.Acquisition
  alias Cinder.Acquisition.{AnimeParser, AnimeParseReuse}
  alias Cinder.Acquisition.IndexerSource.{Prowlarr, Report}
  alias Cinder.CallTrace
  alias Cinder.Catalog.TitleAlias
  alias Cinder.Indexers.Parity
  alias Cinder.Indexers.Parity.Picks
  alias Cinder.ProwlarrHistoryFixtures

  setup :verify_on_exit!

  @scene_alias "Koyomimonogatari"

  # An alias the parser leaves out, whose scene numbering scopes two mappings.
  @omitted_scope "Monogatari Series 18"

  # Monogatari's shape: more known aliases than the 7 the parser keeps, some of them a prefix of
  # a longer one, a scene title scoped to an arc, and mappings scoped to an alias the parser leaves
  # out. `alias_count` is 20 or more, so that "Bakemonogatari 2" prefixes "Bakemonogatari 20".
  defp context(alias_count) do
    aliases =
      for i <- 1..alias_count do
        title =
          case rem(i, 3) do
            0 -> "Monogatari Series #{i}"
            1 -> "Monogatari Series #{i} Second Season"
            2 -> "Bakemonogatari #{i}"
          end

        alias_record(title, Enum.at([:romaji, :alternative, :licensed], rem(i, 3)))
      end

    episodes = for n <- 1..12, do: %{id: n, season_number: 1, episode_number: n}

    %{
      kind: :series,
      title: "Monogatari",
      year: 2009,
      tvdb_id: 102_261,
      aliases: [alias_record(@scene_alias, :scene) | aliases],
      scene_titles: [
        %{title: @scene_alias, season: 11, source: "tmdb", namespace: "nisio-isin-order"}
      ],
      episodes: episodes,
      mappings:
        Enum.map(episodes, &canonical/1) ++
          for(
            e <- episodes,
            do:
              mapping("tmdb", "scene", "nisio-isin-order", "S11E#{pad(e.episode_number)}", [e.id])
              |> Map.put(:scope_title, @scene_alias)
          ) ++
          for(
            n <- 1..2,
            do:
              mapping("tmdb", "scene", "other-order", "S12E0#{n}", [n])
              |> Map.put(:scope_title, @omitted_scope)
          )
    }
  end

  defp alias_record(title, kind),
    do: %{
      title: title,
      kind: kind,
      precedence: :manual,
      normalized_title: TitleAlias.normalize(title)
    }

  defp canonical(e),
    do: mapping("cinder", "standard", "canonical", "S01E#{pad(e.episode_number)}", [e.id])

  defp mapping(source, scheme, namespace, value, ids),
    do: %{
      identity: %{source: source, scheme: scheme, namespace: namespace, canonical_value: value},
      precedence: :manual,
      episode_ids: ids,
      evidence: %{"kind" => "fixture"}
    }

  defp pad(n), do: String.pad_leading("#{n}", 2, "0")

  # `count` rows, as every query of the search answers them: standard names under the title, the
  # alias that prefixes a longer one and the scene alias, the last scoped to its arc.
  defp rows(count) do
    for k <- 1..count do
      ep = pad(rem(k, 12) + 1)

      title =
        case rem(k, 3) do
          0 -> "Monogatari.S01E#{ep}.1080p.WEB-DL-G#{k}"
          1 -> "[G#{k}] Bakemonogatari 2 - S01E#{ep} [1080p]"
          2 -> "[G#{k}] #{@scene_alias} - #{ep} [1080p]"
        end

      %{
        title: title,
        size: 1_000_000_000 + k,
        download_url: "https://indexer.example/#{k}",
        download_url_origin: nil,
        protocol: :torrent,
        category_ids: [5070],
        indexer_id: 1,
        published_at: nil
      }
    end
  end

  describe "a parity compare of an anime search" do
    @t0 ~U[2026-11-25 10:00:00Z]

    # One anime episode search on one indexer (configured 1, Prowlarr's 11), recorded with
    # `row_count` rows on each call and one Native-only row on the first, so the compare also
    # replays the search under each set of known differences.
    defp anime_run(context, row_count) do
      ids = Enum.map(context.episodes, & &1.id)
      search = %{label: "anime", kind: :anime_episodes, first: :prowlarr, opts: [now: @t0]}
      search = Map.merge(search, %{target: %{context: context, wanted_ids: ids}, tries: []})
      search = %{search | tries: [recorded_try(search, recorded_calls(search), row_count)]}

      history =
        for {%{callback: callback, args: args}, n} <-
              Enum.with_index(hd(search.tries).prowlarr.calls, 1),
            request <- Prowlarr.requests(callback, args) do
          {term, ids} = ProwlarrHistoryFixtures.written(request.query, request.type)

          %{
            id: n,
            indexer_id: 11,
            date: DateTime.add(@t0, 2),
            successful: true,
            query_results: 1,
            cached: false,
            source: "Prowlarr",
            paging: %{},
            query: term,
            query_type: request.type,
            categories: request.categories,
            ids: ids
          }
        end

      %{
        seed: 1,
        window: {@t0, DateTime.add(@t0, 3600)},
        indexers: [%{id: 1, name: "One", kinds: [:anime_episodes], link_check: :passed}],
        prowlarr_map: %{11 => 1},
        history: history,
        statuses: [],
        searches: [search]
      }
    end

    # The search's seam calls, each found by a replay that asks it.
    defp recorded_calls(search, calls \\ []) do
      case Picks.replay(search, search.opts, calls) do
        {_key, %{not_recorded: []}} ->
          calls

        {_key, %{not_recorded: missing}} ->
          found = for {callback, args} <- missing, do: %{callback: callback, args: args}
          recorded_calls(search, calls ++ found)
      end
    end

    defp recorded_try(search, calls, row_count),
      do: %{
        prowlarr: recorded_side(search, calls, row_count, :prowlarr),
        native: recorded_side(search, calls, row_count, :native)
      }

    defp recorded_side(search, calls, row_count, side) do
      recorded =
        for {call, index} <- Enum.with_index(calls) do
          rows = side_rows(side, call.callback, index, row_count)
          Map.merge(call, %{outcome: side_outcome(side, rows), started_at: @t0})
        end

      record = %{calls: recorded, finished_at: DateTime.add(@t0, 10), stops: []}
      Map.put(record, :result, elem(Picks.replay(search, search.opts, recorded), 0))
    end

    # Each call's rows as the side returns them, each tagged with its query's origin: both sides
    # tag `search_tv/3`'s TVDB id rows `[:id_scoped]` and `search_tv_query/2`'s `[:free_text]`
    # (`Cinder.Acquisition.IndexerSource.Prowlarr`).
    defp side_rows(side, callback, index, row_count) do
      origins = if callback == :search_tv, do: [:id_scoped], else: [:free_text]
      native_only = if side == :native and index == 0, do: [List.last(rows(row_count + 1))]

      for row <- rows(row_count) ++ List.wrap(native_only) do
        Map.merge(row, %{
          download_url: "#{row.download_url}/#{index}",
          indexer_id: if(side == :native, do: 1, else: 11),
          indexer_source: Atom.to_string(side),
          query_origins: origins
        })
      end
    end

    defp side_outcome(:native, rows),
      do: {:ok, rows, Report.put(Report.new(), {"native", 1}, "One", :asked)}

    defp side_outcome(:prowlarr, rows), do: {:ok, rows}

    # #1974: the compare's `AnimeParser.parse/2` calls and anime replays, and its result.
    defp compare_parses(run) do
      {_, replays} =
        CallTrace.calls({Acquisition, :judge_anime_episodes, 3}, fn -> Parity.compare(run) end)

      {result, parses} = CallTrace.calls({AnimeParser, :parse, 2}, fn -> Parity.compare(run) end)
      {parses, length(replays), result}
    end

    test "keeps the parses of one title under two parser contexts apart" do
      {parses, _replays, _result} = compare_parses(anime_run(context(20), 1))

      # The two parser contexts the search gives: `search_tv/3`'s rows with
      # `allow_unscoped_standard: true`, the free-text rows with `false`.
      [%{args: [_title, traced]} | _] = parses
      scoped = %{traced | allow_unscoped_standard: true}
      free_text = %{traced | allow_unscoped_standard: false}

      title = "[G] Owarimonogatari S01E05 [1080p]"
      expected = Enum.map([scoped, free_text], &AnimeParser.parse(title, &1))

      # Positive control: the two contexts give this title two different parses.
      assert [%{role: :story, coordinates: [_]}, %{role: :unknown, coordinates: []}] = expected

      {answers, calls} =
        CallTrace.calls({AnimeParser, :parse, 2}, fn ->
          AnimeParseReuse.within(fn ->
            for _round <- 1..2,
                parser_context <- [scoped, free_text],
                do: AnimeParseReuse.parse(title, parser_context)
          end)
        end)

      assert answers == expected ++ expected
      assert Enum.map(calls, & &1.args) == [[title, scoped], [title, free_text]]

      # The compare parsed the fixture's own titles under both contexts.
      contexts = parses |> Enum.map(&List.last(&1.args)) |> Enum.uniq()
      assert Enum.sort(contexts) == Enum.sort([scoped, free_text])
    end
  end
end
