defmodule Cinder.Acquisition.ProwlarrOriginGuardsTest do
  # What each title guard that reads a Prowlarr row's query origin keeps and drops, with the
  # rows coming through `IndexerSource.Prowlarr` itself behind its `Req.Test` stub, so the guard
  # reads the origins Prowlarr tags (#1739). Tagging `search/1`, `search_movie_query/2` and
  # `search_tv_query/2` changed no outcome here: each pin passed before that change and after it.
  # Swapping a callback's tag turns its pin red.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition
  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.Acquisition.ReleaseJudge

  @opts [indexer_source: Prowlarr]

  # Answers each `/api/v1/search` request by its `type` and `categories`: the anime queries send
  # `categories=5070`, while `search_tv/3`'s queries, also `type=tvsearch`, send none. A request
  # the map does not name gets a 500, which fails the search it belongs to.
  defp stub_searches(answers) do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      key = {conn.params["type"], conn.params["categories"]}

      case Map.fetch(answers, key) do
        {:ok, results} -> Req.Test.json(conn, results)
        :error -> Plug.Conn.send_resp(conn, 500, "unexpected #{inspect(key)}")
      end
    end)
  end

  defp result(title, extra \\ %{}) do
    Map.merge(
      %{
        "title" => title,
        "size" => 8_000_000_000,
        "downloadUrl" => "http://prowlarr:9696/dl/#{URI.encode_www_form(title)}",
        "protocol" => "torrent",
        "indexerId" => 7,
        "indexer" => "Seven"
      },
      extra
    )
  end

  # Every judged row as `{title, dropped_at, verdict}`, by title.
  defp outcomes(%ReleaseJudge{rows: rows}),
    do: rows |> Enum.map(&{&1.release.title, &1.dropped_at, &1.verdict}) |> Enum.sort()

  test "the IMDb movie guard keeps the same rows from search/1" do
    stub_searches(%{
      {"movie", nil} => [
        result("Dune.2021.1080p.BluRay.x264-GRP"),
        result("Dune.German.2021.1080p.WEB-DL-GRP"),
        result("Dune.Part.Two.2024.1080p.WEB-DL-GRP"),
        result("Arrival.2016.1080p.BluRay.x264-GRP")
      ]
    })

    context = %{
      imdb_id: "tt1160419",
      title: "Dune",
      year: 2021,
      aliases: [],
      localized_titles: []
    }

    assert {:ok, judged} = Acquisition.judge_movie("tt1160419", context, @opts)

    assert outcomes(judged) == [
             {"Arrival.2016.1080p.BluRay.x264-GRP", :title_guard, {:rejected, :title_mismatch}},
             {"Dune.2021.1080p.BluRay.x264-GRP", nil, :ok},
             {"Dune.German.2021.1080p.WEB-DL-GRP", nil, :ok},
             {"Dune.Part.Two.2024.1080p.WEB-DL-GRP", nil, :ok}
           ]

    assert {:ok, %{title: "Dune.2021.1080p.BluRay.x264-GRP"}} = ReleaseJudge.pick(judged)
  end

  test "the anime movie guards keep the same rows from search/1 and search_movie_query/2" do
    stub_searches(%{
      {"movie", nil} => [
        result("[Group] Your Name [1080p]"),
        result("[Group] Your Name (2016) [1080p]"),
        result("[Group] Weathering With You (2019) [1080p]")
      ],
      {"search", "5070"} => [
        result("[Group] Your Name (2016) [720p]"),
        result("[Group] Your Name [720p]"),
        result("[Group] Your Name Again (2016) [720p]")
      ]
    })

    context = %{
      kind: :movie,
      imdb_id: "tt1",
      title: "Your Name",
      year: 2016,
      aliases: [],
      localized_titles: [],
      profile: %{effective: :anime}
    }

    assert {:ok, judged, false} = Acquisition.judge_anime_movie("tt1", context, @opts)

    # The search's own free-text guard drops the yearless and the "Again" text rows before the
    # judge sees them.
    assert outcomes(judged) == [
             {"[Group] Weathering With You (2019) [1080p]", :title_guard,
              {:rejected, :title_mismatch}},
             {"[Group] Your Name (2016) [1080p]", nil, :ok},
             {"[Group] Your Name (2016) [720p]", nil, :ok},
             {"[Group] Your Name [1080p]", nil, :ok}
           ]

    assert {:ok, %{title: "[Group] Your Name [1080p]"}} = ReleaseJudge.pick(judged)
  end

  test "the anime episode guards keep the same rows from search_tv_query/2" do
    stub_searches(%{
      {"tvsearch", nil} => [],
      {"tvsearch", "5070"} => [
        result("[SubsPlease] Show S01E01 (1080p)"),
        result("[Group] Show - 01 [1080p]"),
        result("[Group] Other Show - 01 [1080p]"),
        result("[Group] Show S01E01 [1080p]", %{"tvdbId" => 77}),
        result("[Group] Show (1990) - 01 [1080p]")
      ]
    })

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

    assert {:ok, judged, false} = Acquisition.judge_anime_episodes(context, [11], @opts)

    # The search's own free-text guard drops "Other Show", the 1990 show and the row reporting
    # another TVDB id before the judge sees them.
    assert outcomes(judged) == [
             {"[Group] Show - 01 [1080p]", :mapping, {:rejected, :unsafe_anime_mapping}},
             {"[SubsPlease] Show S01E01 (1080p)", nil, :ok}
           ]

    assert {:ok, %{waiting: nil, assignments: [assignment]}} = ReleaseJudge.pick(judged)
    assert assignment.release.title == "[SubsPlease] Show S01E01 (1080p)"
  end
end
