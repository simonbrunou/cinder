defmodule Cinder.Acquisition.AnimeParserTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.AnimeParser

  @corpus_path "test/support/fixtures/anime/corpus-v1.json"
  @acquisition_path "test/support/fixtures/anime/acquisition-v1.json"

  setup_all do
    corpus = @corpus_path |> File.read!() |> Jason.decode!()
    acquisition = @acquisition_path |> File.read!() |> Jason.decode!()

    contracts =
      corpus["behavior_contracts"]
      |> Enum.filter(&(&1["phase"] == "A2" and &1["kind"] == "release"))

    assert length(contracts) == 15
    assert acquisition["version"] == 1

    %{contracts: contracts, contexts: acquisition["parser_contexts"]}
  end

  test "satisfies every A2 release parser contract", %{contracts: contracts, contexts: contexts} do
    for contract <- contracts do
      context = contexts |> Map.fetch!(contract["id"]) |> atomize_kind()
      result = AnimeParser.parse(contract["input"]["title"], context)

      assert coordinates_for_fixture(result.coordinates) == contract["expect"]["coordinates"],
             contract["id"]

      assert Atom.to_string(result.role) == contract["expect"]["role"], contract["id"]
    end
  end

  test "matches a native title before accepting a bare absolute coordinate" do
    context = %{kind: :series, titles: ["One Piece", "ワンピース"], year: 1999}

    assert %{
             coordinates: [%{scheme: "absolute", values: ["1122"]}],
             role: :story,
             group: "Fansub"
           } = AnimeParser.parse("[Fansub] ワンピース - 1122 [1080p]", context)
  end

  test "resolves standard coordinates in a dot-separated scene release of a multi-word title (#450)" do
    context = %{
      kind: :series,
      titles: ["Puella Magi Madoka Magica"],
      scene_titles: [],
      year: 2011
    }

    assert %{
             coordinates: [%{scheme: "standard", values: ["S01E01"]}],
             role: :story
           } =
             AnimeParser.parse(
               "Puella.Magi.Madoka.Magica.S01E01.1080p.BluRay.x265-ABJ",
               context
             )
  end

  test "expands a scene-scoped arc batch written with an en dash (issue #312)" do
    context = %{
      kind: :series,
      titles: ["Monogatari", "Hanamonogatari"],
      scene_titles: [
        %{
          title: "Hanamonogatari",
          season: 6,
          source: "tmdb",
          namespace: "author-order"
        }
      ],
      year: 2009
    }

    expected = Enum.map(1..5, &"S06E0#{&1}")

    for separator <- ["-", "–", "—", "~", "〜", "～"] do
      assert %{
               coordinates: [
                 %{
                   scheme: "scene",
                   values: ^expected,
                   source: "tmdb",
                   namespace: "author-order"
                 }
               ],
               role: :story
             } = AnimeParser.parse("[DB] Hanamonogatari 01#{separator}05 [1080p]", context)
    end

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[DB] Hanamonogatari 05-01 [1080p]", context)
  end

  test "a longer canonical title outranks a scoped title prefix" do
    context = %{
      kind: :series,
      titles: ["Foo 2", "Foo"],
      scene_titles: [
        %{title: "Foo", season: 11, source: "tmdb", namespace: "author-order"}
      ],
      year: 2020
    }

    assert %{
             coordinates: [%{scheme: "absolute", values: ["5"]}],
             role: :story
           } = AnimeParser.parse("[DB] Foo 2 - 05 [1080p]", context)

    blocked_context = Map.put(context, :blocked_titles, ["Foo"])

    assert %{
             coordinates: [%{scheme: "absolute", values: ["5"]}],
             role: :story
           } = AnimeParser.parse("[DB] Foo 2 - 05 [1080p]", blocked_context)
  end

  test "scene scope wins an exact title-length tie and no unmatched title is parsed" do
    context = %{
      kind: :series,
      titles: ["Show", "Arc"],
      scene_titles: [
        %{title: "Arc", season: 11, source: "tmdb", namespace: "author-order"}
      ],
      year: 2020
    }

    assert %{
             coordinates: [
               %{
                 scheme: "scene",
                 values: ["S11E05"],
                 source: "tmdb",
                 namespace: "author-order",
                 scope_title: "arc"
               }
             ]
           } = AnimeParser.parse("[DB] Arc - 05 [1080p]", context)

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[DB] Unrelated - 05 [1080p]", context)

    blocked_context =
      Map.merge(context, %{titles: ["Foo"], blocked_titles: ["Foo"], scene_titles: []})

    assert %{coordinates: [%{scheme: "standard", values: ["S01E02"]}], role: :story} =
             AnimeParser.parse("[DB] Foo S01E02 [1080p]", blocked_context)

    longer_blocked_context = %{blocked_context | blocked_titles: ["Foo Bar"]}

    assert %{coordinates: [], role: :unknown, blocked_coordinate: true} =
             AnimeParser.parse("[DB] Foo Bar S01E02 [1080p]", longer_blocked_context)

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[DB] Foo - 02 [1080p]", blocked_context)

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[DB] Foo - The Arc S01E02 [1080p]", blocked_context)

    # A year right after a blocked title is metadata, but it does not let an omitted longer
    # alias's words through, whichever year it is (#1132).
    for release <- ["[DB] Foo (2021) S01E02 [1080p]", "[DB] Foo.2020.S01E02.1080p"] do
      assert AnimeParser.parse(release, blocked_context).coordinates == [
               %{scheme: "standard", values: ["S01E02"]}
             ],
             release
    end

    for release <- [
          "[DB] Foo - The Arc (2021) S01E02 [1080p]",
          "[DB] Foo - The Arc 2020 S01E02 [1080p]",
          "[DB] Foo (2021) WEBS01E02 [1080p]",
          "[DB] Foo 2020S01E02 [1080p]"
        ] do
      assert AnimeParser.parse(release, blocked_context).coordinates == [], release
    end
  end

  test "rejects a chained standard range instead of parsing a later subset" do
    context = %{kind: :series, titles: ["Show"], scene_titles: [], year: 2020}

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01", "S01E02"]}]} =
             AnimeParser.parse("[DB] Show S01E01-E02 [DDP5.1] [1080p]", context)

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01", "S01E02"]}]} =
             AnimeParser.parse("[DB] Show S01E01-E02 AAC 2.0 [DDP 5.1] [1080p]", context)

    long_range =
      AnimeParser.parse(
        "Pokemon Horizons The Series S01E112-E123 1080p NF WEB-DL MULTi AAC2.0 H 264-VARYG",
        %{context | titles: ["Pokemon Horizons The Series"], year: 2023}
      )

    assert %{coordinates: [%{scheme: "standard", values: values}]} = long_range
    assert length(values) == 12
    assert hd(values) == "S01E112"
    assert List.last(values) == "S01E123"

    for metadata <- [
          "H.264",
          "H 264",
          "H.265",
          "H 265",
          "AV1",
          "WEB",
          "10-bit",
          "8-bit",
          "24fps",
          "2ch"
        ] do
      assert %{coordinates: [%{scheme: "standard", values: ["S01E01", "S01E02"]}]} =
               AnimeParser.parse("[DB] Show S01E01-E02 #{metadata} [1080p]", context)
    end

    checksums =
      ["ABE12345"] ++ Enum.map([8, 32, 40, 64], &String.pad_trailing("E03", &1, "A"))

    for checksum <- checksums do
      assert %{coordinates: [%{scheme: "standard", values: ["S01E01", "S01E02"]}]} =
               AnimeParser.parse("[DB] Show S01E01-E02 [#{checksum}] [1080p]", context)
    end

    for metadata <- [
          "Vol.1",
          "Volume 1",
          "Disc 1",
          "Part 1",
          "Batch 1",
          "2 Audio Tracks",
          "3 Subs",
          "Dual Audio 2 Subs",
          "2021",
          "2021-03-05",
          "2021.03"
        ] do
      assert %{coordinates: [%{scheme: "standard", values: ["S01E01", "S01E02"]}]} =
               AnimeParser.parse("[DB] Show S01E01-E02 [#{metadata}] [1080p]", context)

      for suffix <- [" E03", " 03", "E03", "S01E03"] do
        assert %{coordinates: [], role: :unknown, invalid_coordinate: true} =
                 AnimeParser.parse(
                   "[DB] Show S01E01-E02 [#{metadata}#{suffix}] [1080p]",
                   context
                 )
      end
    end

    for title <- [
          "[DB] Show S01E01-E02-E03 [1080p]",
          "[DB] Show S01E01-S01E02-S01E03 [1080p]",
          "[DB] Show S01E01-E02--E03 [1080p]",
          "[DB] Show S01E01-S01E02--S01E03 [1080p]",
          "[DB] Show S01E01-E02 E03 [1080p]",
          "[DB] Show S01E01-E02-2020-E03 [1080p]",
          "[DB] Show S01E01-E02-1080p-E03 [1080p]",
          "[DB] Show S01E01-E02-1080p.WEB-E03 [1080p]",
          "[DB] Show S01E01-E02.E03 [1080p]",
          "[DB] Show S01E01-E02+E03 [1080p]",
          "[DB] Show S01E01-E02/E03 [1080p]",
          "[DB] Show S01E01-E02:E03 [1080p]",
          "[DB] Show S01E01-E02,E03 [1080p]",
          "[DB] Show S01E01(E02) [1080p]",
          "[DB] Show S01E01-S1000E01 [1080p]",
          "[DB] Show S01E01-E02 WEB,E03 [1080p]",
          "[DB] Show S01E01-E02 WEB S02E03 [1080p]",
          "[DB] Show S01E01-E02 x264.E03 [1080p]",
          "[DB] Show S01E01-E02 x264E03 [1080p]",
          "[DB] Show S01E01-E02 x264S01E03 [1080p]",
          "[DB] Show S01E01-E02 CRC32E03 [1080p]",
          "[DB] Show S01E01-E02 AV1E03 [1080p]",
          "[DB] Show S01E01-E02 WEBE03 [1080p]",
          "[DB] Show S01E01-E02 1080pE03",
          "[DB] Show S01E01-E02 10bitE03 [1080p]",
          "[DB] Show S01E01-E02 24fpsE03 [1080p]",
          "[DB] Show S01E01-E02 2chE03 [1080p]",
          "[DB] Show S01E01-E02 DDP5.1E03 [1080p]",
          "[DB] Show S01E01-E02 2020E03 [1080p]",
          "[DB] Show S01E01-E02 03v2 [1080p]",
          "[DB] Show S01E01-E02 03话 [1080p]",
          "[DB] Show S01E01-E02 第03集 [1080p]",
          "[DB] Show S01E01-E02·E03 [1080p]",
          "[DB] Show S01E01-E02−E03 [1080p]",
          "[DB] Show S01E01-E02‑E03 [1080p]",
          "xS01E01-E02 meta Show S01E01-E02-E03",
          "xS01E01-E02 meta Show S01E01-E02--E03"
        ] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(title, context)
    end
  end

  test "keeps supported technical tails on absolute and scoped ranges" do
    context = %{
      kind: :series,
      titles: ["Show"],
      scene_titles: [
        %{title: "Arc", season: 11, source: "tmdb", namespace: "author-order"}
      ],
      year: 2020
    }

    for metadata <- ["E1234567", "10-bit", "23.976 fps", "5.1CH"] do
      assert %{coordinates: [%{scheme: "absolute", values: ["1", "2"]}]} =
               AnimeParser.parse("Show 01-02 [#{metadata}]", context)

      assert %{coordinates: [%{scheme: "scene", values: ["S11E01", "S11E02"]}]} =
               AnimeParser.parse("Arc 01-02 [#{metadata}]", context)
    end
  end

  test "does not reinterpret malformed coordinates as a typed special" do
    context = %{kind: :series, titles: ["Show"], scene_titles: [], year: 2020}
    uuid = ".cinder-a1b2c3d4-e5f6-47a8-89b0-c1d2e3f4a5b6.mkv"

    for {malformed, suffix} <- [
          {"S01E01-E02-E03", ".mkv"},
          {"1-2-3", ".mkv"},
          {"01 WEB 02", ".mkv"},
          {"01-02 WEB 03", ".mkv"},
          {"01 WEB 02v2", ".mkv"},
          {"01 WEB 02话", ".mkv"},
          {"01 WEB 第02集", ".mkv"},
          {"01 WEB 02", uuid},
          {"01-02 WEB 03", uuid}
        ],
        typed_special <- ["OVA 1", "OAD 1", "ONA 1"] do
      assert %{coordinates: [], role: :unknown, invalid_coordinate: true} =
               AnimeParser.parse("Show #{malformed} #{typed_special}#{suffix}", context)
    end

    unknown_title_context = %{context | titles: ["Different Show"]}

    for release <- ["Unknown 01 WEB 02 OVA 1.mkv", "Unknown 01-02 WEB 03 OVA 1.mkv"] do
      assert %{coordinates: [], role: :unknown, invalid_coordinate: true} =
               AnimeParser.parse(release, unknown_title_context)
    end

    assert %{coordinates: [%{scheme: "typed_special", values: ["OVA:1"]}]} =
             AnimeParser.parse("Unknown 86 OVA 1.mkv", unknown_title_context)
  end

  test "rejects residual versioned and CJK absolute coordinates" do
    context = %{kind: :series, titles: ["Show"], scene_titles: [], year: 2020}

    for release <- [
          "Show 01-02 03v2.mkv",
          "Show 01-02 03话.mkv",
          "Show 01-02 第03集.mkv",
          "Show 01 WEB 02v2.mkv",
          "Show 01 WEB 02话.mkv",
          "Show 01 WEB 第02集.mkv"
        ] do
      assert %{coordinates: [], role: :unknown, invalid_coordinate: true} =
               AnimeParser.parse(release, context)
    end
  end

  test "keeps typed specials for numeric titles and release-date metadata" do
    cases = [
      {"11.22.63 OVA 1.mkv", "11.22.63"},
      {"Show [2021.03.05] OVA 1.mkv", "Show"},
      {"3-2-1 Penguins! OVA 1.mkv", "3-2-1 Penguins!"}
    ]

    for {release, title} <- cases do
      context = %{kind: :series, titles: [title], scene_titles: [], year: 2020}

      assert %{coordinates: [%{scheme: "typed_special", values: ["OVA:1"]}]} =
               AnimeParser.parse(release, context)
    end
  end

  test "rejects a zero-width coordinate separator without looping" do
    context = %{kind: :series, titles: ["Show"], scene_titles: [], year: 2020}

    task =
      Task.async(fn ->
        AnimeParser.parse("Show S01E01-E02\u200BE03", context)
      end)

    # testing.md's 10 s for a call meant to finish: a loaded host missed 200 ms (#1522).
    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, parsed} -> assert %{coordinates: [], role: :unknown} = parsed
      nil -> flunk("parser did not terminate for a zero-width separator")
    end
  end

  test "keeps exact standard coordinates with numeric title and title-year prefixes" do
    id_context = %{
      kind: :series,
      titles: ["Show"],
      scene_titles: [],
      allow_unscoped_standard: true,
      year: nil
    }

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01"]}]} =
             AnimeParser.parse("86 Eighty-Six S01E01 [1080p]", id_context)

    for release <- [
          "Show 2nd Season S01E01.mkv",
          "Show Part 2 S01E01.mkv",
          "Show 2 S01E01.mkv"
        ] do
      assert %{coordinates: [%{scheme: "standard", values: ["S01E01"]}]} =
               AnimeParser.parse(release, id_context)
    end

    for malformed <- ["Show 01-02 S01E01.mkv", "Show 01 WEB 02 S01E01.mkv"] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(malformed, id_context)
    end

    for malformed <- ["Alternate AV1S01E01 [1080p]", "Alternate WEBS01E01 [1080p]"] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(malformed, id_context)
    end

    known_context = %{id_context | allow_unscoped_standard: false, year: 2020}

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01"]}]} =
             AnimeParser.parse("Show (2020) S01E01 [1080p]", known_context)

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("Show AV1S01E01 [1080p]", known_context)
  end

  # #1132: a year token between the title and an `SxxEyy` is metadata, as it is after the
  # coordinate. The title guards (#871 in the search, #699 in the release judge) decide whether it
  # names another series. Before a bare absolute number, only the series' own year is (#1138): a
  # later season's fansub name can carry that season's year and restart its numbering.
  test "reads a coordinate after a year token, but not after a date or another number" do
    context = %{
      kind: :series,
      titles: ["Show"],
      scene_titles: [%{title: "Arc", season: 11, source: "tmdb", namespace: "author-order"}],
      allow_unscoped_standard: false,
      year: 2020
    }

    next_year = Date.utc_today().year + 1

    for release <- [
          "Show.2021.S01E01.1080p.WEB-DL-GRP",
          "Show.1900.S01E01.1080p",
          "Show.#{next_year}.S01E01.1080p",
          "Show Foo (2021) S01E01 [1080p]"
        ] do
      assert AnimeParser.parse(release, context).coordinates == [
               %{scheme: "standard", values: ["S01E01"]}
             ],
             release
    end

    for release <- [
          "[Group] Show (2020) - 01 [1080p]",
          "[Group] Show [2020] - 01 [1080p]",
          "[Group] Show ( 2020 ) - 01 [1080p]",
          "[Group] Show (2020)-01 [1080p]",
          "Show_2020_01.mkv",
          "Show.(2020).01.mkv",
          "Show 2020 第01话.mkv",
          "Show - 2020 – 01.mkv"
        ] do
      assert AnimeParser.parse(release, context).coordinates == [
               %{scheme: "absolute", values: ["1"]}
             ],
             release
    end

    assert %{coordinates: [%{scheme: "scene", values: ["S11E05"]}]} =
             AnimeParser.parse("[DB] Arc (2020) - 05 [1080p]", context)

    # Any other year before a bare absolute number, under the title or a scene alias, leaves the
    # name with no coordinate and marked invalid (#1138).
    for release <- [
          "[Group] Show (2021) - 01 [1080p]",
          "Show 1900 01.mkv",
          "Show #{next_year} 01.mkv",
          "[DB] Arc (2021) - 05 [1080p]"
        ] do
      parsed = AnimeParser.parse(release, context)

      assert match?(%{coordinates: [], invalid_coordinate: true}, parsed),
             inspect({release, parsed})
    end

    # The context's own year is a year token outside 1900 to next year too.
    late_context = %{context | year: next_year + 2}

    assert AnimeParser.parse("Show.#{next_year + 2}.S01E01.1080p", late_context).coordinates ==
             [%{scheme: "standard", values: ["S01E01"]}]

    assert AnimeParser.parse("Show (#{next_year + 2}) - 01 [1080p]", late_context).coordinates ==
             [%{scheme: "absolute", values: ["1"]}]

    # No coordinate: a 4-digit number before 1900, after next year or inside a longer number; a
    # second number after the year; a coordinate glued to a word or to the year; and, before an
    # absolute number, the year-month date shape (a bare year, then one dot or hyphen), words
    # beside the year or unmatched brackets.
    for release <- [
          "Show 2021 WEBS01E01 [1080p]",
          "Show 2020S01E01 [1080p]",
          "Show.1899.S01E01.1080p",
          "Show.#{next_year + 1}.S01E01.1080p",
          "Show.20201.S01E01.1080p",
          "Show 1899 - 01 [1080p]",
          "Show #{next_year + 1} - 01 [1080p]",
          "Show 20201 - 01 [1080p]",
          "Show 12020 - 01 [1080p]",
          "Show.2020.01.1080p.WEB-DL-GRP",
          "Show 2020-01 [1080p]",
          "Show (2020.01) [1080p]",
          "Show Foo (2020) - 01 [1080p]",
          "Show (2020) Foo - 01 [1080p]",
          "Show (2020] - 01 [1080p]",
          "Show 2020 2021 S01E01 [1080p]"
        ] do
      assert AnimeParser.parse(release, context).coordinates == [], release
    end
  end

  # #1138: with no series year, any year before a bare absolute number could be a later season's,
  # so none is read past. Before an `SxxEyy`, which names its own season, any year still is.
  test "a series with no year reads past no year before a bare absolute number" do
    context = %{kind: :series, titles: ["Frieren"], allow_unscoped_standard: false, year: nil}

    parsed = AnimeParser.parse("[Group] Frieren (2023) - 01 [1080p]", context)
    assert %{coordinates: [], invalid_coordinate: true} = parsed

    assert AnimeParser.parse("Frieren.2023.S01E01.1080p", context).coordinates == [
             %{scheme: "standard", values: ["S01E01"]}
           ]

    assert AnimeParser.parse("[Group] Frieren - 01 [1080p]", context).coordinates == [
             %{scheme: "absolute", values: ["1"]}
           ]
  end

  test "rejects a chained scoped range instead of importing a truncated prefix" do
    context = %{
      kind: :series,
      titles: ["Show", "Arc"],
      scene_titles: [
        %{title: "Arc", season: 11, source: "tmdb", namespace: "author-order"}
      ],
      year: 2020
    }

    for title <- [
          "[DB] Arc 01-02-03 [1080p]",
          "[DB] Arc 01-02--03 [1080p]",
          "[DB] Arc 01-02--E03 [1080p]",
          "[DB] Arc 01-02 E03 [1080p]",
          "[DB] Arc 01-02-S11E03 [1080p]",
          "[DB] Arc 01-02--S11E03 [1080p]",
          "[DB] Arc 01-02 - - S11E03 [1080p]",
          "[DB] Arc 01-02-2020-03 [1080p]",
          "[DB] Arc 01-02-1080p-03 [1080p]",
          "[DB] Arc 01-02-1080p.WEB-03 [1080p]",
          "[DB] Arc 01-02.03 [1080p]",
          "[DB] Arc 01-02+03 [1080p]",
          "[DB] Arc 01-02/03 [1080p]",
          "[DB] Arc 01-02:03 [1080p]",
          "[DB] Arc 01-02,03 [1080p]",
          "[DB] Arc 01-02 WEB,03 [1080p]",
          "[DB] Arc 01-02 WEB 03 [1080p]",
          "[DB] Arc 01-02·03 [1080p]",
          "[DB] Arc 01-02−03 [1080p]",
          "[DB] Arc 01-02‑03 [1080p]"
        ] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(title, context)
    end
  end

  test "rejects arbitrary punctuation after an absolute range" do
    context = %{kind: :series, titles: ["Show"], scene_titles: [], year: 2020}

    for separator <- [".", "+", "/", ":", ",", "·", "−", "‑"] do
      assert %{coordinates: [], role: :unknown} =
               AnimeParser.parse("[DB] Show 01-02#{separator}03 [1080p]", context)
    end

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[DB] Show 01-02 WEB,03 [1080p]", context)
  end

  test "keeps a bare arc-title number absolute without an explicit scene scope" do
    context = %{kind: :series, titles: ["Monogatari", "Koyomimonogatari"], year: 2009}

    assert %{coordinates: [%{scheme: "absolute", values: ["5"]}], role: :story} =
             AnimeParser.parse("[DB] Koyomimonogatari - 05 [1080p]", context)
  end

  # An alias with no scene title counts as the series' own name, even when it names a later arc
  # (#1958). Only a scene title gives an arc alias its own numbering.
  test "reads a range after an arc alias with no scene title as the series' absolute episodes" do
    context = %{kind: :series, titles: ["Monogatari", "Nisemonogatari"], year: 2009}

    assert %{
             coordinates: [%{scheme: "absolute", values: values}],
             role: :story
           } = AnimeParser.parse("[X] Nisemonogatari - 01 ~ 11 [1080p]", context)

    assert values == Enum.map(1..11, &Integer.to_string/1)
  end

  test "rejects absolute ranges wider than one hundred values" do
    context = %{kind: :series, titles: ["Show"], year: 2020}
    assert %{coordinates: [], role: :unknown} = AnimeParser.parse("Show - 1-101", context)
  end

  test "keeps OAD releases unresolved as typed specials" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    assert %{coordinates: [%{scheme: "typed_special", values: ["OAD:2"]}], role: :unknown} =
             AnimeParser.parse("[Group] Show OAD 2 [1080p]", context)
  end

  test "expands a same-season E-tail batch shorthand (S01E01-E12) to the full episode range" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    expected = Enum.map(1..12, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

    assert %{coordinates: [%{scheme: "standard", values: ^expected}], role: :story} =
             AnimeParser.parse("[Group] Show S01E01-E12 [1080p]", context)
  end

  test "expands a same-season dash-only batch shorthand (S01E01-12) to the full episode range" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    expected = Enum.map(1..12, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

    assert %{coordinates: [%{scheme: "standard", values: ^expected}], role: :story} =
             AnimeParser.parse("[Group] Show S01E01-12 [1080p]", context)
  end

  # Nyaa.si's definition can insert ` S01 ` after the title of a batch name, so
  # "Cowboy Bebop - 01 ~ 26" reached prod's search as "Cowboy Bebop S01  - 01 ~ 26" (#1951).
  describe "a range after an S01 token" do
    setup do
      %{
        bebop: %{
          kind: :series,
          titles: ["Cowboy Bebop"],
          year: 1998,
          allow_unscoped_standard: true,
          read_season_one_range: true
        }
      }
    end

    test "reads `S01 - 01 ~ 26` as season 1 episodes 1 to 26", %{bebop: context} do
      expected = Enum.map(1..26, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

      assert %{
               coordinates: [%{scheme: "standard", values: ^expected}],
               role: :story,
               group: "Erai-raws"
             } =
               AnimeParser.parse(
                 "[Erai-raws] Cowboy Bebop S01  - 01 ~ 26 [1080p][BATCH][Multiple Subtitle]",
                 context
               )
    end

    test "reads `S01 01-26` as season 1 episodes 1 to 26", %{bebop: context} do
      expected = Enum.map(1..26, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

      assert %{coordinates: [%{scheme: "standard", values: ^expected}], role: :story} =
               AnimeParser.parse("[Judas] Cowboy Bebop S01 01-26 [BD 1080p]", context)
    end

    test "keeps a range after S02 unread", %{bebop: context} do
      assert AnimeParser.parse("[Erai-raws] Cowboy Bebop S02 - 13 ~ 24 [1080p][BATCH]", context) ==
               %{group: "Erai-raws", role: :unknown, coordinates: [], invalid_coordinate: true}

      assert AnimeParser.parse("[Erai-raws] Cowboy Bebop S02 13-24 [1080p]", context) ==
               %{group: "Erai-raws", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a bare S01 with no range unread", %{bebop: context} do
      assert AnimeParser.parse("[Polarwindz] Cowboy Bebop S01 (BD 1080p HEVC Opus)", context) ==
               %{group: "Polarwindz", role: :unknown, coordinates: []}

      assert AnimeParser.parse("[Erai-raws] Cowboy Bebop S01 [1080p][BATCH]", context) ==
               %{group: "Erai-raws", role: :unknown, coordinates: []}
    end

    test "keeps a range wider than 100 episodes unread" do
      context = %{
        kind: :series,
        titles: ["Bleach"],
        year: 2004,
        allow_unscoped_standard: true,
        read_season_one_range: true
      }

      for {title, group} <- [
            {"[Erai-raws] Bleach S01  - 001 ~ 366 [1080p DSNP WEB-DL AVC AAC][MultiSub] [BATCH]",
             "Erai-raws"},
            {"[lost108] BLEACH S01  - 215-366 - VOSTFR - 1080p - x265 - JAP BDRIP", "lost108"}
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: group, role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps a range unread when another coordinate follows it", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop S01 - 01 ~ 13 - 14 ~ 26 [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a four-digit year range unread", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop S01 2019-2020 [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: []}
    end

    test "keeps a range with a four-digit bound unread", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop S01 0001-26 [1080p]",
            "[X] Cowboy Bebop S01 01-0026 [1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps a range unread when a word sits between the title and S01" do
      context = %{
        kind: :series,
        titles: ["Show"],
        year: 2020,
        allow_unscoped_standard: false,
        read_season_one_range: true
      }

      assert AnimeParser.parse("[Group] Show Arc S01 - 01 ~ 12 [1080p]", context) ==
               %{group: "Group", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a range unread after a scene title scoped to a later season" do
      context = %{
        kind: :series,
        titles: ["Show", "Show Arc"],
        year: 2020,
        allow_unscoped_standard: false,
        read_season_one_range: true,
        scene_titles: [%{title: "Show Arc", season: 2, source: "tvdb", namespace: "default"}]
      }

      assert AnimeParser.parse("[Group] Show Arc S01 - 01 ~ 12 [1080p]", context) ==
               %{group: "Group", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    # An alias with no scene title counts as the series' own name, even when it names a later arc
    # (#1958), so the range reads as season 1's episodes.
    test "reads a range after an arc alias with no scene title as season 1" do
      context = %{
        kind: :series,
        titles: ["Monogatari", "Nisemonogatari"],
        year: 2009,
        allow_unscoped_standard: true,
        read_season_one_range: true
      }

      expected = Enum.map(1..11, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

      assert %{coordinates: [%{scheme: "standard", values: ^expected}], role: :story} =
               AnimeParser.parse("[X] Nisemonogatari S01 - 01 ~ 11 [1080p]", context)
    end

    test "keeps a range unread when another season token follows it", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop S01 01-26 + S02 [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a range unread when a typed special follows it", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop S01 01-26 Recap [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a range unread in a context without read_season_one_range", %{bebop: context} do
      context = Map.delete(context, :read_season_one_range)

      assert AnimeParser.parse("[Judas] Cowboy Bebop S01 01-26 [BD 1080p]", context) ==
               %{group: "Judas", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    # Nyaa.si's rewrite can turn `[X] Cowboy Bebop (1998) - 01 ~ 26` into
    # `[X] Cowboy Bebop S01 (1998) - 01 ~ 26` and `[X] Cowboy Bebop 1998 - 01 ~ 26` into
    # `[X] Cowboy Bebop 1998 S01  - 01 ~ 26`. An uploader can write `S01` after a bracketed year.
    # The range reads past the series' own year in those places (#1959).
    for title <- [
          "[X] Cowboy Bebop (1998) S01 - 01 ~ 26 [1080p]",
          "[X] Cowboy Bebop [1998] S01 - 01 ~ 26 [1080p]",
          "[X] Cowboy Bebop 1998 S01  - 01 ~ 26 [1080p]",
          "[X] Cowboy Bebop S01 (1998) - 01 ~ 26 [1080p]",
          "[X] Cowboy Bebop S01 [1998] - 01 ~ 26 [1080p]",
          "[X] Cowboy Bebop S01 (1998) 01-26 [BD 1080p]"
        ] do
      test "reads past the series' own year in `#{title}`", %{bebop: context} do
        assert_season_one_range(unquote(title), context)
      end
    end

    # The raw names read past `( 1998 )` before a bare absolute number (#1138), so the range reads
    # past it too.
    test "reads past the series' own year with blanks inside its brackets", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop ( 1998 ) S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 [ 1998 ] - 01 ~ 26 [1080p]"
          ] do
        assert_season_one_range(title, context)
      end
    end

    # The raw names read past `(1998)` glued to the number or followed by a dot (#1138), and
    # Nyaa.si's rewrite turns `[X] Cowboy Bebop (1998)01-26` into
    # `[X] Cowboy Bebop S01 (1998)01-26` and `[X] Cowboy Bebop (1998).01-26` into
    # `[X] Cowboy Bebop S01 (1998).01-26`.
    test "reads past the series' own year with no blank beside its brackets", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop (1998)S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop (1998).S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 (1998)01-26 [1080p]",
            "[X] Cowboy Bebop S01 (1998).01-26 [1080p]",
            "[X] Cowboy Bebop S01 [1998].01-26 [1080p]"
          ] do
        assert_season_one_range(title, context)
      end
    end

    # The raw names read past separators around the year too, such as
    # `Cowboy Bebop - (1998) - 01 ~ 26` and `Cowboy Bebop (1998)_01-26` (#1138).
    test "reads past the series' own year between separators", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop - 1998 S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop - (1998) S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop (1998) - S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop (1998)_S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop 1998.S01 01-26 [1080p]"
          ] do
        assert_season_one_range(title, context)
      end
    end

    # #1951 read these separators around `S01` and the range; a year in the pattern keeps them.
    test "keeps reading the separators #1951 read", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop.S01 01-26 [1080p]",
            "[X] Cowboy Bebop_S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop - S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 — 01〜26 [1080p]",
            "[X] Cowboy Bebop S01 01–26 [1080p]",
            "[X] Cowboy Bebop S01 – 01 ～ 26 [1080p]"
          ] do
        assert_season_one_range(title, context)
      end
    end

    # An uploader's `Cowboy Bebop (1998) S01 (1998) - 01 ~ 26` has a year on each side of S01. The
    # raw `Cowboy Bebop (1998) (1998) - 01 ~ 26` reads nothing, so the range reads nothing here.
    test "keeps a range unread past a year on each side of S01", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop (1998) S01 (1998) - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop 1998 S01 [1998] - 01 ~ 26 [1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps a range unread past a bare year glued to S01", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop 1998S01 - 01 ~ 26 [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a range unread past another year", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop (2001) S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop [2001] S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop 2001 S01  - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 (2001) - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 [2001] - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 (2001) 01-26 [BD 1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps a range unread past a year when the series has no year", %{bebop: context} do
      context = %{context | year: nil}

      for title <- [
            "[X] Cowboy Bebop (1998) S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop [1998] S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop 1998 S01  - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 (1998) - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 [1998] - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop S01 (1998) 01-26 [BD 1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps a range unread past a bare year after S01", %{bebop: context} do
      assert AnimeParser.parse("[X] Cowboy Bebop S01 1998 - 01 ~ 26 [1080p]", context) ==
               %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
    end

    test "keeps a range unread when a word sits beside the year", %{bebop: context} do
      for title <- [
            "[X] Cowboy Bebop S01 Foo (1998) - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop (1998) Foo S01 - 01 ~ 26 [1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    # A year in digits `String.to_integer/1` cannot read is no year here, and no bound either. Under
    # a blocked title the parser reads no other path for these names, so they come back unread.
    test "keeps a range in other digits unread without raising", %{bebop: context} do
      blocked = Map.put(context, :blocked_titles, ["Cowboy Bebop"])

      for {title, context} <- [
            {"[X] Cowboy Bebop S01 (١٩٩٨) 01-26 [1080p]", blocked},
            {"[X] Cowboy Bebop (١٩٩٨) S01 01-26 [1080p]", blocked},
            {"[X] Cowboy Bebop S01 ٠١-٢٦ [1080p]", context}
          ] do
        parsed = AnimeParser.parse(title, context)
        assert {parsed.role, parsed.coordinates} == {:unknown, []}, title
      end
    end

    # A blocked title is a prefix of a longer alias the search omitted. As before `S01E01`
    # (`strip_year_before_standard/3`), only separators and the year's brackets may follow it, so
    # the omitted alias's words keep the range unread.
    test "reads past the series' own year after a blocked title, but past no word", %{
      bebop: context
    } do
      context = Map.put(context, :blocked_titles, ["Cowboy Bebop"])

      assert_season_one_range("[X] Cowboy Bebop (1998) S01 - 01 ~ 26 [1080p]", context)

      for title <- [
            "[X] Cowboy Bebop - The Arc (1998) S01 - 01 ~ 26 [1080p]",
            "[X] Cowboy Bebop - The Arc S01 (1998) - 01 ~ 26 [1080p]"
          ] do
        assert %{role: :unknown, coordinates: []} = AnimeParser.parse(title, context)
      end
    end

    test "keeps a range unread past the year after a scene title scoped to a later season" do
      context = %{
        kind: :series,
        titles: ["Cowboy Bebop", "Bebop Arc"],
        year: 1998,
        allow_unscoped_standard: true,
        read_season_one_range: true,
        scene_titles: [%{title: "Bebop Arc", season: 2, source: "tvdb", namespace: "default"}]
      }

      for title <- [
            "[X] Bebop Arc S01 (1998) - 01 ~ 12 [1080p]",
            "[X] Bebop Arc (1998) S01 - 01 ~ 12 [1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end

    test "keeps each limit of the range past the series' own year", %{bebop: context} do
      for prefix <- ["(1998) S01", "[1998] S01", "1998 S01 ", "S01 (1998)", "S01 [1998]"],
          {range, expected} <- [
            {"- 01 ~ 26 [1080p]", :read},
            {"- 0001 ~ 26 [1080p]", :invalid},
            {"- 01 ~ 0026 [1080p]", :invalid},
            {"- 26 ~ 01 [1080p]", :invalid},
            {"- 001 ~ 150 [1080p]", :invalid},
            {"- 01 ~ 13 - 14 ~ 26 [1080p]", :invalid},
            {"01-26 + S02 [1080p]", :invalid},
            {"01-26 Recap [1080p]", :invalid}
          ] do
        title = "[X] Cowboy Bebop #{prefix} #{range}"
        parsed = AnimeParser.parse(title, context)

        case expected do
          :read ->
            assert match?(%{role: :story, coordinates: [%{scheme: "standard"}]}, parsed),
                   "#{title}: #{inspect(parsed)}"

          :invalid ->
            assert parsed ==
                     %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
                   title
        end
      end

      for title <- [
            "[X] Cowboy Bebop (1998) S02 - 13 ~ 24 [1080p]",
            "[X] Cowboy Bebop S02 (1998) - 13 ~ 24 [1080p]"
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true},
               title
      end
    end
  end

  # #2090: a digit that NFKC folds to ASCII reads as that digit. Any other decimal digit is a
  # letter in a year's place, and in a coordinate's place the name gives no coordinate and carries
  # `invalid_coordinate: true`. Before the fix `parse/2` raised `ArgumentError` under the plain
  # context on each year name below and on each coordinate name the issue's table lists.
  describe "digits other than ASCII" do
    setup do
      plain = %{
        kind: :series,
        titles: ["Cowboy Bebop"],
        year: 1998,
        allow_unscoped_standard: true,
        read_season_one_range: true
      }

      %{
        plain: plain,
        contexts: [
          plain: plain,
          blocked: Map.put(plain, :blocked_titles, ["Cowboy Bebop"]),
          no_range: Map.delete(plain, :read_season_one_range)
        ]
      }
    end

    # The year paths: `year_token?/2` before `S01E01` (the first three names), `own_year?/2`
    # before a bare number, and `remove_year_metadata/2` (the season-1 range and the tail).
    @year_places [
      {"[X] Cowboy Bebop (١٩٩٨) S01E01 [1080p]", "[X] Cowboy Bebop (aaaa) S01E01 [1080p]"},
      {"[X] Cowboy Bebop ١٩٩٨ S01E01 [1080p]", "[X] Cowboy Bebop aaaa S01E01 [1080p]"},
      {"[X] Cowboy Bebop (٢٠٢١) S01E01 [1080p]", "[X] Cowboy Bebop (aaaa) S01E01 [1080p]"},
      {"[X] Cowboy Bebop (١٩٩٨) - 01 [1080p]", "[X] Cowboy Bebop (aaaa) - 01 [1080p]"},
      {"[X] Cowboy Bebop (١٩٩٨) S01 01-26 [1080p]", "[X] Cowboy Bebop (aaaa) S01 01-26 [1080p]"},
      {"[X] Cowboy Bebop - 01 [1080p] ١٩٩٨", "[X] Cowboy Bebop - 01 [1080p] aaaa"}
    ]

    # The coordinate paths, in order: `pad_number/2`, `standard_coordinate_captures/1`,
    # `same_season_coordinates/3` twice, `absolute_scalar/2`, `absolute_range/3` three times,
    # `typed_special/1`, a later bare number in the tail, a glued four-digit episode, a run beside
    # an ASCII digit, #1959's season-1 range, the unscoped `S01E01` read of a title the context
    # does not hold, then four-digit runs in two absolute numbers, a typed special and two ranges,
    # and a four-digit run with no coordinate beside it.
    @coordinate_places [
      "[X] Cowboy Bebop S٠١E٠١ [1080p]",
      "[X] Cowboy Bebop S01E01-S٠١E٠٣ [1080p]",
      "[X] Cowboy Bebop S01E01-E٠٣ [1080p]",
      "[X] Cowboy Bebop S01E01 - ٠٣ [1080p]",
      "[X] Cowboy Bebop - ٠١ [1080p]",
      "[X] Cowboy Bebop - ٠١ ~ ٠٣ [1080p]",
      "[X] Cowboy Bebop - 01 ~ ٠٣ [1080p]",
      "[X] Cowboy Bebop - ٠١-٠٣ [1080p]",
      "[X] Cowboy Bebop OVA ٠١ [1080p]",
      "[X] Cowboy Bebop - 01 [1080p] ٠٢",
      "[X] Cowboy Bebop S01E١٢٣٤ [1080p]",
      "[X] Cowboy Bebop S01E0١ [1080p]",
      "[X] Cowboy Bebop S01 ٠١-٢٦ [1080p]",
      "[X] Other Show S٠١E٠١ [1080p]",
      "[X] Cowboy Bebop - ١٢٣٤ [1080p]",
      "[X] Cowboy Bebop - ٠٠٠١ [1080p]",
      "[X] Cowboy Bebop OVA ١٢٣٤ [1080p]",
      "[X] Cowboy Bebop - ١٢٣٤ ~ ١٢٣٥ [1080p]",
      "[X] Cowboy Bebop S01 ١٢٣٤-١٢٣٥ [1080p]",
      "[X] Cowboy Bebop (١٩٩٨) [1080p]"
    ]

    test "reads an other-digit year as letters", %{contexts: contexts, plain: plain} do
      contexts = [{:no_unscoped, Map.delete(plain, :allow_unscoped_standard)} | contexts]

      for {title, letters} <- @year_places, {label, context} <- contexts do
        assert AnimeParser.parse(title, context) == AnimeParser.parse(letters, context),
               "#{label}: #{title}"
      end
    end

    test "reads the letter names of the year test as #2090 recorded them", %{contexts: contexts} do
      story = fn scheme, values ->
        %{group: "X", role: :story, coordinates: [%{scheme: scheme, values: values}]}
      end

      unread = %{group: "X", role: :unknown, coordinates: [], invalid_coordinate: true}
      blocked = Map.put(unread, :blocked_coordinate, true)

      expected = %{
        "[X] Cowboy Bebop (aaaa) S01E01 [1080p]" => story.("standard", ["S01E01"]),
        "[X] Cowboy Bebop aaaa S01E01 [1080p]" => story.("standard", ["S01E01"]),
        "[X] Cowboy Bebop (aaaa) - 01 [1080p]" => unread,
        "[X] Cowboy Bebop (aaaa) S01 01-26 [1080p]" => unread,
        "[X] Cowboy Bebop - 01 [1080p] aaaa" => story.("absolute", ["1"])
      }

      for {title, plain} <- expected, {label, context} <- contexts do
        want = if label == :blocked, do: blocked, else: plain
        assert AnimeParser.parse(title, context) == want, "#{label}: #{title}"
      end
    end

    test "gives no coordinate for other digits in a coordinate's place", %{contexts: contexts} do
      for title <- @coordinate_places, {label, context} <- contexts do
        assert %{role: :unknown, coordinates: [], invalid_coordinate: true} =
                 AnimeParser.parse(title, context),
               "#{label}: #{title}"
      end
    end

    test "reads digits NFKC folds to ASCII as those digits", %{contexts: contexts} do
      for title <- ["[X] Cowboy Bebop OVA ０１ [1080p]", "[X] Cowboy Bebop OVA 𝟎𝟏 [1080p]"],
          {label, context} <- contexts do
        assert AnimeParser.parse(title, context) ==
                 AnimeParser.parse("[X] Cowboy Bebop OVA 01 [1080p]", context),
               "#{label}: #{title}"
      end

      assert %{role: :unknown, coordinates: [%{scheme: "typed_special", values: ["OVA:1"]}]} =
               AnimeParser.parse("[X] Cowboy Bebop OVA ０１ [1080p]", hd(contexts) |> elem(1))

      assert %{role: :story, coordinates: [%{scheme: "standard", values: ["S01E01"]}]} =
               AnimeParser.parse("[X] Other Show S０１E０１ [1080p]", hd(contexts) |> elem(1))
    end

    test "keeps the full-width and mathematical readings after the title", %{plain: context} do
      for {title, scheme, values} <- [
            {"[X] Cowboy Bebop - ０１ [1080p]", "absolute", ["1"]},
            {"[X] Cowboy Bebop - 𝟎𝟏 [1080p]", "absolute", ["1"]},
            {"[X] Cowboy Bebop S０１E０１ [1080p]", "standard", ["S01E01"]},
            {"[X] Cowboy Bebop (１９９８) S01E01 [1080p]", "standard", ["S01E01"]},
            {"[X] Cowboy Bebop S01E01-E０３ [1080p]", "standard", ["S01E01", "S01E02", "S01E03"]}
          ] do
        assert AnimeParser.parse(title, context) ==
                 %{group: "X", role: :story, coordinates: [%{scheme: scheme, values: values}]},
               title
      end
    end

    # The stand-in parses read the context's titles with the same digits as the name, so other
    # digits in a title, a group or a metadata token outside a coordinate's place change nothing.
    test "reads past other digits outside a coordinate's place", %{plain: context} do
      absolute_one = [%{scheme: "absolute", values: ["1"]}]

      assert %{group: "X١", role: :story, coordinates: ^absolute_one} =
               AnimeParser.parse("[X١] Cowboy Bebop - 01 [1080p]", context)

      assert %{role: :story, coordinates: ^absolute_one} =
               AnimeParser.parse("[X] Cowboy Bebop - 01 [١٠٨٠p]", context)

      for date <- ["(٢٠٢٤-٠١-٠١)", "(٢٠٢٤.٠١)"] do
        assert %{role: :story, coordinates: ^absolute_one} =
                 AnimeParser.parse("[X] Cowboy Bebop - 01 #{date} [1080p]", context),
               date
      end

      titled = %{context | titles: ["Cowboy Bebop ٢"]}

      assert %{role: :story, coordinates: ^absolute_one} =
               AnimeParser.parse("[X] Cowboy Bebop ٢ - 01 [1080p]", titled)

      assert %{role: :unknown, coordinates: [], invalid_coordinate: true} =
               AnimeParser.parse("[X] Cowboy Bebop ٢ - ٠١ [1080p]", titled)
    end
  end

  test "expands a fully qualified ascending same-season range" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    assert %{
             coordinates: [
               %{scheme: "standard", values: ["S01E01", "S01E02", "S01E03"]}
             ],
             role: :story
           } = AnimeParser.parse("[Group] Show S01E01-S01E03 [1080p]", context)
  end

  test "rejects descending and oversized fully qualified standard ranges" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    for title <- [
          "[Group] Show S01E12-S01E01 [1080p]",
          "[Group] Show S02E01-S01E01 [1080p]",
          "[Group] Show S01E01-S01E101 [1080p]",
          "[Group] Show S001E0001-S999E9999 [1080p]"
        ] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(title, context)
    end
  end

  test "rejects descending and oversized same-season tails instead of keeping a prefix" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    for title <- [
          "[Group] Show S01E12-E01 [1080p]",
          "[Group] Show S01E01-E102 [1080p]"
        ] do
      assert %{coordinates: [], role: :unknown} = AnimeParser.parse(title, context)
    end
  end

  test "does not read a glued resolution token as a same-season episode tail" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01"]}], role: :story} =
             AnimeParser.parse("[Group] Show S01E01-1080p", context)
  end

  test "parses a wave-dash absolute batch range (总第67~77-style) like its hyphen equivalent" do
    context = %{kind: :series, titles: ["ワンピース"], year: 1999}
    hyphen = AnimeParser.parse("[字幕组] ワンピース - 67-77 [1080p]", context)

    expected = Enum.map(67..77, &Integer.to_string/1)
    assert %{coordinates: [%{scheme: "absolute", values: ^expected}], role: :story} = hyphen

    for separator <- ["~", "〜", "～"] do
      assert AnimeParser.parse("[字幕组] ワンピース - 67#{separator}77 [1080p]", context) ==
               hyphen,
             "separator #{inspect(separator)}"
    end
  end

  test "parses the verbatim F3 Chinese counter forms (总第67~77, 第67~77话) to the range" do
    context = %{kind: :series, titles: ["ワンピース"], year: 1999}
    expected = Enum.map(67..77, &Integer.to_string/1)

    assert %{coordinates: [%{scheme: "absolute", values: ^expected}], role: :story} =
             AnimeParser.parse("[字幕组] ワンピース 总第67~77", context)

    assert %{coordinates: [%{scheme: "absolute", values: ^expected}], role: :story} =
             AnimeParser.parse("[字幕组] ワンピース 第67~77话", context)
  end

  test "parses a plain 总第67 single-episode counter to a scalar absolute coordinate" do
    context = %{kind: :series, titles: ["ワンピース"], year: 1999}

    assert %{coordinates: [%{scheme: "absolute", values: ["67"]}], role: :story} =
             AnimeParser.parse("[字幕组] ワンピース 总第67", context)
  end

  test "treats a descending wave-dash absolute range as unparseable, same as a hyphen" do
    context = %{kind: :series, titles: ["ワンピース"], year: 1999}

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[字幕组] ワンピース - 77~67 [1080p]", context)
  end

  test "expands a same-season wave-dash batch shorthand like its hyphen equivalent" do
    context = %{kind: :series, titles: ["Show"], year: 2020}
    hyphen = AnimeParser.parse("[Group] Show S01E01-E12 [1080p]", context)

    for separator <- ["~", "〜", "～"] do
      assert AnimeParser.parse("[Group] Show S01E01#{separator}E12 [1080p]", context) == hyphen
      assert AnimeParser.parse("[Group] Show S01E01#{separator}12 [1080p]", context) == hyphen
    end
  end

  test "rejects a descending wave-dash same-season tail" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    assert %{coordinates: [], role: :unknown} =
             AnimeParser.parse("[Group] Show S01E12~E01 [1080p]", context)
  end

  test "does not read a wave-dash-glued resolution token as a same-season episode tail" do
    context = %{kind: :series, titles: ["Show"], year: 2020}

    assert %{coordinates: [%{scheme: "standard", values: ["S01E01"]}], role: :story} =
             AnimeParser.parse("[Group] Show S01E01~1080p", context)
  end

  test "a deobfuscated SABnzbd .cinder-<uuid> suffix does not change parsed anime coordinates (issue #127)" do
    # PR #124 renames the SABnzbd job (and the deobfuscated video) to
    # "<title>.cinder-<uuid>"; an absolute-numbered release must resolve identically
    # once that suffix is appended.
    context = %{kind: :series, titles: ["One Piece"], year: 1999}
    base = AnimeParser.parse("[Fansub] One Piece - 1122 [1080p]", context)

    suffixed =
      AnimeParser.parse(
        "[Fansub] One Piece - 1122 [1080p].cinder-a1b2c3d4-e5f6-47a8-89b0-c1d2e3f4a5b6",
        context
      )

    suffixed_with_extension =
      AnimeParser.parse(
        "[Fansub] One Piece - 1122 [1080p].cinder-a1b2c3d4-e5f6-47a8-89b0-c1d2e3f4a5b6.mkv",
        context
      )

    assert base == suffixed
    assert base == suffixed_with_extension
  end

  defp assert_season_one_range(title, context) do
    expected = Enum.map(1..26, &"S01E#{String.pad_leading(Integer.to_string(&1), 2, "0")}")
    parsed = AnimeParser.parse(title, context)

    assert match?(
             %{role: :story, group: "X", coordinates: [%{scheme: "standard", values: ^expected}]},
             parsed
           ),
           "#{title}: #{inspect(parsed)}"
  end

  defp atomize_kind(%{"kind" => kind} = context) do
    %{
      kind: if(kind == "movie", do: :movie, else: :series),
      titles: context["titles"],
      year: context["year"]
    }
  end

  defp coordinates_for_fixture(coordinates) do
    Enum.map(coordinates, fn coordinate ->
      %{"scheme" => coordinate.scheme, "values" => coordinate.values}
    end)
  end
end
