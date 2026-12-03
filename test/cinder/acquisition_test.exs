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

  test "anime movie preference recognizes a leading bracketed group" do
    release =
      Release.new(%{
        title: "[Trusted] Your Name (2016) [1080p]",
        size: 8 * @gb,
        download_url: "preferred"
      })

    assert {:ok, %Release{group: "Trusted"}} =
             Anime.select_movie([release],
               anime_policy: anime_policy(preferred_groups: ["trusted"])
             )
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

  test "best_release/3 composes indexer search, parse, and scoring" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1375666", _query, _opts ->
      {:ok,
       [
         raw(title: "Movie.2020.720p.BluRay.x264-GOOD", size: 4 * @gb),
         raw(title: "Movie.2020.1080p.BluRay.x264-BEST", size: 9 * @gb)
       ]}
    end)

    assert {:ok, %Release{group: "BEST", resolution: "1080p"}} =
             Acquisition.best_release("tt1375666", movie_context(), max_size: 20 * @gb)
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

  test "best_release/3 passes an indexer error straight through" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _query, _opts ->
      {:error, :timeout}
    end)

    assert {:error, :timeout} = Acquisition.best_release("tt1375666", movie_context())
  end

  test "best_release/3 excludes releases whose protocol has no configured client" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _query, _opts ->
      {:ok,
       [
         raw(title: "Movie.2020.1080p.WEB-DL-USE", protocol: :usenet, size: 9 * @gb),
         raw(title: "Movie.2020.720p.BluRay.x264-TOR", protocol: :torrent, size: 4 * @gb)
       ]}
    end)

    # Only torrent clients available: the 1080p Usenet release is filtered out
    # before scoring, so the 720p torrent wins despite the lower resolution.
    assert {:ok, %Release{resolution: "720p", protocol: :torrent}} =
             Acquisition.best_release("tt1", movie_context(),
               protocols: [:torrent],
               max_size: 20 * @gb
             )
  end

  test "best_release/3 with no :protocols opt keeps every protocol" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn _, _query, _opts ->
      {:ok, [raw(title: "Movie.2020.1080p.WEB-DL-USE", protocol: :usenet, size: 9 * @gb)]}
    end)

    assert {:ok, %Release{protocol: :usenet}} =
             Acquisition.best_release("tt1", movie_context(), max_size: 20 * @gb)
  end

  test "best_release filters by language: french pick keeps a FRENCH release" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Movie.2020.1080p.BluRay.x264-EN", size: 8 * @gb),
         raw(title: "Movie.2020.FRENCH.1080p.BluRay.x264-FR", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{group: "FR", language: "FRENCH"}} =
             Acquisition.best_release("tt1", movie_context(),
               max_size: 20 * @gb,
               preferred_language: "french",
               original_language: "en"
             )
  end

  test "best_release: a french 480p is rejected, not grabbed, when 1080p was asked for" do
    # The reported bug: a French pick where the only in-band French release is 480p (the higher-res
    # French one is absent/too big) used to grab the 480p. With the resolution allow-list it parks.
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Movie.2020.FRENCH.480p.WEB-DL-FR", size: 2 * @gb),
         raw(title: "Movie.2020.1080p.BluRay.x264-EN", size: 8 * @gb)
       ]}
    end)

    assert :no_match =
             Acquisition.best_release("tt1", movie_context(),
               max_size: 20 * @gb,
               preferred_language: "french",
               original_language: "en",
               preferred_resolutions: ["1080p", "720p"]
             )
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

  test "best_release with original pick on an English title accepts untagged, rejects a FRENCH tag" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Movie.2020.FRENCH.1080p.BluRay.x264-FR", size: 8 * @gb),
         raw(title: "Movie.2020.1080p.BluRay.x264-EN", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{group: "EN"}} =
             Acquisition.best_release("tt1", movie_context(),
               max_size: 20 * @gb,
               preferred_language: "original",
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

  test "best_release with original pick falls back when a title-word collision tags every release" do
    # The parser tags `language` from the whole release name, so "The Italian Job" is tagged
    # ITALIAN. Under the soft default (original/en), nothing satisfies — but rather than parking,
    # best_release falls back to scoring the unfiltered candidates so the title isn't stranded.
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "The.Italian.Job.2003.720p.BluRay.x264-GRP", size: 6 * @gb),
         raw(title: "The.Italian.Job.2003.1080p.BluRay.x264-GRP", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{language: "ITALIAN", resolution: "1080p"}} =
             Acquisition.best_release("tt1", movie_context(title: "The Italian Job"),
               max_size: 20 * @gb,
               preferred_language: "original",
               original_language: "en"
             )
  end

  test "best_release with an explicit language pick still parks on a title-word collision (strict)" do
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "The.Italian.Job.2003.720p.BluRay.x264-GRP", size: 6 * @gb),
         raw(title: "The.Italian.Job.2003.1080p.BluRay.x264-GRP", size: 8 * @gb)
       ]}
    end)

    assert :no_language_match =
             Acquisition.best_release("tt1", movie_context(title: "The Italian Job"),
               max_size: 20 * @gb,
               preferred_language: "french",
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

  test "best_release: a non-English title grabs an untagged release when no tagged one fits" do
    # Issue #191 ("Guru", original_language fr): French scene groups publish original-audio
    # releases with a bare name. The tagged alternatives here are out of band (a 19 GB BluRay),
    # so a strict untagged=English read left the movie at :no_match with a perfect candidate on
    # the indexer.
    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      {:ok,
       [
         raw(title: "Guru.2025.FRENCH.1080p.BluRay.x264-GRP", size: 19 * @gb),
         raw(title: "Guru.2025.1080p.WEB.H.264-FW", size: 8 * @gb)
       ]}
    end)

    assert {:ok, %Release{group: "FW"}} =
             Acquisition.best_release("tt1", movie_context(title: "Guru"),
               max_size: 12 * @gb,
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

  # Reported from a build without this guard (v3.0.1 has none): Spider-Man (2002) grabbed
  # "Spider.2002...", another 2002 film the IMDb search returned. A name that spells only the
  # START of the title ("spider" of "spiderman") is not the title, even with the right year.
  test "best_release/3 rejects a release whose name is only a prefix of the movie's title" do
    context =
      movie_context(
        imdb_id: "tt0145487",
        title: "Spider-Man",
        year: 2002,
        aliases: [%{title: "Spiderman"}, %{title: "Spider-Man: The Motion Picture"}]
      )

    wrong = raw(title: "Spider.2002.1080p.BluRay.x264-HORROR", size: 15 * @gb)
    right = raw(title: "Spiderman.2002.1080p.Bluray.x264-hV", size: 12 * @gb)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt0145487", _query, _opts ->
      {:ok, [wrong, right]}
    end)

    expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt0145487", _query, _opts ->
      {:ok, [wrong]}
    end)

    assert {:ok, %Release{group: "hV"}} =
             Acquisition.best_release("tt0145487", context, max_size: 20 * @gb)

    assert :no_match = Acquisition.best_release("tt0145487", context, max_size: 20 * @gb)
  end

  describe "judge_movie/3" do
    test "judges every release, acceptable first" do
      Cinder.Acquisition.IndexerMock
      |> expect(:search_movie, fn "tt1", _query, _opts ->
        {:ok,
         [
           %{
             title: "Movie Good 1080p",
             size: 5_000_000_000,
             seeders: 9,
             download_url: "u",
             protocol: :torrent
           },
           %{
             title: "Movie Huge 1080p",
             size: 90_000_000_000,
             seeders: 9,
             download_url: "u",
             protocol: :torrent
           }
         ]}
      end)

      assert [{first, v1}, {_second, v2}] =
               "tt1"
               |> Acquisition.judge_movie(movie_context(),
                 protocols: [:torrent],
                 preferred_resolutions: ["1080p"],
                 max_size: 10_000_000_000
               )
               |> verdicts()

      assert v1 == :ok
      assert first.title == "Movie Good 1080p"
      assert v2 == {:rejected, :out_of_band}
    end

    test "flags a release on an unconfigured protocol" do
      Cinder.Acquisition.IndexerMock
      |> expect(:search_movie, fn _, _query, _opts ->
        {:ok, [%{title: "U", size: 1_000_000_000, protocol: :usenet, download_url: "u"}]}
      end)

      assert [{_r, {:rejected, :wrong_protocol}}] =
               "tt1"
               |> Acquisition.judge_movie(movie_context(), protocols: [:torrent])
               |> verdicts()
    end

    test "passes through an indexer error" do
      Cinder.Acquisition.IndexerMock
      |> expect(:search_movie, fn _, _query, _opts -> {:error, :down} end)

      assert Acquisition.judge_movie("tt1", movie_context(), []) == {:error, :down}
    end

    # "Find a better match" on Spider-Man (2002) would list another film the `{ImdbId:...}` search
    # returned ("Spider.2002...") as an ordinary acceptable row, ranked first as the bigger file.
    # The row stays grabbable (the panel is the override surface), but it must say automatic
    # selection would never pick it, and rank after real rows.
    test "flags a result spelling none of the movie's titles and ranks it after acceptable rows" do
      context = movie_context(imdb_id: "tt0145487", title: "Spider-Man", year: 2002)
      wrong = raw(title: "Spider.2002.1080p.BluRay.x264-GRP", size: 9 * @gb)
      right = raw(title: "Spiderman.2002.1080p.BluRay.x264-GRP", size: 6 * @gb)

      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt0145487", _query, _opts ->
        {:ok, [wrong, right]}
      end)

      assert [
               {%Release{title: "Spiderman.2002" <> _}, :ok},
               {%Release{title: "Spider.2002" <> _}, {:rejected, :title_mismatch}}
             ] =
               "tt0145487"
               |> Acquisition.judge_movie(context, max_size: 20 * @gb)
               |> verdicts()
    end

    # The sweep can fetch an IMDb id the context doesn't carry yet (`Download.ensure_imdb_id/1`):
    # the guard follows the id that was searched.
    test "searches by the id it is given, whatever the context says" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt9", _query, _opts ->
        {:ok, [raw([])]}
      end)

      assert {:ok, %ReleaseJudge{guard: {:imdb, _context}}} =
               Acquisition.judge_movie("tt9", movie_context(imdb_id: nil), [])
    end

    test "a blank id takes the Title.Year search" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn "Movie 2020", [] ->
        {:ok, [raw([])]}
      end)

      assert {:ok, %ReleaseJudge{guard: {:title_year, "Movie", 2020}}} =
               Acquisition.judge_movie("", movie_context(), [])
    end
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

    test "a nil year sends the title alone" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1160419", "Dune", [] ->
        {:ok, []}
      end)

      assert {:ok, %ReleaseJudge{}} = Acquisition.judge_movie("tt1160419", dune(year: nil), [])
    end

    test "the indexer_source opt names the module that gets the call" do
      expect(Cinder.Acquisition.PassedIndexerMock, :search_movie, fn "tt1160419",
                                                                     "Dune 2021",
                                                                     [] ->
        {:ok, []}
      end)

      assert {:ok, %ReleaseJudge{}} =
               Acquisition.judge_movie("tt1160419", dune(),
                 indexer_source: Cinder.Acquisition.PassedIndexerMock
               )
    end

    test "a text-only row faces Title.Year and drops with no title_mismatch verdict; others the IMDb guard" do
      rows = [
        raw(
          title: "Dune.Part.Two.2024.1080p.WEB-DL-GRP",
          download_url: "p2",
          query_origins: [:free_text]
        ),
        raw(
          title: "Dune.German.2021.1080p.WEB-DL-GER",
          download_url: "de",
          query_origins: [:free_text]
        ),
        # Another film of the same title: the year half of the Title.Year rule drops it.
        raw(
          title: "Dune.1984.1080p.BluRay.x264-OLD",
          download_url: "1984",
          query_origins: [:free_text]
        ),
        raw(
          title: "Dune.2021.1080p.WEB-DL-TXT",
          download_url: "txt",
          query_origins: [:free_text]
        ),
        raw(
          title: "Dune.2021.1080p.BluRay.x264-GRP",
          download_url: "id",
          query_origins: [:id_scoped]
        ),
        raw(title: "Dune.Part.Two.2024.720p.WEB-DL-NIL", download_url: "nil", query_origins: nil),
        raw(
          title: "Dune.Part.Two.2024.720p.WEB-DL-EMPTY",
          download_url: "empty",
          query_origins: []
        ),
        raw(
          title: "Dune.Part.Two.2024.720p.WEB-DL-BOTH",
          download_url: "both",
          query_origins: [:id_scoped, :free_text]
        )
      ]

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts -> {:ok, rows} end)

      judged = Acquisition.judge_movie("tt1160419", dune(), max_size: 20 * @gb)

      # The verdict a Title.Year drop gets on the no-id path, for the same row.
      title_year_verdict = fn title ->
        rows
        |> Enum.map(&Release.new/1)
        |> ReleaseJudge.judge({:title_year, "Dune", 2021}, max_size: 20 * @gb)
        |> Map.fetch!(:rows)
        |> Enum.find(&(&1.release.title == title))
        |> Map.fetch!(:verdict)
      end

      for title <- [
            "Dune.Part.Two.2024.1080p.WEB-DL-GRP",
            "Dune.German.2021.1080p.WEB-DL-GER",
            "Dune.1984.1080p.BluRay.x264-OLD"
          ] do
        row = judged_row(judged, title)
        assert row.dropped_at == :title_guard, title
        assert row.verdict == title_year_verdict.(title), title
        refute row.verdict == {:rejected, :title_mismatch}, title
      end

      for title <- [
            "Dune.2021.1080p.WEB-DL-TXT",
            "Dune.2021.1080p.BluRay.x264-GRP",
            "Dune.Part.Two.2024.720p.WEB-DL-NIL",
            "Dune.Part.Two.2024.720p.WEB-DL-EMPTY",
            "Dune.Part.Two.2024.720p.WEB-DL-BOTH"
          ] do
        assert judged_row(judged, title).dropped_at == nil, title
      end
    end

    test "a row the IMDb guard drops still reads title_mismatch, whatever its id-scoped origins" do
      for origins <- [nil, [], [:id_scoped], [:id_scoped, :free_text]] do
        stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts ->
          {:ok, [raw(title: "Arrival.2016.1080p.WEB-DL-GRP", query_origins: origins)]}
        end)

        row =
          judged_row(
            Acquisition.judge_movie("tt1160419", dune(), []),
            "Arrival.2016.1080p.WEB-DL-GRP"
          )

        assert {row.dropped_at, row.verdict} == {:title_guard, {:rejected, :title_mismatch}},
               inspect(origins)
      end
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

    # A known effect, recorded in the PR: Nyaa.si maps its anime category under Movies/Other too, so
    # the standard pass now asks it by text, and a `[Group] Title (Year)` name passes Title.Year.
    test "a bracketed anime-style text row passes Title.Year and is picked under the standard profile" do
      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts ->
        {:ok, [raw(title: "[Group] Dune (2021) [1080p]", query_origins: [:free_text])]}
      end)

      assert {:ok, %Release{title: "[Group] Dune (2021) [1080p]"}} =
               Acquisition.best_release("tt1160419", dune(), max_size: 20 * @gb)
    end

    # #1850: with no year, the Title.Year rule anchors on the name's last year, so another film of
    # the same title passed it. The guard drops a yearless movie's text-only rows instead.
    test "a nil year drops a text-only row with an :ok verdict and keeps the other origins' rows" do
      origins = [[:free_text], [:id_scoped], [:id_scoped, :free_text], nil, []]

      rows =
        for origin_tags <- origins,
            do:
              raw(
                title: "Dune.1984.1080p.BluRay.x264-OLD",
                download_url: inspect(origin_tags),
                query_origins: origin_tags
              )

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts -> {:ok, rows} end)

      assert {:ok, %ReleaseJudge{rows: judged}} =
               Acquisition.judge_movie("tt1160419", dune(year: nil), max_size: 20 * @gb)

      by_origins =
        Map.new(judged, &{&1.release.download_url, {&1.dropped_at, &1.verdict}})

      assert by_origins == %{
               "[:free_text]" => {:title_guard, :ok},
               "[:id_scoped]" => {nil, :ok},
               "[:id_scoped, :free_text]" => {nil, :ok},
               "nil" => {nil, :ok},
               "[]" => {nil, :ok}
             }
    end

    test "a nil year still drops an id-scoped row that spells no known title, as title_mismatch" do
      for origins <- [nil, [], [:id_scoped], [:id_scoped, :free_text]] do
        stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _id, _query, _opts ->
          {:ok, [raw(title: "Arrival.2016.1080p.WEB-DL-GRP", query_origins: origins)]}
        end)

        row =
          judged_row(
            Acquisition.judge_movie("tt1160419", dune(year: nil), []),
            "Arrival.2016.1080p.WEB-DL-GRP"
          )

        assert {row.dropped_at, row.verdict} == {:title_guard, {:rejected, :title_mismatch}},
               inspect(origins)
      end
    end

    test "a nil year picks no text-only release of another film of the title" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1160419", "Dune", [] ->
        {:ok, [raw(title: "Dune.1984.1080p.BluRay.x264-OLD", query_origins: [:free_text])]}
      end)

      assert Acquisition.best_release("tt1160419", dune(year: nil), max_size: 20 * @gb) ==
               :no_match
    end

    test "a known year still picks a text-only release that passes Title.Year" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1160419", "Dune 2021", [] ->
        {:ok, [raw(title: "Dune.2021.1080p.WEB-DL-TXT", query_origins: [:free_text])]}
      end)

      assert {:ok, %Release{title: "Dune.2021.1080p.WEB-DL-TXT"}} =
               Acquisition.best_release("tt1160419", dune(), max_size: 20 * @gb)
    end
  end

  defp verdicts({:ok, %ReleaseJudge{rows: rows}}), do: Enum.map(rows, &{&1.release, &1.verdict})

  # `best_release/3` with no IMDb id: the free-text Title.Year search.
  defp best_by_title(title, year, opts \\ []),
    do: Acquisition.best_release(nil, movie_context(imdb_id: nil, title: title, year: year), opts)

  # Issue #195 — the free-text fallback for a TMDB title with no IMDb id. Without the id token
  # the title+year guard is the only thing pinning identity, so both halves are load-bearing.
  describe "best_release/3 with no IMDb id" do
    test "queries \"Title Year\" and selects a release the guard accepts" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn "Dune 2021", [] ->
        {:ok, [raw(title: "[TGx] Dune.2021.1080p.BluRay.x264-GRP")]}
      end)

      assert {:ok, %Release{title: "[TGx] Dune.2021.1080p.BluRay.x264-GRP"}} =
               best_by_title("Dune", 2021)
    end

    # The title must be EVERYTHING before the year token — a run-anywhere match takes all three of
    # these, and the biggest one would win the scoring.
    test "rejects a remake, a longer title, and a title the needle only ends" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, [] ->
        {:ok,
         [
           raw(title: "Dune.1984.1080p.BluRay.x264-GRP"),
           raw(title: "Dune.Drifter.2021.1080p.WEB-DL-GRP"),
           raw(title: "Sand.Dune.2021.2160p.BluRay.x265-GRP")
         ]}
      end)

      assert best_by_title("Dune", 2021) == :no_match
    end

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

    # Anchoring on *any* year token would read the 2049 in this release's title as its year and
    # hand the sequel over for plain "Blade Runner".
    test "with no known year, a title ending in a year is not a match for its prefix" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, 2, fn _query, [] ->
        {:ok, [raw(title: "Blade.Runner.2049.2017.1080p.BluRay.x264-GRP")]}
      end)

      assert best_by_title("Blade Runner", nil) == :no_match
      assert {:ok, %Release{}} = best_by_title("Blade Runner 2049", nil)
    end

    test "accepts a title that itself ends in a year" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, [] ->
        {:ok, [raw(title: "Blade.Runner.2049.2017.1080p.BluRay.x264-GRP")]}
      end)

      assert {:ok, %Release{}} = best_by_title("Blade Runner 2049", 2017)
    end

    test "drops a release naming no year at all when the movie's year is known" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, [] ->
        {:ok, [raw(title: "Dune.1080p.BluRay.x264-GRP")]}
      end)

      assert best_by_title("Dune", 2021) == :no_match
    end

    test "passes through an indexer error" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _q, _o -> {:error, :down} end)

      assert best_by_title("Dune", 2021) == {:error, :down}
    end

    # The guard is strict enough to fail closed on real conventions it can't parse (German scene
    # puts the language before the year). Fine for automatic selection — but the manual panel is
    # the operator's override, so it must keep listing them, unflagged: the name does spell "Dune",
    # so a "title doesn't match" verdict would be false.
    test "the panel still lists a release the guard rejects" do
      expect(Cinder.Acquisition.IndexerMock, :search_movie_query, 2, fn _query, [] ->
        {:ok, [raw(title: "Dune.German.2021.AC3.BDRiP.x264-GRP")]}
      end)

      assert :no_match = best_by_title("Dune", 2021, max_size: 20 * @gb)

      context = movie_context(imdb_id: nil, title: "Dune", year: 2021)

      assert {:ok,
              %ReleaseJudge{
                rows: [
                  %{
                    release: %Release{title: "Dune.German.2021.AC3.BDRiP.x264-GRP"},
                    dropped_at: :title_guard,
                    verdict: verdict
                  }
                ]
              }} = Acquisition.judge_movie(nil, context, max_size: 20 * @gb)

      refute verdict == {:rejected, :title_mismatch}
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
    test "searches each bridged season once, drops a duplicate and freezes its episode ids" do
      scene = raw_tv("The.Office.S02E01.1080p.WEB-DL-GRP", download_url: "scene")

      stub_seasons(%{
        1 => [scene],
        2 => [scene],
        3 => [raw_tv("The.Office.S03E01.1080p.WEB-DL-GRP", download_url: "aired")]
      })

      context =
        season_context(
          episodes: [searched(29), searched(30)],
          mappings: [coordinate("scene", "S02E01", [29]), coordinate("aired", "S03E01", [30])]
        )

      assert {:ok, %ReleaseJudge{kept: kept, rows: rows}} =
               Acquisition.judge_season(context, [29, 30], [])

      assert [
               %Release{download_url: "scene", resolved_episode_ids: [29]},
               %Release{download_url: "aired", resolved_episode_ids: [30]}
             ] = Enum.sort_by(kept, & &1.season)

      assert length(rows) == 2
      assert searched_seasons() == [1, 2, 3]
    end

    # A yearless series keeps a free-text result only when it spells the title, but trusts the
    # TVDB-scoped query. The same AKA-titled release answering both queries keeps both origins.
    test "a dropped duplicate's query origins stay with the copy it keeps" do
      aka = "Le.Bureau.S02E01.1080p.WEB-DL-GRP"

      stub_seasons(%{
        1 => [raw_tv(aka, download_url: "aka", query_origins: [:free_text])],
        2 => [raw_tv(aka, download_url: "aka", query_origins: [:id_scoped])]
      })

      context =
        season_context(episodes: [searched(29)], mappings: [coordinate("scene", "S02E01", [29])])

      assert {:ok, %ReleaseJudge{kept: [%Release{query_origins: [:free_text, :id_scoped]}]}} =
               Acquisition.judge_season(context, [29], [])
    end

    # An indexer that predates provenance tags nothing, and the title guard trusts its TVDB-scoped
    # contract. Merging two untagged copies must not turn that into an empty origin list, which the
    # guard reads as untrusted.
    test "a dropped duplicate of an untagged result keeps the copy untagged" do
      aka = raw_tv("Le.Bureau.S02E01.1080p.WEB-DL-GRP", download_url: "aka")
      stub_seasons(%{1 => [aka], 2 => [aka]})

      context =
        season_context(
          series: series(year: 2005),
          episodes: [searched(29)],
          mappings: [coordinate("scene", "S02E01", [29])]
        )

      assert {:ok, %ReleaseJudge{kept: [%Release{query_origins: nil}]}} =
               Acquisition.judge_season(context, [29], [])
    end

    test "the sweep's pick is the set-cover over the bridged numbering" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E01.1080p.WEB-DL-GRP")]})

      context =
        season_context(episodes: [searched(29)], mappings: [coordinate("scene", "S02E01", [29])])

      assert {:ok, judged} = Acquisition.judge_season(context, [29], [])
      assert {:ok, [{%Release{season: 2, episodes: [1]}, [29]}]} = ReleaseJudge.pick(judged)
    end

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

    # The sweep reads the panel's searched episodes, so a coordinate naming an imported episode and
    # a wanted one resolves for both, and the cover claims the wanted one, as it does for a native
    # multi-episode release.
    test "a coordinate naming an imported and a wanted episode is covered for the wanted one" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E01.1080p.WEB-DL-GRP")]})

      context =
        season_context(
          episodes: [searched(28, :available), searched(29)],
          mappings: [coordinate("scene", "S02E01", [28, 29])]
        )

      assert {:ok, judged} = Acquisition.judge_season(context, [29], [])
      assert [%Release{resolved_episode_ids: [28, 29]}] = judged.kept
      assert {:ok, [{%Release{season: 2}, [29]}]} = ReleaseJudge.pick(judged)
    end

    test "drops a bridged coordinate that resolves two ways instead of choosing an episode" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E01.1080p.WEB-DL-GRP")]})

      context =
        season_context(
          episodes: [searched(29), searched(30)],
          mappings: [
            coordinate("scene", "S02E01", [29], "group-a"),
            coordinate("scene", "S02E01", [30], "group-b")
          ]
        )

      assert {:ok, %ReleaseJudge{kept: [], rows: [row]}} =
               Acquisition.judge_season(context, [29, 30], [])

      assert %{
               release: %Release{
                 resolved_episode_ids: nil,
                 resolution_evidence: :conflicting_standard_numbering
               },
               dropped_at: :mapping,
               verdict: {:rejected, :conflicting_standard_numbering}
             } = row
    end

    # The season band sizes a bare scene-season pack by the native episodes the scene season holds
    # (#895). The bridge maps only the searched episodes, so an unmonitored missing one, or one with
    # a grab in flight, is in no coordinate the cover reads. The band still counts it, as
    # `pack_episode_count` counts every row of the native season (#1117).
    test "the season band counts a scene season's unsearched native episodes" do
      # Native S01 holds 24 episodes and scene S02E01 to S02E12 are native 13 to 24. Native 13 to
      # 18 are unmonitored and missing, so the season's search skips them.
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
          episodes: Enum.map(19..24, &searched/1),
          mappings: mappings
        )

      # 10 GB is 0.83 GB per episode of the 12 the pack holds; 15 GB is 1.25, though it fits the
      # native season's 24 × 1 GB.
      for {size, verdict} <- [{10 * @gb, :ok}, {15 * @gb, {:rejected, :out_of_band}}] do
        stub_seasons(%{
          1 => [],
          2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: size, download_url: "pack")]
        })

        assert {:ok, judged} =
                 Acquisition.judge_season(context, Enum.to_list(19..24), max_size: 1 * @gb)

        # The pack still links only the searched episodes.
        assert [%{release: %Release{resolved_episode_ids: ids}, verdict: ^verdict}] = judged.rows
        assert ids == Enum.to_list(19..24)

        if verdict == :ok,
          do: assert({:ok, [{%Release{size: ^size}, ^ids}]} = ReleaseJudge.pick(judged)),
          else: assert(:no_match = ReleaseJudge.pick(judged))
      end
    end

    # A scene season that straddles two native seasons is banded by the part this native season's
    # mappings give it, a proxy as the native count is.
    test "the season band counts only this native season's part of a straddling scene season" do
      # Scene S03E01 to S03E04 are native S01E21 to S01E24, and S03E05 to S03E12 are native S02E01
      # to S02E08.
      mappings =
        Enum.flat_map(21..24, &[canonical(Episode.code(1, &1), &1)]) ++
          Enum.flat_map(1..8, &[canonical(Episode.code(2, &1), 200 + &1)]) ++
          Enum.map(1..12, fn n ->
            coordinate("scene", Episode.code(3, n), [if(n <= 4, do: n + 20, else: 196 + n)])
          end)

      stub_seasons(%{
        1 => [],
        3 => [raw_tv("The.Office.S03.1080p.WEB-DL-GRP", size: 6 * @gb, download_url: "pack")]
      })

      context =
        season_context(
          episode_count: 24,
          episodes: Enum.map(21..24, &searched/1),
          mappings: mappings
        )

      # 6 GB is 0.5 GB per episode of the 12 the pack holds, over 1 GB for the 4 of native S01.
      assert {:ok, judged} =
               Acquisition.judge_season(context, Enum.to_list(21..24), max_size: 1 * @gb)

      assert [%{verdict: {:rejected, :out_of_band}}] = judged.rows
      assert :no_match = ReleaseJudge.pick(judged)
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

    # A scene coordinate shadows an aired one on the same episode (`prefer_scene_mappings/3`), in the
    # season band's count too, so an aired numbering of the season can't widen a scene pack's band.
    test "the season band counts a scene season's episodes, not an aired numbering's" do
      # Scene S01 is native 1 to 12 and scene S02 native 13 to 24, while TVDB's aired numbering
      # calls the whole native season S02.
      mappings =
        Enum.flat_map(1..24, fn n ->
          [
            canonical(Episode.code(1, n), n),
            coordinate("scene", Episode.code(div(n - 1, 12) + 1, rem(n - 1, 12) + 1), [n]),
            coordinate("aired", Episode.code(2, n), [n])
          ]
        end)

      stub_seasons(%{
        1 => [],
        2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: 20 * @gb, download_url: "pack")]
      })

      context =
        season_context(
          episode_count: 24,
          episodes: Enum.map(1..18, &searched(&1, :available)) ++ Enum.map(19..24, &searched/1),
          mappings: mappings
        )

      # 20 GB is 1.67 GB per episode of the 12 scene S02 holds, though it fits aired S02's 24.
      assert {:ok, judged} =
               Acquisition.judge_season(context, Enum.to_list(19..24), max_size: 1 * @gb)

      assert [%{verdict: {:rejected, :out_of_band}}] = judged.rows
      assert :no_match = ReleaseJudge.pick(judged)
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

  # #924: native season 2 wants S02E05 (id 205), while a mapping reads a release's "S02E05" as
  # S01E33 (id 133). Season 2 is native, so the bridge never searches it for season 1. The rule
  # finds a code's native episode by its canonical mapping, so `season_two/2` seeds those of 133,
  # 205 and 207.
  describe "judge_season/3 and a vetted mapping to another season's episode (#924)" do
    defp season_two(mappings, episodes \\ [%{id: 205, episode_number: 5, state: :wanted}]) do
      season_context(
        season_number: 2,
        episode_count: 10,
        native_seasons: MapSet.new([1, 2]),
        episodes: episodes,
        mappings:
          [canonical("S01E33", 133), canonical("S02E05", 205), canonical("S02E07", 207)] ++
            mappings
      )
    end

    defp assert_dropped(judged, download_url) do
      assert judged.kept == []
      assert ReleaseJudge.pick(judged) == :no_match

      assert %{
               release: %Release{resolution_evidence: :conflicting_standard_numbering},
               dropped_at: :mapping,
               verdict: {:rejected, :conflicting_standard_numbering}
             } = Enum.find(judged.rows, &(&1.release.download_url == download_url))
    end

    for {scheme, precedence} <- [{"scene", :curated}, {"scene", :manual}, {"aired", :manual}] do
      test "a #{precedence} #{scheme} mapping drops the native release it assigns elsewhere" do
        stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})

        context =
          season_two([vetted(unquote(scheme), "S02E05", [133], unquote(precedence))])

        assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
        assert_dropped(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")
        assert searched_seasons() == [2]
      end
    end

    test "a whole-season pack holding a code a vetted mapping assigns elsewhere is dropped" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: 10 * @gb)]})
      context = season_two([vetted("scene", "S02E05", [133], :curated)])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert_dropped(judged, "The.Office.S02.1080p.WEB-DL-GRP")
    end

    test "one code a vetted mapping assigns elsewhere drops a multi-episode release whole" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E04E05.1080p.WEB-DL-GRP", size: 4 * @gb)]})

      context =
        season_two(
          [vetted("aired", "S02E05", [133], :manual)],
          [
            %{id: 204, episode_number: 4, state: :wanted},
            %{id: 205, episode_number: 5, state: :wanted}
          ]
        )

      assert {:ok, judged} = Acquisition.judge_season(context, [4, 5], [])
      assert_dropped(judged, "The.Office.S02E04E05.1080p.WEB-DL-GRP")
    end

    # An auto-derived mapping never overrides the native episode (#156); a vetted one naming the
    # native episode itself keeps the native reading too.
    for {label, scheme, precedence, episode_id} <- [
          {"an inferred scene mapping to another season", "scene", :inferred, 133},
          {"an inferred aired mapping to another season", "aired", :inferred, 133},
          {"a vetted scene mapping to the native episode itself", "scene", :curated, 205}
        ] do
      test "#{label} keeps the native release" do
        stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})

        context =
          season_two([
            vetted(unquote(scheme), "S02E05", [unquote(episode_id)], unquote(precedence))
          ])

        assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
        assert [%Release{resolution_evidence: nil}] = judged.kept
        assert {:ok, [{%Release{season: 2, episodes: [5]}, [5]}]} = ReleaseJudge.pick(judged)
      end
    end

    # An episode with no canonical mapping is no code's native episode, so a vetted mapping to it
    # assigns the code elsewhere.
    test "a vetted mapping to an episode with no canonical mapping drops the native release" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
      context = season_two([vetted("aired", "S02E05", [999], :manual)])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert_dropped(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")
    end
  end

  # #986: a vetted mapping to another episode of the same season wins over the native reading
  # too. Native S02E05 (id 205) and S02E07 (id 207) are both wanted, and the mapping reads a
  # release's "S02E05" as S02E07, as a fold of a file named "S02E05" into S02E07 stores it.
  describe "judge_season/3 and a vetted mapping to another episode of the season (#986)" do
    defp both_wanted(mappings) do
      season_two(mappings, [
        %{id: 205, episode_number: 5, state: :wanted},
        %{id: 207, episode_number: 7, state: :wanted}
      ])
    end

    defp dropped_row?(judged, download_url) do
      match?(
        %{
          release: %Release{resolution_evidence: :conflicting_standard_numbering},
          dropped_at: :mapping,
          verdict: {:rejected, :conflicting_standard_numbering}
        },
        Enum.find(judged.rows, &(&1.release.download_url == download_url))
      )
    end

    # The release naming the folded code and the whole-season pack are dropped; the release naming
    # the mapped episode's own code still covers it (#987 decides whether it should).
    for {scheme, precedence} <- [{"scene", :curated}, {"scene", :manual}, {"aired", :manual}] do
      test "a #{precedence} #{scheme} mapping drops the native release it assigns to S02E07" do
        stub_seasons(%{
          2 => [
            raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP"),
            raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: 10 * @gb),
            raw_tv("The.Office.S02E07.1080p.WEB-DL-GRP")
          ]
        })

        context =
          both_wanted([vetted(unquote(scheme), "S02E05", [207], unquote(precedence))])

        assert {:ok, judged} = Acquisition.judge_season(context, [5, 7], [])
        assert dropped_row?(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")
        assert dropped_row?(judged, "The.Office.S02.1080p.WEB-DL-GRP")

        assert [%Release{episodes: [7], resolution_evidence: nil}] = judged.kept
        assert {:ok, [{%Release{season: 2, episodes: [7]}, [7]}]} = ReleaseJudge.pick(judged)
      end
    end

    for scheme <- ["scene", "aired"] do
      test "an inferred #{scheme} mapping to S02E07 keeps the native release" do
        stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
        context = both_wanted([vetted(unquote(scheme), "S02E05", [207], :inferred)])

        assert {:ok, judged} = Acquisition.judge_season(context, [5, 7], [])
        assert [%Release{resolution_evidence: nil}] = judged.kept
        assert {:ok, [{%Release{season: 2, episodes: [5]}, [5]}]} = ReleaseJudge.pick(judged)
      end
    end

    # Only a vetted mapping naming the code's native episode alone keeps the native reading: one
    # that also names another episode assigns the code elsewhere.
    test "a vetted mapping naming the native episode and S02E07 drops the native release" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
      context = both_wanted([vetted("scene", "S02E05", [205, 207], :curated)])

      assert {:ok, judged} = Acquisition.judge_season(context, [5, 7], [])
      assert_dropped(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")
    end

    # A code with no native episode of its own (a file named "S02E30" folded into S02E07) assigns
    # every episode it names elsewhere, and a whole-season pack holds every vetted code of the
    # season.
    test "a whole-season pack holding a vetted code with no native episode is dropped" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: 10 * @gb)]})
      context = both_wanted([vetted("aired", "S02E30", [207], :manual)])

      assert {:ok, judged} = Acquisition.judge_season(context, [5, 7], [])
      assert_dropped(judged, "The.Office.S02.1080p.WEB-DL-GRP")
    end
  end

  # #987: a saved season offset (`from: 2`, `delta: +1`) gives native S02E05 (id 205) the curated
  # scene code S03E05, so "S02E05" no longer names native S02E05: season 2's search never reads a
  # release naming it as that episode. A per-episode `:manual` mapping, or an `:inferred` one,
  # keeps the native reading. Season 3 wants an episode unless a test says otherwise, so the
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

    test "a curated scene code in season 3 drops the release naming the native code" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
      context = offset_season_two([offset("S03E05", [205])])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert_dropped(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")
      assert searched_seasons() == [2]
    end

    test "a curated scene code in season 3 drops the whole-season pack" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02.1080p.WEB-DL-GRP", size: 10 * @gb)]})
      context = offset_season_two([offset("S03E05", [205])])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert_dropped(judged, "The.Office.S02.1080p.WEB-DL-GRP")
    end

    # Season 3 wants nothing, so the bridge searches it: the release naming the curated code
    # covers native S02E05, the one naming the native code is dropped.
    test "the bridged release naming the curated code still covers native S02E05" do
      stub_seasons(%{
        2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")],
        3 => [raw_tv("The.Office.S03E05.1080p.WEB-DL-GRP")]
      })

      context = offset_season_two([offset("S03E05", [205])], [1, 2])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert searched_seasons() == [2, 3]
      assert dropped_row?(judged, "The.Office.S02E05.1080p.WEB-DL-GRP")

      assert {:ok, [{%Release{season: 3, episodes: [5], resolved_episode_ids: [205]}, [5]}]} =
               ReleaseJudge.pick(judged)
    end

    for {label, scheme, precedence} <- [
          {"a manual scene", "scene", :manual},
          {"a manual aired", "aired", :manual},
          {"an inferred scene", "scene", :inferred},
          {"an inferred aired", "aired", :inferred}
        ] do
      test "#{label} code in season 3 keeps the native release" do
        stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})

        context =
          offset_season_two([vetted(unquote(scheme), "S03E05", [205], unquote(precedence))])

        assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
        assert [%Release{resolution_evidence: nil}] = judged.kept
        assert {:ok, [{%Release{season: 2, episodes: [5]}, [5]}]} = ReleaseJudge.pick(judged)
      end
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

    # A curated code in the episode's own season retires nothing: it drops the release naming
    # "S02E07" (#986), and "S02E05" still covers native S02E05.
    test "a curated scene code in the episode's own season keeps the native release" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
      context = offset_season_two([offset("S02E07", [205])])

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert [%Release{resolution_evidence: nil}] = judged.kept
      assert {:ok, [{%Release{season: 2, episodes: [5]}, [5]}]} = ReleaseJudge.pick(judged)
    end

    # The bridge reads a retired code through the vetted mappings left, or not at all: an offset
    # (`from: 3`) gives native S03E05 (id 305) the curated code S04E05, so a fold's manual aired
    # S03E05 for native S02E05 resolves to S02E05 instead of tying with S03E05's native code, while
    # an inferred one names no episode and the release stays dropped as a conflict.
    test "a bridged code whose native episode the offset moved resolves through a vetted mapping" do
      stub_seasons(%{3 => [raw_tv("The.Office.S03E05.1080p.WEB-DL-GRP")]})

      context =
        offset_season_two(
          [vetted("aired", "S03E05", [205], :manual), offset("S04E05", [305])],
          [1, 2]
        )

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert searched_seasons() == [2, 3]

      assert {:ok, [{%Release{season: 3, episodes: [5], resolved_episode_ids: [205]}, [5]}]} =
               ReleaseJudge.pick(judged)
    end

    test "a bridged code whose native episode the offset moved names no episode through an inferred mapping" do
      stub_seasons(%{3 => [raw_tv("The.Office.S03E05.1080p.WEB-DL-GRP")]})

      context =
        offset_season_two(
          [coordinate("aired", "S03E05", [205]), offset("S04E05", [305])],
          [1, 2]
        )

      assert {:ok, judged} = Acquisition.judge_season(context, [5], [])
      assert searched_seasons() == [2, 3]
      assert_dropped(judged, "The.Office.S03E05.1080p.WEB-DL-GRP")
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

    test "a native season takes no slot of the cap" do
      stub_seasons(%{})

      context =
        season_context(
          episodes: Enum.map(21..25, &searched/1),
          mappings: bridged([{21, 1}, {22, 2}, {23, 3}, {24, 4}, {25, 5}])
        )

      assert {:ok, _judged} = Acquisition.judge_season(context, Enum.to_list(21..25), [])
      assert searched_seasons() == [1, 2, 3, 4, 5]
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

    # #987: a saved season offset gives native S02E05 the curated code S03E05, so the upgrade
    # sweep no longer reads "S02E05" as native S02E05 either.
    test "drops a native release whose episode a curated mapping in `mappings:` moves to season 3" do
      stub_seasons(%{2 => [raw_tv("The.Office.S02E05.1080p.WEB-DL-GRP")]})
      mappings = [canonical("S02E05", 205), offset("S03E05", [205])]

      assert :no_match = Acquisition.best_upgrade_releases(series(), 2, [5], mappings: mappings)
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
    test "composes search_tv, parse, title-match, and set-cover scoring (release ⇒ coverage)" do
      # Patterns confirm the series' tvdb_id, title, and season number are passed through. The
      # other series' free-text E03 is the one release the title match alone keeps out of the cover.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
        {:ok,
         [
           raw_tv("The.Office.US.S01E01.1080p.WEB-DL-GRP"),
           raw_tv("The.Office.US.S01E02.1080p.WEB-DL-GRP"),
           raw_tv("Parks.and.Recreation.S01E03.1080p.WEB-DL-GRP", query_origins: [:free_text])
         ]}
      end)

      assert {:ok, chosen} = pick_season(series(), 1, [1, 2, 3])
      assert chosen |> Enum.map(fn {_r, cov} -> cov end) |> Enum.sort() == [[1], [2]]
    end

    test "the cover takes confirmed-FRENCH singles over an untagged pack the season keeps" do
      # Since #882 the season's language stage keeps the untagged pack under a soft "original"
      # pick, so the cover's language rank alone takes the FRENCH singles (ADR 0003).
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok,
         [
           raw_tv("The.Office.S01.1080p.WEB-DL.x264-FW"),
           raw_tv("The.Office.S01E01.FRENCH.1080p.WEB-DL-GRP"),
           raw_tv("The.Office.S01E02.FRENCH.1080p.WEB-DL-GRP")
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(), 1, [1, 2],
                 preferred_language: "original",
                 original_language: "fr"
               )

      assert chosen |> Enum.map(fn {r, _cov} -> r.language end) == ["FRENCH", "FRENCH"]
    end

    # #882: the season keeps the untagged pack, and the cover fills the episode the FRENCH single
    # leaves with it instead of leaving E02 waiting for a FRENCH release.
    test "a season's cover fills the episode the FRENCH single leaves with the untagged pack" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok,
         [
           raw_tv("The.Office.S01.1080p.WEB-DL.x264-FW"),
           raw_tv("The.Office.S01E01.FRENCH.1080p.WEB-DL-GRP")
         ]}
      end)

      assert {:ok, [{%Release{language: "FRENCH"}, [1]}, {%Release{language: nil}, [2]}]} =
               pick_season(series(), 1, [1, 2],
                 preferred_language: "original",
                 original_language: "fr"
               )
    end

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

    # Singles cover part of the want: the season band does not run in this search, so the pack
    # waits for a search where nothing else fits instead of riding along with the singles.
    test "singles for part of the want do not pull in a pack that only fits the season band" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, 3 ->
        {:ok,
         [
           raw_tv("The.Office.S03.1080p.BluRay.x265-GRP", size: 197 * div(@gb, 10)),
           raw_tv("The.Office.S03E19.1080p.WEB-DL-GRP", size: 1 * @gb),
           raw_tv("The.Office.S03E20.1080p.WEB-DL-GRP", size: 1 * @gb)
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(), 3, [19, 20, 21, 22],
                 max_size: 4 * @gb,
                 episode_count: 22
               )

      assert chosen |> Enum.map(fn {_r, cov} -> cov end) |> Enum.sort() == [[19], [20]]
    end

    test "rejects a same-season release of a different series on the free-text path" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Parks.and.Recreation.S01E01.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match = pick_season(series(tvdb_id: nil), 1, [1])
    end

    test "rejects a spinoff that carries the wanted series title as an inner token run" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok,
         [
           raw_tv(
             "Magia.Record.Puella.Magi.Madoka.Magica.Side.Story.S01E02.German.DL.DTS.1080p.BluRay.x265-ABJ",
             query_origins: [:free_text]
           )
         ]}
      end)

      assert :no_match =
               pick_season(
                 series(title: "Puella Magi Madoka Magica"),
                 1,
                 [2]
               )
    end

    test "keeps an AKA-titled release from the TVDB-id half of the union" do
      # TMDB title "Money Heist", release under the original title. The result's explicit
      # TVDB identity proves the AKA belongs to this known-year series.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, _title, _season ->
        {:ok,
         [
           raw_tv("La.Casa.de.Papel.S01E01.1080p.WEB-DL-GRP",
             tvdb_id: 123,
             query_origins: [:id_scoped]
           )
         ]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(series(title: "Money Heist", year: 2017), 1, [1])
    end

    test "rejects a release carrying a conflicting TVDB identity" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
        {:ok,
         [
           raw_tv("The.Office.2005.S01E01.1080p.WEB-DL-GRP",
             tvdb_id: 999,
             query_origins: [:id_scoped]
           )
         ]}
      end)

      assert :no_match =
               pick_season(series(title: "The Office", year: 2005), 1, [1])
    end

    test "the series' reported TVDB id on a free-text-only result no longer excuses its name" do
      name = "Totally.Unrelated.Show.S01E01.1080p.WEB-DL-GRP"

      expect(Cinder.Acquisition.IndexerMock, :search_tv, 2, fn 123, "The Office", 1 ->
        {:ok, [raw_tv(name, tvdb_id: 123, query_origins: [:free_text])]}
      end)

      assert :no_match = pick_season(series(year: 2005), 1, [1])

      context = season_context(series: series(year: 2005))

      assert {:ok, %ReleaseJudge{rows: [%{release: %Release{title: ^name}} = row]}} =
               Acquisition.judge_season(context, [1], [])

      assert row.dropped_at == :title_guard
    end

    test "a link the TVDB-scoped query also returned keeps the reported id's excuse" do
      # One link, two copies: `deduplicate_tv_releases/1` merges their origins, so the kept copy
      # counts as id-scoped whichever copy came first.
      name = "Totally.Unrelated.Show.S01E01.1080p.WEB-DL-GRP"

      for origins <- [[[:free_text], [:id_scoped]], [[:id_scoped], [:free_text]]] do
        expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
          {:ok, Enum.map(origins, &raw_tv(name, tvdb_id: 123, query_origins: &1))}
        end)

        picked = pick_season(series(year: 2005), 1, [1])

        assert match?({:ok, [{%Release{title: ^name}, [1]}]}, picked),
               "origins #{inspect(origins)}: #{inspect(picked)}"
      end
    end

    test "a numeric title is token-anchored: a year in another show's name can't match" do
      # Regression: substring matching let series "24" accept "Other.Show.2024..." —
      # the scorer then matched on season number alone and imported the wrong show.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Other.Show.2024.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match = pick_season(series(tvdb_id: nil, title: "24"), 1, [5])
    end

    test "an all-numeric title still matches its own releases" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("24.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [5]}, [5]}]} =
               pick_season(series(tvdb_id: nil, title: "24"), 1, [5])
    end

    test "a tag-prefixed release name still matches a short title (token, not prefix, anchor)" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("[TGx] 24.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [5]}, [5]}]} =
               pick_season(series(tvdb_id: nil, title: "24"), 1, [5])
    end

    test "rejects an unverified yearless pack for a known-year same-named series" do
      # Exact issue #315 regression: neither the title nor query provenance can distinguish this
      # 2025 reboot pack from Forever (2014), and the result carries no explicit TVDB identity.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 281_535, "Forever", 1 ->
        {:ok,
         [
           raw_tv(
             "FOREVER.S01.1080p.NF.WEB-DL.HIN-Multi.DDP5.1.Atmos.H.264-themoveisboss",
             query_origins: [:id_scoped, :free_text]
           )
         ]}
      end)

      assert :no_match =
               pick_season(
                 series(tvdb_id: 281_535, title: "Forever", year: 2014),
                 1,
                 [1]
               )
    end

    test "a year-conflicting same-name release is rejected even on the id-scoped path" do
      # search_tv/3 unions in a free-text title query (so scraper indexers contribute),
      # which can surface a same-named different show: "Charmed (2018)" packs for the
      # year-1998 series. Without explicit TVDB identity, a matching or ±1 year is required;
      # conflicting and absent years reject.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "Charmed", 1 ->
        {:ok,
         [
           raw_tv("Charmed.2018.S01E01.1080p.WEB-DL-GRP", query_origins: [:id_scoped]),
           raw_tv("Charmed.1998.S01E01.1080p.WEB-DL-GRP", query_origins: [:id_scoped]),
           raw_tv("Charmed.S01E02.1080p.WEB-DL-GRP", query_origins: [:id_scoped]),
           raw_tv("Charmed.1997.S01E03.1080p.WEB-DL-GRP", query_origins: [:id_scoped]),
           raw_tv("Charmed_1998_S01E04_1080p_WEB-DL-GRP", query_origins: [:id_scoped])
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(title: "Charmed", year: 1998), 1, [1, 2, 3, 4])

      assert chosen |> Enum.map(fn {r, _cov} -> r.title end) |> Enum.sort() == [
               "Charmed.1997.S01E03.1080p.WEB-DL-GRP",
               "Charmed.1998.S01E01.1080p.WEB-DL-GRP",
               "Charmed_1998_S01E04_1080p_WEB-DL-GRP"
             ]
    end

    test "a series whose title is itself a year still matches on tvdb identity" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 281_535, "1923", 1 ->
        {:ok,
         [
           raw_tv("1923.S01E01.1080p.WEB-DL-GRP",
             tvdb_id: 281_535,
             query_origins: [:id_scoped]
           )
         ]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(
                 series(tvdb_id: 281_535, title: "1923", year: 2022),
                 1,
                 [1]
               )
    end

    test "a series whose title is itself a year still matches on a genuine premiere year token" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, "1923", 1 ->
        {:ok,
         [
           raw_tv("1923.2022.S01E01.1080p.WEB-DL-GRP", query_origins: [:free_text])
         ]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(
                 series(tvdb_id: nil, title: "1923", year: 2022),
                 1,
                 [1]
               )
    end

    test "a series titled 1923 rejects a second 1923 token as a release tag year" do
      target = %{title: "1923", year: 2022}

      # The episode marker after the title run is valid regardless
      assert Acquisition.names_release?(
               "1923.S01E01.mkv",
               "1923.S01.1080p.WEB-DL-GRP",
               target
             ) == true

      # The series' own year (2022) is valid
      assert Acquisition.names_release?(
               "1923.2022.S01E01.mkv",
               "1923.S01.1080p.WEB-DL-GRP",
               target
             ) == true

      # A second "1923" token is NOT our year (2022), so it must be rejected
      assert Acquisition.names_release?(
               "1923.1923.S01E01.mkv",
               "1923.S01.1080p.WEB-DL-GRP",
               target
             ) == false
    end

    test "a franchise-prefixed release name still matches (series '1883' in 'Yellowstone.1883')" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Yellowstone.1883.S01E01.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(series(tvdb_id: nil, title: "1883"), 1, [1])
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

    test "an '&' in a mostly-non-Latin title can't inflate the needle past the fail-closed guard" do
      # "&"→"and" expansion must count on BOTH sides of the ratio: otherwise "Дом & Сад"
      # folds to the needle "and", which matches half the releases on any indexer.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Law.and.Order.S01E05.1080p.WEB-DL-GRP")]}
      end)

      assert :no_match =
               pick_season(series(tvdb_id: nil, title: "Дом & Сад"), 1, [5])
    end

    test "title-match folds diacritics so an ASCII-ized release still matches" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Pokemon.S01E01.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(series(tvdb_id: nil, title: "Pokémon"), 1, [1])
    end

    test "title-match equates '&' and 'and' so scene names match ampersand titles" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok, [raw_tv("Law.and.Order.S01E01.1080p.WEB-DL-GRP")]}
      end)

      assert {:ok, [{%Release{episodes: [1]}, [1]}]} =
               pick_season(series(tvdb_id: nil, title: "Law & Order"), 1, [1])
    end

    test "drops releases whose protocol has no configured client before scoring" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _tvdb, _title, _season ->
        {:ok,
         [
           raw_tv("The.Office.US.S01E01.1080p.WEB-DL-USE", protocol: :usenet),
           raw_tv("The.Office.US.S01E02.720p.WEB-DL-TOR", protocol: :torrent)
         ]}
      end)

      assert {:ok, [{%Release{protocol: :torrent, episodes: [2]}, [2]}]} =
               pick_season(series(), 1, [1, 2], protocols: [:torrent])
    end

    test ":no_match when nothing survives; indexer error passes through" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _, _, _ -> {:ok, []} end)
      assert :no_match = pick_season(series(), 1, [1])

      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn _, _, _ -> {:error, :timeout} end)
      assert {:error, :timeout} = pick_season(series(), 1, [1])
    end

    test "the season pick filters episodes by language: french pick covers only FRENCH/MULTI episodes" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
        {:ok,
         [
           raw_tv("The.Office.S01E01.FRENCH.1080p.WEB-DL-FR"),
           raw_tv("The.Office.S01E02.1080p.WEB-DL-EN")
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(), 1, [1, 2],
                 preferred_language: "french",
                 original_language: "en"
               )

      # E02 has only an English release -> not covered; E01 (FRENCH) is covered.
      assert chosen |> Enum.flat_map(fn {_r, cov} -> cov end) |> Enum.sort() == [1]
    end

    test "the season pick under original falls back when every episode carries another audio tag" do
      # Same soft-default fallback as the movie path: every episode is tagged ITALIAN, nothing
      # satisfies original/en, so it covers via the unfiltered candidates.
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
        {:ok,
         [
           raw_tv("The.Office.S01E01.ITALIAN.1080p.WEB-DL-GRP"),
           raw_tv("The.Office.S01E02.ITALIAN.1080p.WEB-DL-GRP")
         ]}
      end)

      assert {:ok, chosen} =
               pick_season(series(), 1, [1, 2],
                 preferred_language: "original",
                 original_language: "en"
               )

      assert chosen |> Enum.flat_map(fn {_r, cov} -> cov end) |> Enum.sort() == [1, 2]
    end

    test "the season pick returns :no_match when no episode has a satisfying release" do
      expect(Cinder.Acquisition.IndexerMock, :search_tv, fn 123, "The Office", 1 ->
        {:ok,
         [
           raw_tv("The.Office.S01E01.1080p.WEB-DL-EN"),
           raw_tv("The.Office.S01E02.1080p.WEB-DL-EN")
         ]}
      end)

      assert :no_match =
               pick_season(series(), 1, [1, 2],
                 preferred_language: "french",
                 original_language: "en"
               )
    end
  end

  describe "title_guard/2" do
    test "keeps an id-scoped AKA while dropping a free-text title continued by spinoff words" do
      target = series(title: "Money Heist")

      releases =
        [
          raw_tv("Berlin.Money.Heist.Side.Story.S01E01.1080p.WEB-DL-GRP",
            query_origins: [:free_text]
          ),
          raw_tv("La.Casa.de.Papel.S01E01.1080p.WEB-DL-GRP",
            query_origins: [:id_scoped]
          )
        ]
        |> Enum.map(&Release.new/1)

      assert [%Release{title: "La.Casa.de.Papel.S01E01.1080p.WEB-DL-GRP"}] =
               Acquisition.title_guard(releases, {:series, target, 1, [1]})
    end

    test "the series' reported TVDB id excuses an unrelated name unless the result is free-text only" do
      # `[]` reads as nil does (`Release.free_text_only?/1`), as `tv_title_evidence?/2` reads it
      # for a series with no year.
      name = "Totally.Unrelated.Show.S01E01.1080p.WEB-DL-GRP"

      for year <- [2005, nil] do
        releases =
          for origins <- [[:free_text], [], [:id_scoped], [:id_scoped, :free_text], nil] do
            Release.new(raw_tv(name, tvdb_id: 123, query_origins: origins))
          end

        kept =
          releases
          |> Acquisition.title_guard({:series, series(year: year), 1, [1]})
          |> Enum.map(& &1.query_origins)

        assert {year, kept} == {year, [[], [:id_scoped], [:id_scoped, :free_text], nil]}
      end
    end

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

    test "a title containing a year token still year-verifies against its own decoration year" do
      # "Class of 2009" (2021) carries a year-shaped token as part of the title itself; only
      # the trailing "2021" is the release's actual decoration year, and it matches the series.
      target = series(tvdb_id: nil, title: "Class of 2009", year: 2021)

      releases =
        [raw_tv("Class.of.2009.2021.S01E01.1080p.WEB-DL-GRP", query_origins: [:free_text])]
        |> Enum.map(&Release.new/1)

      assert [%Release{title: "Class.of.2009.2021.S01E01.1080p.WEB-DL-GRP"}] =
               Acquisition.title_guard(releases, {:series, target, 1, [1]})
    end

    test "a bare-numeral title still rejects a genuinely conflicting decoration year" do
      # Series "1923" (2022): the release's own "1923" token is the title, not year evidence,
      # but its "2005" decoration is a real, different vintage and must still conflict.
      target = series(tvdb_id: nil, title: "1923", year: 2022)

      releases =
        [raw_tv("1923.2005.S01E01.1080p.WEB-DL-GRP", query_origins: [:free_text])]
        |> Enum.map(&Release.new/1)

      assert [] = Acquisition.title_guard(releases, {:series, target, 1, [1]})
    end

    test "a series with no TVDB id drops another title under each query origin" do
      # No year, so a guard that read the origins here, as the TVDB-id clause does for a yearless
      # series, would keep the id-scoped and the nil-origin Parks rows.
      target = series(tvdb_id: nil, title: "Forever")

      releases =
        for name <- ~w(Forever Parks.and.Recreation),
            origins <- [nil, [:id_scoped], [:free_text]] do
          Release.new(raw_tv("#{name}.S01E01.1080p.WEB-DL-GRP", query_origins: origins))
        end

      assert releases
             |> Acquisition.title_guard({:series, target, 1, [1]})
             |> Enum.map(&{&1.title, &1.query_origins}) == [
               {"Forever.S01E01.1080p.WEB-DL-GRP", nil},
               {"Forever.S01E01.1080p.WEB-DL-GRP", [:id_scoped]},
               {"Forever.S01E01.1080p.WEB-DL-GRP", [:free_text]}
             ]
    end

    test "a known-year series with no TVDB id keeps a free-text title match with no year" do
      target = series(tvdb_id: nil, title: "Forever", year: 2014)

      releases =
        [raw_tv("Forever.S01E01.1080p.WEB-DL-GRP", query_origins: [:free_text])]
        |> Enum.map(&Release.new/1)

      assert [%Release{title: "Forever.S01E01.1080p.WEB-DL-GRP"}] =
               Acquisition.title_guard(releases, {:series, target, 1, [1]})
    end

    test "a series with no TVDB id drops a year more than one off after the episode code" do
      target = series(tvdb_id: nil, title: "Forever", year: 2014)

      releases =
        for year <- [2015, 2025] do
          Release.new(
            raw_tv("Forever.S01E01.#{year}.1080p.WEB-DL-GRP", query_origins: [:free_text])
          )
        end

      assert [%Release{title: "Forever.S01E01.2015.1080p.WEB-DL-GRP"}] =
               Acquisition.title_guard(releases, {:series, target, 1, [1]})
    end

    test "with a TVDB id, a conflicting year drops a reported-id match and a nil-origin result" do
      # Neither row reaches the year rule of `tv_title_evidence?/2`: one carries the series' own
      # reported TVDB id, the other no query origins. Each row has a control a year off.
      target = series(tvdb_id: 281_535, title: "Forever", year: 2014)

      releases =
        for {name, attrs} <- [
              {"La.Eternidad", tvdb_id: 281_535, query_origins: [:id_scoped]},
              {"Forever", query_origins: nil}
            ],
            year <- [2015, 2025] do
          Release.new(raw_tv("#{name}.#{year}.S01E01.1080p.WEB-DL-GRP", attrs))
        end

      assert releases
             |> Acquisition.title_guard({:series, target, 1, [1]})
             |> Enum.map(& &1.title) == [
               "La.Eternidad.2015.S01E01.1080p.WEB-DL-GRP",
               "Forever.2015.S01E01.1080p.WEB-DL-GRP"
             ]
    end

    test "an IMDb-scoped movie keeps any name spelling a known title and drops another film" do
      context =
        movie_context(
          title: "The Godfather",
          year: 1972,
          localized_titles: ["Le Parrain"],
          aliases: [%{title: "Il Padrino"}]
        )

      # Conventions the strict free-text guard fails closed on stay grabbable on the id path:
      # a tag prefix, language before the year, a site prefix with no year, a localized title
      # and an alias.
      kept = [
        "The.Godfather.1972.1080p.BluRay.x264-GRP",
        "[TGx] The Godfather (1972) 2160p WEB-DL",
        "The.Godfather.German.1972.AC3.BDRiP.x264-GRP",
        "www.site.org - The Godfather 1080p BluRay",
        "Le.Parrain.1972.FRENCH.1080p.BluRay.x264-FR",
        "Il.Padrino.1972.ITALIAN.1080p.BluRay.x264-IT"
      ]

      releases =
        Enum.map(["The.Godmother.1972.1080p.WEB-DL-GRP" | kept], &Release.new(raw(title: &1)))

      assert Enum.map(Acquisition.title_guard(releases, {:imdb, context}), & &1.title) == kept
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

    # #451 class: the guard's `/u` regexes raise on malformed UTF-8. One garbled indexer title
    # must not take the good releases of the same search down with it.
    test "a garbled indexer title is judged, not raised on, by the movie and TV guards" do
      garbled = <<0xFF, 0xFE, "Interstellar.2014", 0xC0, 0xAF>>
      good = Release.new(raw(title: "Inception.2010.1080p.BluRay.x264-GRP"))
      movie = movie_context(title: "Inception", year: 2010)

      assert Acquisition.title_guard([Release.new(raw(title: garbled)), good], {:imdb, movie}) ==
               [good]

      # The scrubbed name still reads "Interstellar.2014", so the TV guard keeps it for that show.
      tv = [Release.new(raw_tv(garbled, query_origins: [:free_text]))]
      target = series(tvdb_id: nil, title: "Interstellar", year: 2014)
      assert Acquisition.title_guard(tv, {:series, target, 1, [1]}) == tv
    end

    # Nothing to compare release names against, so the IMDb scope stays the only evidence rather
    # than every release of the movie being dropped.
    test "an IMDb-scoped movie with no Latin-script title or alias keeps its results" do
      releases = [Release.new(raw(title: "Dom.2011.1080p.WEB-DL-GRP"))]

      assert Acquisition.title_guard(releases, {:imdb, movie_context(title: "Дом", year: 2011)}) ==
               releases
    end
  end
end
