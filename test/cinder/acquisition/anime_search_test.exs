defmodule Cinder.Acquisition.AnimeSearchTest do
  use ExUnit.Case, async: true

  import Mox
  import Cinder.IndexerStubs, only: [anime_sweep_pick: 3]

  alias Cinder.Acquisition
  alias Cinder.Acquisition.Anime
  alias Cinder.Acquisition.IndexerMock

  setup :verify_on_exit!

  test "movie search preserves provenance and unions metadata across a URL duplicate" do
    context = movie_context([alias_map("Kimi no Na wa", :romaji)])
    result = raw("[Group] Kimi no Na wa (2016) [1080p]", "same")

    expect(IndexerMock, :search, fn "tt1" -> {:ok, [result]} end)

    expect(IndexerMock, :search_movie_query, 2, fn query, categories: [5070] ->
      send(self(), {:movie_query, query})

      if query == "Kimi no Na wa 2016" do
        {:ok, [%{result | category_ids: [5070]}]}
      else
        {:ok, []}
      end
    end)

    assert {:ok, [release], false} = Anime.search_movie(IndexerMock, "tt1", context, [])
    assert Enum.sort(release.query_origins) == [:free_text, :id_scoped]
    assert release.category_ids == [5070]
    assert_receive {:movie_query, "Your Name 2016"}
    assert_receive {:movie_query, "Kimi no Na wa 2016"}
  end

  test "a garbled indexer title in the free-text result set does not crash the movie search (#451)" do
    context = movie_context([])
    garbled = <<0xFF, 0xFE, 0x80, 0x81, "S01E01", 0xC0, 0xAF>>
    good = raw("Your Name (2016) [1080p]", "good")

    expect(IndexerMock, :search, fn "tt1" -> {:ok, []} end)

    expect(IndexerMock, :search_movie_query, fn "Your Name 2016", categories: [5070] ->
      {:ok, [raw(garbled, "garbled"), good]}
    end)

    assert {:ok, [release], false} = Anime.search_movie(IndexerMock, "tt1", context, [])
    assert release.title == "Your Name (2016) [1080p]"
  end

  test "the anime movie sweep never takes the id-scoped row the panel lists as title_mismatch" do
    context = movie_context([])

    expect(IndexerMock, :search, fn "tt1" ->
      {:ok, [raw("[Group] Weathering With You (2019) [1080p]", "other-film")]}
    end)

    expect(IndexerMock, :search_movie_query, fn _query, categories: [5070] -> {:ok, []} end)

    assert :no_match = Acquisition.best_anime_movie("tt1", context, [])
  end

  test "an anime movie search with a failed query can't call a miss no match" do
    context = movie_context([])

    expect(IndexerMock, :search, fn "tt1" -> {:error, :timeout} end)
    expect(IndexerMock, :search_movie_query, fn _query, categories: [5070] -> {:ok, []} end)

    assert {:error, :incomplete_search} = Acquisition.best_anime_movie("tt1", context, [])
  end

  # #699: a TVDB-scoped result is scope, not identity proof. The indexer reporting the series' own
  # TVDB id proves it under any name, another series' id drops it, and otherwise its name has to
  # lead with the title or an alias.
  test "the anime episode sweep never takes an id-scoped result named after another series (#699)" do
    expect(IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok, [raw("86 Eighty-Six S01E01 [1080p]", "other-series")]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn _query, categories: [5070] -> {:ok, []} end)

    assert :no_match = Acquisition.best_anime_releases(series_context(99), [11])
  end

  test "an id-scoped episode result needs the series' TVDB id or a name leading with a title (#699)" do
    context = %{
      series_context(99)
      | title: "Frieren: Beyond Journey's End",
        aliases: [alias_map("Sousou no Frieren", :romaji), alias_map("葬送のフリーレン", :native)]
    }

    expect(IndexerMock, :search_tv, fn 99, "Frieren: Beyond Journey's End", 1 ->
      {:ok,
       [
         raw("86 Eighty-Six S01E01 [1080p]", "other-name"),
         Map.put(raw("86 Eighty-Six S01E01 [1080p]", "own-id"), :tvdb_id, 99),
         Map.put(raw("[Group] Sousou no Frieren S01E01 [1080p]", "other-id"), :tvdb_id, 77),
         raw("Not.Frieren.Beyond.Journeys.End.S01E01.1080p", "embedded"),
         # The scene spelling drops the colon and the apostrophe the TMDB title has.
         raw("Frieren.Beyond.Journeys.End.S01E01.1080p.WEB.H264-GRP", "scene"),
         raw("[SubsPlease] Sousou no Frieren S01E01 (1080p)", "romaji"),
         raw("[Group] 葬送のフリーレン S01E01 [1080p]", "native")
       ]}
    end)

    expect(IndexerMock, :search_tv_query, 4, fn _query, categories: [5070] -> {:ok, []} end)

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(context, [11], [])

    # The panel lists every dropped row as a title mismatch the operator may override.
    assert Map.new(judged.rows, &{&1.release.download_url, &1.verdict}) == %{
             "other-name" => {:rejected, :title_mismatch},
             "own-id" => :ok,
             "other-id" => {:rejected, :title_mismatch},
             "embedded" => {:rejected, :title_mismatch},
             "scene" => :ok,
             "romaji" => :ok,
             "native" => :ok
           }

    assert Enum.map(judged.kept, & &1.download_url) == ["own-id", "scene", "romaji", "native"]

    for release <- judged.kept do
      selected = anime_sweep_pick([release], context, [11])

      assert match?({:ok, %{assignments: [%{episode_ids: [11]}]}}, selected),
             "#{release.download_url}: #{inspect(selected)}"
    end
  end

  # As #624 for movies: with no title or alias a scene name could spell (native script only),
  # nothing can confirm or refute a release name, so the id scope stays the only evidence.
  test "a series with no usable title keeps its id-scoped episode results (#699)" do
    context = %{series_context(99) | title: "葬送のフリーレン"}

    expect(IndexerMock, :search_tv, fn 99, "葬送のフリーレン", 1 ->
      {:ok, [raw("Sousou no Frieren S01E01 [1080p]", "kept")]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn _query, categories: [5070] -> {:ok, []} end)

    assert {:ok, %{assignments: [%{episode_ids: [11], release: release}]}} =
             Acquisition.best_anime_releases(context, [11])

    assert release.download_url == "kept"
  end

  test "URL duplicates keep the TVDB id their copies report, none when only some are the series' (#699)" do
    expect(IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok,
       [
         raw("Show S01E01 [1080p]", "one"),
         Map.put(raw("Show S01E01 [720p]", "two"), :tvdb_id, 99),
         Map.put(raw("Show S01E01 [480p]", "three"), :tvdb_id, 77),
         Map.put(raw("Show S01E01 [2160p]", "four"), :tvdb_id, 77)
       ]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn
      "Show", categories: [5070] ->
        {:ok,
         [
           Map.put(raw("Show S01E01 [1080p]", "one"), :tvdb_id, 99),
           Map.put(raw("Show S01E01 [720p]", "two"), :tvdb_id, 77),
           Map.put(raw("Show S01E01 [480p]", "three"), :tvdb_id, 88),
           Map.put(raw("Show S01E01 [2160p]", "four"), :tvdb_id, 88)
         ]}

      "Show S01E01", categories: [5070] ->
        {:ok,
         [
           Map.put(raw("Show S01E01 [720p]", "two"), :tvdb_id, 99),
           Map.put(raw("Show S01E01 [480p]", "three"), :tvdb_id, 99)
         ]}
    end)

    assert {:ok, [one, two, three, four], false} =
             Anime.search_episodes(IndexerMock, series_context(99), [11], [])

    assert {one.download_url, one.tvdb_id} == {"one", 99}
    assert {two.download_url, two.tvdb_id} == {"two", nil}
    assert {three.download_url, three.tvdb_id} == {"three", nil}
    # Copies naming only other series keep one of their ids, which still drops the result.
    assert {four.download_url, four.tvdb_id} == {"four", 77}
  end

  # #871: the free-text guard reads the reported TVDB id the way #699's id-scoped rule does, and a
  # year more than one off the series' names a same-titled other series, as in the season guard.
  test "the anime episode sweep never takes a free-text result naming another year (#871)" do
    sweep = fn name ->
      answer_free_text(series_context(99), 2, [raw(name, name)])
      Acquisition.best_anime_releases(series_context(99), [11])
    end

    assert :no_match = sweep.("Show.S01E01.1999.1080p.WEB-DL-GRP")

    assert {:ok, %{assignments: [%{episode_ids: [11], release: release}]}} =
             sweep.("Show.S01E01.2020.1080p.WEB-DL-GRP")

    assert release.query_origins == [:free_text]

    # Every year has to be off: one within a year of the series' keeps the result.
    assert {:ok, %{assignments: [%{episode_ids: [11]}]}} =
             sweep.("Show.S01E01.2020.1999.1080p.WEB-DL-GRP")
  end

  # Dropped in the search, as a free-text result naming another title is (#775), so the panel never
  # lists them.
  test "the manual search never lists a free-text result naming another year (#871)" do
    context = %{
      series_context(99)
      | mappings: [mapping("standard", "S01E01", [11]), mapping("absolute", "1", [11])]
    }

    answer_free_text(context, 3, [
      raw("[Group] Show S01E01 (1999) [1080p]", "year-after-coordinate"),
      raw("[Group] Show - 01 [1080p] (1999)", "year-after-absolute"),
      raw("Show.1999.S01E01.1080p.WEB-DL-GRP", "scene-year-before"),
      raw("[Group] Show (1999) S01E01 [1080p]", "anime-year-before"),
      raw("Show.S01E01.2021.1080p.WEB-DL-GRP", "one-year-off"),
      # The absolute mapping reads "01": the year, not the number, drops "year-after-absolute".
      raw("[Group] Show - 01 [720p]", "absolute-no-year")
    ])

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(context, [11], [])

    assert Map.new(judged.rows, &{&1.release.download_url, &1.verdict}) == %{
             "one-year-off" => :ok,
             "absolute-no-year" => :ok
           }
  end

  # Decided in triage (#871): another series' reported TVDB id drops a free-text result, as it does
  # an id-scoped one (#699) and a season result (`tv_title_match?/2`).
  test "the anime episode sweep never takes a free-text result reporting another series' TVDB id (#871)" do
    sweep = fn reported_id ->
      result = Map.put(raw("[Group] Show S01E01 [720p]", "free-text"), :tvdb_id, reported_id)
      answer_free_text(series_context(99), 2, [result])
      Acquisition.best_anime_releases(series_context(99), [11])
    end

    assert :no_match = sweep.(77)
    assert {:ok, %{assignments: [%{episode_ids: [11]}]}} = sweep.(99)
    assert {:ok, %{assignments: [%{episode_ids: [11]}]}} = sweep.(nil)

    answer_free_text(series_context(99), 2, [
      Map.put(raw("[Group] Show S01E01 [720p]", "other-id"), :tvdb_id, 77),
      Map.put(raw("[Group] Show S01E01 [1080p]", "own-id"), :tvdb_id, 99)
    ])

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(series_context(99), [11], [])
    assert Enum.map(judged.rows, & &1.release.download_url) == ["own-id"]
  end

  # #1644: each indexer's result of one link names its own indexer, with the query origins of
  # every copy of the link.
  test "each indexer's result of one link keeps its own provenance (#1644)" do
    result = Map.put(raw("86 Eighty-Six S01E01 [1080p]", "both"), :tvdb_id, 99)

    expect(IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok, [Map.merge(result, provenance(1, "prowlarr", "One", 3))]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn
      "Show", categories: [5070] -> {:ok, [Map.merge(result, provenance(2, "native", "Two", 8))]}
      _query, categories: [5070] -> {:ok, []}
    end)

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(series_context(99), [11], [])

    assert judged.kept |> Enum.map(&provenance_row/1) |> Enum.sort() == [
             {1, "prowlarr", "One", "https://one.example", 3, [:id_scoped, :free_text]},
             {2, "native", "Two", "https://two.example", 8, [:id_scoped, :free_text]}
           ]
  end

  test "each indexer's result of one link takes its provenance from its first copy (#1644)" do
    result = Map.put(raw("86 Eighty-Six S01E01 [1080p]", "both"), :tvdb_id, 99)

    expect(IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok,
       [
         Map.merge(result, provenance(1, "prowlarr", "One", 3)),
         Map.merge(result, provenance(2, "native", "Two", 8))
       ]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn
      "Show", categories: [5070] ->
        {:ok, [Map.merge(result, provenance(2, "native", "Two later", 9))]}

      _query, categories: [5070] ->
        {:ok, []}
    end)

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(series_context(99), [11], [])

    assert judged.kept |> Enum.map(&provenance_row/1) |> Enum.sort() == [
             {1, "prowlarr", "One", "https://one.example", 3, [:id_scoped, :free_text]},
             {2, "native", "Two", "https://two.example", 8, [:id_scoped, :free_text]}
           ]
  end

  test "a link's copy with no indexer id leaves the named copy its own provenance (#1644)" do
    result = Map.put(raw("86 Eighty-Six S01E01 [1080p]", "both"), :tvdb_id, 99)

    expect(IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok, [Map.merge(result, provenance(nil, "prowlarr", "Nameless", 1))]}
    end)

    expect(IndexerMock, :search_tv_query, 2, fn
      "Show", categories: [5070] ->
        {:ok, [Map.merge(result, provenance(7, "prowlarr", "Seven", 7))]}

      _query, categories: [5070] ->
        {:ok, []}
    end)

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(series_context(99), [11], [])

    assert Enum.map(judged.kept, &provenance_row/1) == [
             {7, "prowlarr", "Seven", "https://seven.example", 7, [:id_scoped, :free_text]}
           ]
  end

  test "partial query failures retain results and all-query failure returns the first reason" do
    context = movie_context([])

    expect(IndexerMock, :search, fn "tt1" -> {:error, :id_down} end)

    expect(IndexerMock, :search_movie_query, fn "Your Name 2016", categories: [5070] ->
      {:ok, [raw("Your Name (2016) [1080p]", "fallback")]}
    end)

    assert {:ok, [_release], true} = Anime.search_movie(IndexerMock, "tt1", context, [])

    expect(IndexerMock, :search, fn "tt2" -> {:error, :id_down} end)

    expect(IndexerMock, :search_movie_query, fn "Your Name 2016", categories: [5070] ->
      {:error, :free_text_down}
    end)

    assert {:error, :id_down} = Anime.search_movie(IndexerMock, "tt2", context, [])
  end

  defp movie_context(aliases) do
    %{
      kind: :movie,
      title: "Your Name",
      year: 2016,
      aliases: aliases,
      localized_titles: [],
      profile: %{effective: :anime}
    }
  end

  defp series_context(tvdb_id) do
    %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: tvdb_id,
      aliases: [],
      episodes: [%{id: 11, season_number: 1, episode_number: 1}],
      mappings: [mapping("standard", "S01E01", [11])]
    }
  end

  defp alias_map(title, kind, precedence \\ :manual) do
    %{
      title: title,
      kind: kind,
      precedence: precedence,
      normalized_title: title |> String.normalize(:nfkc) |> String.downcase()
    }
  end

  defp mapping(scheme, value, episode_ids) do
    %{
      identity: %{
        source: "fixture",
        scheme: scheme,
        namespace: "fixture",
        canonical_value: value
      },
      precedence: :manual,
      episode_ids: episode_ids,
      evidence: %{"kind" => "fixture"}
    }
  end

  # The indexer fields of one copy, its link origin named after the indexer.
  defp provenance(indexer_id, source, name, credentials_version) do
    %{
      indexer_id: indexer_id,
      indexer_source: source,
      indexer_name: name,
      download_url_origin:
        "https://#{name |> String.split() |> hd() |> String.downcase()}.example",
      credentials_version: credentials_version
    }
  end

  defp provenance_row(release) do
    {release.indexer_id, release.indexer_source, release.indexer_name,
     release.download_url_origin, release.credentials_version, release.query_origins}
  end

  defp raw(title, download_url) do
    %{
      title: title,
      size: 2_000_000_000,
      download_url: download_url,
      download_url_origin: nil,
      protocol: :torrent,
      category_ids: [],
      indexer_id: nil,
      published_at: nil
    }
  end

  # The season query answers nothing and the series' title query answers `results`, so every result
  # reaches the search as free text. `query_count` is the number of free-text queries the context
  # sends: its titles plus one per queryable coordinate.
  defp answer_free_text(context, query_count, results) do
    tvdb_id = context.tvdb_id
    title = context.title

    expect(IndexerMock, :search_tv, fn ^tvdb_id, ^title, 1 -> {:ok, []} end)

    expect(IndexerMock, :search_tv_query, query_count, fn
      ^title, categories: [5070] -> {:ok, results}
      _query, categories: [5070] -> {:ok, []}
    end)
  end
end
