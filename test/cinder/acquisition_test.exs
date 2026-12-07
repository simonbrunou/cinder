defmodule Cinder.AcquisitionTest do
  use ExUnit.Case, async: true

  import Mox
  import Cinder.AnimeFixtures, only: [neutral_anime_policy: 1]
  import Cinder.IndexerStubs

  alias Cinder.Acquisition
  alias Cinder.Acquisition.Anime
  alias Cinder.Acquisition.Release
  alias Cinder.Acquisition.ReleaseJudge
  alias Cinder.Catalog.Episode
  alias Cinder.Catalog.Series

  setup :verify_on_exit!

  @gb 1_000_000_000

  # A raw indexer result map with sensible defaults; override per case.
  defp raw(attrs) do
    Map.merge(
      %{title: "Movie.2020.1080p.BluRay.x264-GRP", size: 8 * @gb, download_url: "u", seeders: 10},
      Map.new(attrs)
    )
  end

  defp series(attrs \\ []), do: struct(%Series{tvdb_id: 123, title: "The Office"}, attrs)

  # `Catalog.movie_acquisition_context/1`'s shape; `raw/1`'s default release names this movie.
  defp movie_context(attrs \\ []) do
    Map.merge(
      %{imdb_id: "tt1", title: "Movie", year: 2020, aliases: [], localized_titles: []},
      Map.new(attrs)
    )
  end

  # Each result has its own download URL, as an indexer returns them: a season's release list keeps
  # one copy per URL (`Acquisition.judge_season/3`).
  defp raw_tv(title, attrs \\ []),
    do:
      Map.merge(%{title: title, size: 2 * @gb, download_url: title, seeders: 10}, Map.new(attrs))

  test "anime movie waiting is advisory and empty preferences are a no-op" do
    now = ~U[2026-07-13 12:00:00Z]

    fallback =
      %{
        Release.new(%{
          title: "Your Name (2016) [1080p]",
          size: 8 * @gb,
          download_url: "fallback",
          published_at: now
        })
        | group: "Other"
      }

    assert {:waiting_for_preferred_group, %{retry_at: ~U[2026-07-14 12:00:00Z]}} =
             Anime.select_movie([fallback],
               anime_policy: anime_policy(preferred_groups: ["trusted"]),
               now: now
             )

    no_timestamp = %{fallback | published_at: nil}
    assert {:ok, ^no_timestamp} = Anime.select_movie([no_timestamp])

    assert {:ok, %Release{download_url: "fallback", published_at: nil}} =
             Anime.select_movie([no_timestamp], anime_policy: anime_policy(preferred_groups: []))
  end

  # A resolved anime policy that contradicts nothing, so only the group wait decides.
  defp anime_policy(overrides), do: neutral_anime_policy(overrides)

  test "best_anime_releases/3 exposes stable-ID selection without changing the TV poller API" do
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
            source: "cinder",
            scheme: "standard",
            namespace: "canonical",
            canonical_value: "S01E01"
          },
          precedence: :manual,
          episode_ids: [11],
          evidence: %{"kind" => "canonical_standard"}
        }
      ]
    }

    expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, "Show", 1 ->
      {:ok, [raw_tv("[Group] Show S01E01 [1080p]", download_url: "anime")]}
    end)

    expect(Cinder.Acquisition.IndexerMock, :search_tv_query, 2, fn _query, categories: [5070] ->
      {:ok, []}
    end)

    assert {:ok, %{assignments: [%{episode_ids: [11]}]}} =
             Acquisition.best_anime_releases(context, [11])
  end

  test "best_anime_releases/3 skips indexer work for an empty wanted set" do
    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts ->
      send(self(), :unexpected_empty_search)
      {:ok, []}
    end)

    assert :no_match =
             Acquisition.best_anime_releases(
               %{
                 kind: :series,
                 title: "Show",
                 year: 2020,
                 tvdb_id: 99,
                 aliases: [],
                 episodes: [],
                 mappings: []
               },
               []
             )

    refute_received :unexpected_empty_search
  end

  test "best_release/3 returns :no_match when nothing survives the rules" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _query, _opts ->
      {:ok, [raw(title: "Movie.2020.1080p.BluRay.x264-GRP", size: 50 * @gb)]}
    end)

    assert :no_match = Acquisition.best_release("tt1375666", movie_context(), max_size: 20 * @gb)
  end

  test "best_release/3 returns :no_match on an empty indexer result" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _query, _opts -> {:ok, []} end)

    assert :no_match = Acquisition.best_release("tt1375666", movie_context())
  end

  test "best_release returns :no_language_match when nothing satisfies the pick" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok, [raw(title: "Movie.2020.1080p.BluRay.x264-EN", size: 8 * @gb)]}
    end)

    assert :no_language_match =
             Acquisition.best_release("tt1", movie_context(),
               max_size: 20 * @gb,
               preferred_language: "french",
               original_language: "en"
             )
  end

  test "best_release with no language preference is unchanged (any/nil)" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok, [raw(title: "Movie.2020.FRENCH.1080p.BluRay.x264-FR", size: 8 * @gb)]}
    end)

    assert {:ok, %Release{group: "FR"}} =
             Acquisition.best_release("tt1", movie_context(),
               max_size: 20 * @gb,
               preferred_language: "any",
               original_language: "en"
             )
  end

  test "best_release: a recognised foreign dub never outranks the original-language release" do
    # The Hungarian bug: the dub used to parse to nil, was assumed 'original', and could outscore
    # the French release. Now it's tagged HUNGARIAN and dropped, so French wins despite being smaller.
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Chasse.Gardee.2024.HUNGARIAN.1080p.WEB-DL.x264-GRP", size: 12 * @gb),
         raw(title: "Chasse.Gardee.2024.FRENCH.1080p.BluRay.x264-FR", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{language: "FRENCH"}} =
             Acquisition.best_release("tt1", movie_context(title: "Chasse gardée"),
               max_size: 20 * @gb,
               preferred_language: "original",
               original_language: "fr"
             )
  end

  test "best_release: an untagged release never outranks a confirmed original-language one" do
    # No language token → not a confirmed match → ranked below the tagged FRENCH release, so it
    # can't masquerade as the French original and outscore the real one (it is a bigger 1080p,
    # which wins on every non-language axis).
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Chasse.Gardee.2024.1080p.WEB-DL.x264-GRP", size: 12 * @gb),
         raw(title: "Chasse.Gardee.2024.FRENCH.1080p.BluRay.x264-FR", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{language: "FRENCH"}} =
             Acquisition.best_release("tt1", movie_context(title: "Chasse gardée"),
               max_size: 20 * @gb,
               preferred_language: "original",
               original_language: "fr"
             )
  end

  # The reported mis-grab: an indexer answered the `{ImdbId:...}` search for "Spider-Man: Brand New
  # Day" with another film's release, and the scorer took it because it was the bigger file.
  test "best_release/3 never grabs an id-scoped result that spells none of the movie's titles" do
    context = movie_context(imdb_id: "tt22084616", title: "Spider-Man: Brand New Day", year: 2026)
    wrong = raw(title: "Spider-Island.2026.1080p.WEB-DL.x264-BIG", size: 15 * @gb)
    right = raw(title: "Spider-Man.Brand.New.Day.2026.1080p.WEB-DL.x264-GRP", size: 6 * @gb)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt22084616", _query, _opts ->
      {:ok, [wrong, right]}
    end)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt22084616", _query, _opts ->
      {:ok, [wrong]}
    end)

    assert {:ok, %Release{group: "GRP"}} =
             Acquisition.best_release("tt22084616", context, max_size: 20 * @gb)

    assert :no_match = Acquisition.best_release("tt22084616", context, max_size: 20 * @gb)
  end

  # #1632: under the built-in source an indexer that takes no IMDb id is asked by "Title Year", so
  # one standard movie search can answer id-scoped and free-text rows.
  describe "judge_movie/3 with an IMDb id: one search_movie/3 call and a guard per row" do
    defp dune(attrs \\ []),
      do: movie_context([imdb_id: "tt1160419", title: "Dune", year: 2021] ++ attrs)

    # The row of `title` in the judged record.
    defp judged_row({:ok, %ReleaseJudge{rows: rows}}, title),
      do: Enum.find(rows, &(&1.release.title == title)) || flunk("no row #{title}")

    test "asks search_movie/3 once with the \"Title Year\" query, and never search/1" do
      deny(Cinder.Acquisition.IndexerMock, :search, 1)
      deny(Cinder.Acquisition.IndexerMock, :search_movie_query, 2)

      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1160419", "Dune 2021", [] ->
        {:ok, [raw(title: "Dune.2021.1080p.BluRay.x264-GRP")]}
      end)

      assert {:ok, %ReleaseJudge{guard: {:imdb, _context}}} =
               Acquisition.judge_movie("tt1160419", dune(), [])
    end

    test "with no Latin needle in the title, every text-only row is dropped and an id-scoped one kept" do
      context = dune(title: "デューン", localized_titles: [], aliases: [])

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts ->
        {:ok,
         [
           raw(
             title: "Dune.2021.1080p.WEB-DL-TXT",
             download_url: "t",
             query_origins: [:free_text]
           ),
           raw(title: "Dune.2021.1080p.WEB-DL-ID", download_url: "i", query_origins: [:id_scoped])
         ]}
      end)

      judged = Acquisition.judge_movie("tt1160419", context, [])
      assert judged_row(judged, "Dune.2021.1080p.WEB-DL-TXT").dropped_at == :title_guard
      assert judged_row(judged, "Dune.2021.1080p.WEB-DL-ID").dropped_at == nil
    end
  end

  # `best_release/3` with no IMDb id: the free-text Title.Year search.
  defp best_by_title(title, year, opts \\ []),
    do: Acquisition.best_release(nil, movie_context(imdb_id: nil, title: title, year: year), opts)

  # Issue #195 — the free-text fallback for a TMDB title with no IMDb id. Without the id token
  # the title+year guard is the only thing pinning identity, so both halves are load-bearing.
  describe "best_release/3 with no IMDb id" do
    test "with no known year, anchors on the LAST year token only" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn "Dune", [] ->
        {:ok,
         [
           raw(title: "Dune.Drifter.1080p.WEB-DL-GRP"),
           raw(title: "Sand.Dune.2021.2160p.BluRay.x265-GRP"),
           raw(title: "Dune.1984.1080p.BluRay.x264-GRP")
         ]}
      end)

      assert {:ok, %Release{title: "Dune.1984.1080p.BluRay.x264-GRP"}} =
               best_by_title("Dune", nil)
    end
  end

  # `Catalog.season_acquisition_context/2`'s shape for season 1 of `series/1`.
  defp season_context(attrs) do
    Map.merge(
      %{
        series: series(),
        season_number: 1,
        episode_count: 30,
        episodes: [],
        native_seasons: MapSet.new([1]),
        mappings: []
      },
      Map.new(attrs)
    )
  end

  # A searched episode numbered as its id, in `Cinder.Catalog.Episodes.state/2`'s terms.
  defp searched(id, state \\ :wanted), do: %{id: id, episode_number: id, state: state}

  # A coordinate mapping as `Cinder.Catalog.MediaProfiles.acquisition_mappings/1` lists it.
  defp coordinate(scheme, code, episode_ids, namespace \\ "operator-group") do
    %{
      identity: %{source: "tmdb", scheme: scheme, namespace: namespace, canonical_value: code},
      precedence: :inferred,
      episode_ids: episode_ids,
      evidence: nil
    }
  end

  # `series/1`'s indexer answers, by season.
  defp stub_seasons(by_season), do: stub_search_tv(123, "The Office", by_season)

  describe "judge_season/3" do
    # The native S02E02 outranks the inferred scene S02E02, so a bare "S02" may be the native
    # season's pack: the panel refuses it and the sweep must not take it for E29 either.
    test "drops a bridged pack holding a coordinate that resolves elsewhere; the sweep skips it" do
      pack = raw_tv("The.Office.S02.1080p.WEB-DL-GRP", download_url: "pack")
      single = raw_tv("The.Office.S02E01.1080p.WEB-DL-GRP", download_url: "single")
      stub_seasons(%{2 => [pack, single]})

      native_s02e02 = %{
        identity: %{
          source: "cinder",
          scheme: "standard",
          namespace: "canonical",
          canonical_value: "S02E02"
        },
        precedence: :manual,
        episode_ids: [202],
        evidence: %{"kind" => "canonical_standard"}
      }

      context =
        season_context(
          episodes: [searched(29), searched(30)],
          mappings: [
            coordinate("scene", "S02E01", [29]),
            coordinate("scene", "S02E02", [30]),
            native_s02e02
          ]
        )

      assert {:ok, judged} = Acquisition.judge_season(context, [29, 30], [])
      assert [%Release{download_url: "single"}] = judged.kept

      assert %{
               dropped_at: :mapping,
               verdict: {:rejected, :conflicting_standard_numbering}
             } = Enum.find(judged.rows, &(&1.release.download_url == "pack"))

      assert {:ok, [{%Release{download_url: "single"}, [29]}]} = ReleaseJudge.pick(judged)
    end

    # A pack covering no still-wanted episode (an upgrade from the panel) is banded by what it
    # carries (`Scorer.verdict/2`): its frozen ids count only the searched episodes, so the band
    # counts the unsearched ones of its scene season too, as the season band does (#1117).
    test "a scene pack covering no wanted episode is banded by every episode its season holds" do
      # Scene S02E01 to S02E12 are native 13 to 24. Native 19 to 24 are imported; 13 to 18 are
      # unmonitored and missing, so the season's search skips them.
      mappings =
        Enum.flat_map(13..24, fn n ->
          [
            canonical(Episode.code(1, n), n),
            coordinate("scene", Episode.code(2, n - 12), [n])
          ]
        end)

      context =
        season_context(
          episode_count: 24,
          episodes: Enum.map(19..24, &searched(&1, :available)),
          mappings: mappings
        )

      for {size, verdict} <- [{10 * @gb, :ok}, {15 * @gb, {:rejected, :out_of_band}}] do
        stub_seasons(%{
          1 => [],
          2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: size, download_url: "pack")]
        })

        assert {:ok, judged} =
                 Acquisition.judge_season(
                   context,
                   Acquisition.searchable_numbers(context),
                   max_size: 1 * @gb
                 )

        assert [%{verdict: ^verdict}] = judged.rows
      end
    end
  end

  # A coordinate mapping the operator vetted: a season offset (`:curated`) or a fold (`:manual`).
  defp vetted(scheme, code, episode_ids, precedence),
    do: %{coordinate(scheme, code, episode_ids) | precedence: precedence}

  # The canonical standard mapping `acquisition_mappings/1` lists for every episode of the series.
  defp canonical(code, episode_id) do
    %{
      identity: %{
        source: "cinder",
        scheme: "standard",
        namespace: "canonical",
        canonical_value: code
      },
      precedence: :manual,
      episode_ids: [episode_id],
      evidence: %{"kind" => "canonical_standard"}
    }
  end

  # #987: a saved season offset (`from: 2`, `delta: +1`) gives native S02E05 (id 205) the curated
  # scene code S03E05, so "S02E05" no longer names native S02E05: season 2's search never reads a
  # release naming it as that episode. A per-episode `:manual` mapping keeps the native
  # reading. Season 3 wants an episode unless a test says otherwise, so the
  # bridge never searches it (#837).
  describe "judge_season/3 and a season offset that gives an episode another season's code (#987)" do
    defp offset_season_two(mappings, native_seasons \\ [1, 2, 3]) do
      season_context(
        season_number: 2,
        episode_count: 10,
        native_seasons: MapSet.new(native_seasons),
        episodes: [%{id: 205, episode_number: 5, state: :wanted}],
        mappings:
          [canonical("S02E05", 205), canonical("S02E07", 207), canonical("S03E05", 305)] ++
            mappings
      )
    end

    # As #924 keeps a vetted mapping naming only a code's native episode: a fold of a file named
    # "S02E05" into native S02E05 keeps that code under the offset.
    for scheme <- ["scene", "aired"] do
      test "a manual #{scheme} mapping naming S02E05 for native S02E05 keeps the native release" do
        stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})

        context =
          offset_season_two([
            offset("S03E05", [205]),
            vetted(unquote(scheme), "S02E05", [205], :manual)
          ])

        assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
        assert [%Release{resolution_evidence: nil}] = judged.kept
        assert {:ok, [{%Release{season: 2, episodes: [5]}, [5]}]} = ReleaseJudge.pick(judged)
      end
    end
  end

  # A curated scene mapping as the season offset panel saves it
  # (`Cinder.Catalog.SceneNumbering.save_scene_offset_coordinates/3`).
  defp offset(code, episode_ids) do
    %{
      vetted("scene", code, episode_ids, :curated)
      | identity: %{source: "offset", scheme: "scene", namespace: "offset", canonical_value: code}
    }
  end

  describe "judge_season/3's alternate seasons" do
    # Episode `id` is scene `S0<season>E01`.
    defp bridged(pairs) do
      Enum.map(pairs, fn {id, season} -> coordinate("scene", "S0#{season}E01", [id]) end)
    end

    test "searches the seasons reaching a wanted episode, never those reaching only imported ones" do
      stub_seasons(%{})

      context =
        season_context(
          episodes: [searched(21, :available), searched(22, :available)] ++ [searched(25)],
          mappings: bridged([{21, 2}, {22, 3}, {25, 6}])
        )

      assert {:ok, _judged} = Acquisition.judge_season(context, [25], [])
      assert searched_seasons() == [1, 6]
    end

    # Native S02 wants an episode, so the sweep searches it on its own: reading "S02E01" as scene
    # S02 too would claim one release for two seasons.
    test "never searches an alternate season that is a native season wanting an episode" do
      stub_seasons(%{})

      context =
        season_context(
          episodes: [searched(29)],
          native_seasons: MapSet.new([1, 2]),
          mappings: bridged([{29, 2}])
        )

      assert {:ok, %ReleaseJudge{opts: opts}} = Acquisition.judge_season(context, [29], [])
      assert opts[:alternate_numbering] == %{}
      assert searched_seasons() == [1]
    end

    test "the cap keeps a season reaching an unparked episode over those reaching parked ones" do
      stub_seasons(%{})

      context =
        season_context(
          episodes: Enum.map(21..24, &searched(&1, :search_parked)) ++ [searched(25)],
          mappings: bridged([{21, 2}, {22, 3}, {23, 4}, {24, 5}, {25, 6}])
        )

      assert {:ok, _judged} = Acquisition.judge_season(context, [25], [])
      assert searched_seasons() == [1, 2, 3, 4, 6]
    end

    test "a season wanting nothing searches the seasons reaching its imported episodes" do
      stub_seasons(%{3 => [raw_tv("The.Office.S03E01.1080p.WEB-DL-GRP")]})

      context =
        season_context(
          episodes: [searched(21, :available), searched(22, :available)],
          mappings: bridged([{21, 2}, {22, 3}])
        )

      assert {:ok, %ReleaseJudge{kept: [%Release{resolved_episode_ids: [22]}]}} =
               Acquisition.judge_season(context, [], [])

      assert searched_seasons() == [1, 2, 3]
    end
  end

  describe "best_upgrade_releases/4" do
    # #924: the upgrade sweep's season list has no bridge, but the series' mappings still keep it
    # from reading natively a release a vetted mapping assigns to another season.
    test "drops a native release a vetted mapping in `mappings:` assigns to another season" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})

      mappings = [
        canonical("S01E33", 133),
        canonical("S02E05", 205),
        vetted("scene", "S02E05", [133], :curated)
      ]

      assert :no_match = Acquisition.best_upgrade_releases(series(), 2, [5], mappings: mappings)

      assert {:ok, [{%Release{episodes: [5]}, [5]}]} =
               Acquisition.best_upgrade_releases(series(), 2, [5])
    end
  end

  # The TV sweep's pick for one season (`Cinder.Download.TvPoller`): `Acquisition.judge_season/3`,
  # then `ReleaseJudge.pick/1`. `opts[:episode_count]` is the season's episode count, which
  # `judge_season/3` passes to the cover as `pack_episode_count`; the rest is the household policy.
  defp pick_season(series, season_number, wanted_numbers, opts \\ []) do
    {episode_count, opts} = Keyword.pop(opts, :episode_count, 30)

    context =
      season_context(series: series, season_number: season_number, episode_count: episode_count)

    with {:ok, judged} <- Acquisition.judge_season(context, wanted_numbers, opts),
         do: ReleaseJudge.pick(judged)
  end

  describe "the TV sweep's season pick" do
    # #268: 4 of 22 episodes wanted banded a 19.7 GB season pack at 4×4 GB and parked the tail.
    # One `expect` (not two) also pins that the cover's season band re-scores the SAME candidates
    # rather than searching the indexer again.
    test "retries a whole-season pack against the season's episode count when nothing else fits" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 3 ->
        {:ok, [raw_tv("The.Office.S03.1080p.BluRay.x265-GRP", size: 197 * div(@gb, 10))]}
      end)

      assert {:ok, [{%Release{episodes: nil}, [19, 20, 21, 22]}]} =
               pick_season(series(), 3, [19, 20, 21, 22],
                 max_size: 4 * @gb,
                 episode_count: 22
               )
    end

    # The season band is the cover's second pass (ADR 0003), so a pack that only fits it never
    # competes with in-band singles: four 1 GB grabs don't collapse into one 19.7 GB grab on an
    # unattended sweep.
    test "viable singles still win over a fat pack — the widened band never runs" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, 3 ->
        {:ok,
         [
           raw_tv("The.Office.S03.1080p.BluRay.x265-GRP", size: 197 * div(@gb, 10))
           | Enum.map(19..22, fn n ->
               raw_tv("The.Office.S03E#{n}.1080p.WEB-DL-GRP", size: 1 * @gb)
             end)
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(), 3, [19, 20, 21, 22],
                 max_size: 4 * @gb,
                 episode_count: 22
               )

      assert chosen |> Enum.map(fn {_r, cov} -> cov end) |> Enum.sort() ==
               [[19], [20], [21], [22]]
    end

    test "a numeric title is token-anchored: a year in another show's name can't match" do
      # Regression: substring matching let series "24" accept "Other.Show.2024..." —
      # the scorer then matched on season number alone and imported the wrong show.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Other.Show.2024.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match = pick_season(series(tvdb_id: nil, title: "24"), 1, [5])
    end

    test "a tag-prefixed release name still matches a short title (token, not prefix, anchor)" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("[TGx] 24.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [5]}, [5]}]} =
               pick_season(series(tvdb_id: nil, title: "24"), 1, [5])
    end

    test "a title embedded inside another token is rejected ('Dark' vs 'Darkwing.Duck')" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Darkwing.Duck.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match = pick_season(series(tvdb_id: nil, title: "Dark"), 1, [5])
    end

    test "a title that folds to nothing (non-Latin) fails closed instead of matching everything" do
      # "Дом" tokenizes to [] — matching would accept EVERY same-season release. Those series
      # need the tvdb_id-scoped path (which skips the guard).
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Random.Show.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match = pick_season(series(tvdb_id: nil, title: "Дом"), 1, [5])
    end

    test "a non-decomposable letter is transliterated, not stripped mid-token ('Æon Flux')" do
      # æ has no NFD decomposition; stripping it would leave the unmatchable needle "onflux".
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Aeon.Flux.S01E01.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(series(tvdb_id: nil, title: "Æon Flux"), 1, [1])
    end

    test ":no_match when nothing survives; indexer error passes through" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _, _, _ -> {:ok, []} end)
      assert :no_match = pick_season(series(), 1, [1])

      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _, _, _ -> {:error, :timeout} end)
      assert {:error, :timeout} = pick_season(series(), 1, [1])
    end
  end

  describe "title_guard/2" do
    test "on a free-text-only result the series' reported TVDB id waives the year, not the name" do
      # The title check drops "The.Office.2021" under 2005, since a year after the title is a
      # release tag only within one of the series year. A year after the episode code passes it,
      # so only the final `reject_year_conflicts/2` pass drops that row. A word or a quality tag
      # between the title and the episode code fails the title check too.
      cases = [
        {2005, "The.Office.S01E01.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.S01E01.1080p.WEB-DL-GRP", nil},
        {2005, "The.Office.S01.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.2005.S01E01.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.2021.S01E01.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.S01E01.2021.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.US.S01E01.1080p.WEB-DL-GRP", 123},
        {2005, "The.Office.1080p.S01E01.WEB-DL-GRP", 123},
        {2005, "The.Office.S01E01.1080p.WEB-DL-GRP", 999},
        {nil, "The.Office.S01E01.1080p.WEB-DL-GRP", 123},
        {nil, "The.Office.2021.S01E01.1080p.WEB-DL-GRP", 123},
        {nil, "The.Office.US.S01E01.1080p.WEB-DL-GRP", 123},
        {nil, "The.Office.S01E01.1080p.WEB-DL-GRP", 999}
      ]

      kept =
        Enum.filter(cases, fn {year, name, tvdb_id} ->
          release = Release.new(raw_tv(name, tvdb_id: tvdb_id, query_origins: [:free_text]))
          Acquisition.title_guard([release], {:series, series(year: year), 1, [1]}) != []
        end)

      assert kept == [
               {2005, "The.Office.S01E01.1080p.WEB-DL-GRP", 123},
               {2005, "The.Office.S01.1080p.WEB-DL-GRP", 123},
               {2005, "The.Office.2005.S01E01.1080p.WEB-DL-GRP", 123},
               {nil, "The.Office.S01E01.1080p.WEB-DL-GRP", 123}
             ]
    end

    test "an IMDb-scoped movie title matches whole tokens, not a word's prefix" do
      releases =
        Enum.map(
          ["Upgrade.2018.1080p.BluRay.x264-GRP", "Up.2009.1080p.BluRay.x264-GRP"],
          &Release.new(raw(title: &1))
        )

      assert [%Release{title: "Up.2009.1080p.BluRay.x264-GRP"}] =
               Acquisition.title_guard(releases, {:imdb, movie_context(title: "Up", year: 2009)})
    end

    # Every release carries a year, so a year-shaped title matched anywhere would admit any film
    # from that year. The title has to lead the name (after an optional `[tag]`).
    test "an IMDb-scoped movie with an all-digit title needs it to lead the name" do
      kept = ["2012.2009.720p.WEB-DL-GRP", "[TGx] 2012 (2009) 1080p BluRay"]

      releases =
        Enum.map(["Avatar.2012.1080p.BluRay.x264-GRP" | kept], &Release.new(raw(title: &1)))

      assert releases
             |> Acquisition.title_guard({:imdb, movie_context(title: "2012", year: 2009)})
             |> Enum.map(& &1.title) == kept
    end
  end
end
