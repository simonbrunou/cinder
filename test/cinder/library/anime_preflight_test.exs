defmodule Cinder.Library.AnimePreflightTest do
  use ExUnit.Case, async: true

  alias Cinder.Catalog.{Episode, TitleAlias}
  alias Cinder.Library.AnimePreflight

  @fixture_path "test/support/fixtures/anime/import-v1.json"
  @external_resource @fixture_path
  @corpus @fixture_path |> File.read!() |> Jason.decode!()
  # ponytail: snapshot version 1 (never-shipped legacy format) has no runtime path anymore;
  # its two fixture cases stay in the shared fixture file but are excluded here. The grab-local
  # manual-override/correction workflow was deleted too (replaced by a plain hold + operator
  # retry); "manual-ignored-extra"/"override-success"/"override-conflict" exist only to exercise
  # that override input, and "inventory-mutation" only reaches its expected outcome via a stale
  # override — they stay in the fixture file but are excluded here since `AnimePreflight.run/3`
  # no longer takes overrides at all.
  @override_only_cases ~w(manual-ignored-extra override-success override-conflict inventory-mutation)
  @cases Enum.reject(
           @corpus["cases"],
           &(&1["snapshot_version"] == 1 or &1["id"] in @override_only_cases)
         )

  assert @corpus["version"] == 1
  assert length(@cases) == 16

  for fixture <- @cases do
    test fixture["id"] do
      fixture = unquote(Macro.escape(fixture))
      expected = fixture["expected"]

      assert Enum.sort(fixture["files"]) ==
               fixture["inventory"] |> Enum.map(& &1["relative_path"]) |> Enum.sort()

      assert fixture["authoritative_episode_ids"] == Enum.map(fixture["episodes"], & &1["id"])

      case expected["status"] do
        "resolved" ->
          assert {:ok, result} = run_fixture(fixture)
          assert assignment_map(result.assignments) == expected["assignments"]
          assert result.decisions == expected["decisions"]
          assert Jason.encode(result) |> elem(0) == :ok

        "needs_mapping" ->
          assert {:needs_mapping, result} = run_fixture(fixture)
          assert result.issue["reason"] == expected["reason"]
          assert result.issue == expected["issue"]
          assert result.decisions == expected["decisions"]
          assert Jason.encode(result) |> elem(0) == :ok
      end

      paths = Enum.map(expected["decisions"]["files"], & &1["relative_path"])
      assert paths == Enum.sort(paths)
    end
  end

  test "resolved decisions expose parser and resolver evidence without source paths" do
    fixture = Enum.find(@cases, &(&1["id"] == "single-standard"))

    assert {:ok, %{decisions: decisions} = result} = run_fixture(fixture)
    assert [%{"parsed" => parsed, "evidence" => evidence}] = decisions["files"]
    assert Map.keys(parsed) |> Enum.sort() == ~w(coordinates group role)
    assert [%{"resolver" => %{"matches" => [_]}}] = evidence["resolutions"]

    json = Jason.encode!(result)
    refute json =~ "absolute_path"
    refute json =~ "source_path"
    refute json =~ fixture["absolute_download_root"]
  end

  describe "lone-file release inference (issue #123)" do
    test "recognized no-coordinate titles and metadata preserve lone-file release inference" do
      checksum_paths =
        for width <- [8, 32, 40, 64] do
          "Show [#{String.pad_trailing("E03", width, "A")}].mkv"
        end

      cases =
        [
          {"11.22.63.mkv", "11.22.63"},
          {"Show [23.976 fps].mkv", "Show"},
          {"Show [5.1CH].mkv", "Show"},
          {"Show [2021.03.05].mkv", "Show"},
          {"Show [2021.03].mkv", "Show"},
          {"Show [H 264].mkv", "Show"},
          {"Show.cinder-a1b2c3d4-e5f6-47a8-89b0-c1d2e3f4a5b6.mkv", "Show"}
        ] ++ Enum.map(checksum_paths, &{&1, "Show"})

      for snapshot_version <- [2, 3], {relative_path, title} <- cases do
        parser_context = %{"title" => title, "aliases" => [], "year" => 2021}

        parser_context =
          if snapshot_version == 3,
            do:
              Map.merge(parser_context, %{
                "blocked_titles" => [],
                "allow_unscoped_standard" => false
              }),
            else: parser_context

        fixture = %{
          "snapshot_version" => snapshot_version,
          "parser_context" => parser_context,
          "mappings" => [
            %{
              "identity" => %{
                "source" => "cinder",
                "scheme" => "standard",
                "namespace" => "canonical",
                "canonical_value" => "S01E01"
              },
              "precedence" => "curated",
              "episode_ids" => [101],
              "evidence" => nil
            }
          ],
          "inventory" => [
            %{
              "relative_path" => relative_path,
              "size" => 1000,
              "major_device" => 1,
              "inode" => 200,
              "mtime" => 100
            }
          ],
          "episodes" => [%{"id" => 101, "season_number" => 1, "episode_number" => 1}]
        }

        assert {:ok, result} = run_fixture(fixture)
        assert assignment_map(result.assignments) == %{relative_path => [101]}

        assert [%{"source" => "release_inference"}] = result.decisions["files"]
      end
    end

    test "malformed and blocked coordinate evidence can never fall back to lone-file inference" do
      cases = [
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02-E03.mkv", []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01(E02).mkv", []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-S1000E01.mkv", []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02 x264E03.mkv",
         []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02 x264S01E03.mkv",
         []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02 CRC32E03.mkv",
         []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02 AV1E03.mkv", []},
        {%{"title" => "Show", "aliases" => [], "year" => 2020}, "Show S01E01-E02 WEBE03.mkv", []},
        # #2090: an episode number in Arabic-Indic digits names an episode the parser cannot read.
        {%{"title" => "Cowboy Bebop", "aliases" => [], "year" => 1998},
         "[X] Cowboy Bebop - ٠١ [1080p].mkv", []},
        {%{"title" => "Cowboy Bebop", "aliases" => [], "year" => 1998},
         "[X] Cowboy Bebop - ٠٠٠١ [1080p].mkv", []},
        {%{
           "title" => "Foo",
           "aliases" => [],
           "blocked_titles" => ["Foo"],
           "year" => 2020
         }, "Foo 2 - 05.mkv", []},
        {%{
           "title" => "Show",
           "aliases" => [],
           "blocked_titles" => ["Foo"],
           "year" => 2020
         }, "Foo 2 - 05.mkv", []},
        {%{
           "title" => "Foo",
           "aliases" => [],
           "blocked_titles" => ["Foo"],
           "year" => 2020
         }, "Foo 2 OVA.mkv",
         [
           %{
             "identity" => %{
               "source" => "cinder",
               "scheme" => "typed_special",
               "namespace" => "canonical",
               "canonical_value" => "OVA"
             },
             "precedence" => "manual",
             "episode_ids" => [101],
             "evidence" => nil
           }
         ]}
      ]

      for {parser_context, relative_path, mappings} <- cases do
        fixture = %{
          "snapshot_version" =>
            if(Map.has_key?(parser_context, "blocked_titles"), do: 3, else: 2),
          "parser_context" => parser_context,
          "mappings" => mappings,
          "inventory" => [
            %{
              "relative_path" => relative_path,
              "size" => 1000,
              "major_device" => 1,
              "inode" => 200,
              "mtime" => 100
            }
          ],
          "episodes" => [%{"id" => 101, "season_number" => 1, "episode_number" => 1}]
        }

        assert {:needs_mapping, result} = run_fixture(fixture)
        assert result.issue["reason"] == "unresolved_file"
        assert result.issue["relative_paths"] == [relative_path]
      end
    end
  end

  describe "snapshot-keyed lone-file inference (issue #126)" do
    test "a snapshot reserving two episodes still holds when live episodes have shrunk to one" do
      fixture = %{
        "snapshot_version" => 2,
        "parser_context" => %{"title" => "Frieren", "aliases" => [], "year" => 2023},
        "mappings" => [],
        "reserved_episode_ids" => [101, 102],
        "inventory" => [
          %{
            "relative_path" => "cinder-a1b2c3d4e5f6.mkv",
            "size" => 1000,
            "major_device" => 1,
            "inode" => 200,
            "mtime" => 100
          }
        ],
        "episodes" => [%{"id" => 101, "season_number" => 1, "episode_number" => 1}]
      }

      assert {:needs_mapping, result} = run_fixture(fixture)
      assert result.issue["reason"] == "reserved_set_divergence"
      assert result.issue["candidate_episode_ids"] == [102]
    end
  end

  describe "sample/preview file semantics (issue #125)" do
    # A Unicode space delimits the token as a dot does (#1452). The last case is over 100 MiB and
    # at most a tenth the size of the main file, so the size ratio alone lets it count.
    for {label, sample, size} <- [
          {"a dot", "abc123.sample.mkv", 40 * 1024 * 1024},
          {"a no-break space (#1452)", "abc123\u{a0}sample.mkv", 40 * 1024 * 1024},
          {"an ideographic space (#1452)", "abc123\u{3000}sample.mkv", 40 * 1024 * 1024},
          {"an ideographic space, over 100 MiB (#1452)", "abc123\u{3000}sample.mkv",
           120 * 1024 * 1024}
        ] do
      test "a sample whose token follows #{label} beside a main file is ignored, letting lone-file inference import the main file" do
        sample = unquote(sample)

        fixture = %{
          "snapshot_version" => 2,
          "parser_context" => %{"title" => "Frieren", "aliases" => [], "year" => 2023},
          "mappings" => [],
          "inventory" => [
            %{
              "relative_path" => "abc123.mkv",
              "size" => 1_400_000_000,
              "major_device" => 1,
              "inode" => 200,
              "mtime" => 100
            },
            %{
              "relative_path" => sample,
              "size" => unquote(size),
              "major_device" => 1,
              "inode" => 201,
              "mtime" => 100
            }
          ],
          "episodes" => [%{"id" => 101, "season_number" => 1, "episode_number" => 1}]
        }

        assert {:ok, result} = run_fixture(fixture)
        assert assignment_map(result.assignments) == %{"abc123.mkv" => [101]}

        decisions = Map.new(result.decisions["files"], &{&1["relative_path"], &1})
        assert decisions[sample]["ignored"] == true
        assert decisions[sample]["evidence"]["resolution"] == "sample_ignored"
        assert decisions["abc123.mkv"]["source"] == "release_inference"
      end
    end
  end

  describe "a film file beside a batch's episodes (#2110)" do
    # Prod's Cowboy Bebop batch `... - 01 ~ 26 + Movie ...`: 26 episode files and one film file.
    # Each row is {extra file, parser context overrides}. A film row is ignored once every
    # reserved episode has its file; a hold row keeps the grab on `unresolved_file`.
    @film_rows [
      {"[YakuboEncodes] Cowboy Bebop - Movie [BD 1080p].mkv", %{}},
      {"[YakuboEncodes] Cowboy Bebop The Movie - Knockin' on Heaven's Door [BD 1080p].mkv", %{}},
      {"Movie/[YakuboEncodes] Cowboy Bebop Tengoku no Tobira [BD 1080p].mkv", %{}},
      {"Cowboy.Bebop.The.Movie.2001.1080p.BluRay.x264.mkv", %{}},
      {"[YakuboEncodes] Cowboy Bebop - Film [BD 1080p].mkv", %{}},
      {"[X] Gekijouban Cowboy Bebop [BD 1080p].mkv", %{}},
      {"劇場版 カウボーイビバップ 天国の扉.mkv", %{"aliases" => ["カウボーイビバップ"]}},
      {"Cowboy Bebop - Movie \xFF.mkv", %{}}
    ]

    @hold_rows [
      # No title.
      {"junk.mkv", %{}},
      {"Movie/junk.mkv", %{}},
      {"[YakuboEncodes] Other Show - Movie [BD 1080p].mkv", %{}},
      # A blank title after separators matches no name.
      {"[YakuboEncodes] Other Show - Movie [BD 1080p].mkv", %{"aliases" => ["-"]}},
      # Title, no film word.
      {"[YakuboEncodes] Cowboy Bebop - Extras [BD 1080p].mkv", %{}},
      # A folder named like the batch is no film folder.
      {"[YakuboEncodes] Cowboy Bebop 01~26 + Movie/[YakuboEncodes] Cowboy Bebop - Extras.mkv",
       %{}},
      # The film word only inside an alias.
      {"[YakuboEncodes] Cowboy Bebop The Movie [BD 1080p].mkv",
       %{"aliases" => ["Cowboy Bebop The Movie"]}},
      # A coordinate no mapping reads, a coordinate the parser cannot read, a blocked title. The
      # parser sets `blocked_coordinate` only with `invalid_coordinate`, so only the blocked check
      # has no row of its own; `- Movie 27` carries `invalid_coordinate` alone.
      {"[YakuboEncodes] Cowboy Bebop - 27 Movie [BD 1080p].mkv", %{}},
      {"[YakuboEncodes] Cowboy Bebop - Movie 27 [BD 1080p].mkv", %{}},
      {"[YakuboEncodes] Cowboy Bebop 2 - Movie [BD 1080p].mkv",
       %{"blocked_titles" => ["Cowboy Bebop 2"]}}
    ]

    for {extra, overrides} <- @film_rows do
      test "26 episode files and #{inspect(extra)} assign the episodes and ignore the film" do
        extra = unquote(extra)
        fixture = bebop_fixture(1..26, extra, unquote(Macro.escape(overrides)))

        assert {:ok, result} = run_fixture(fixture)
        assert length(result.assignments) == 26
        refute Enum.any?(result.assignments, &(&1.relative_path == extra))

        film = Enum.find(result.decisions["files"], &(&1["relative_path"] == extra))
        assert film["ignored"] == true
        assert film["episode_ids"] == []
        assert film["evidence"] == %{"resolution" => "film_extra"}
      end
    end

    for {extra, overrides} <- @hold_rows do
      test "26 episode files and #{inspect(extra)} under #{inspect(overrides)} hold on the extra" do
        extra = unquote(extra)
        fixture = bebop_fixture(1..26, extra, unquote(Macro.escape(overrides)))

        assert {:needs_mapping, result} = run_fixture(fixture)
        assert result.issue["reason"] == "unresolved_file"
        assert result.issue["relative_paths"] == [extra]
      end
    end

    test "a film file holds while a reserved episode has no file" do
      extra = "[YakuboEncodes] Cowboy Bebop - Movie [BD 1080p].mkv"
      fixture = bebop_fixture(1..26, extra, %{}, 1..25)

      assert {:needs_mapping, result} = run_fixture(fixture)
      assert result.issue["reason"] == "unresolved_file"
      assert result.issue["relative_paths"] == [extra]
    end

    test "lone-file inference still gives a film-named lone file the one reserved episode" do
      extra = "[YakuboEncodes] Cowboy Bebop - Movie [BD 1080p].mkv"
      fixture = bebop_fixture(1..1, extra, %{}, [])

      assert {:ok, result} = run_fixture(fixture)
      assert assignment_map(result.assignments) == %{extra => [1001]}
      assert [%{"source" => "release_inference", "ignored" => false}] = result.decisions["files"]
    end

    test "an NCOP file that names a film keeps the parser's extra evidence" do
      extra = "[YakuboEncodes] Cowboy Bebop - Movie NCOP [BD 1080p].mkv"

      assert {:ok, result} = run_fixture(bebop_fixture(1..26, extra, %{}))
      assert length(result.assignments) == 26
      ncop = Enum.find(result.decisions["files"], &(&1["relative_path"] == extra))
      assert ncop["ignored"] == true
      assert ncop["evidence"] == %{"evidence" => %{"parser" => "anime_v1"}, "role" => "extra"}
    end

    test "a file named only by a series title that holds Movie stays unresolved" do
      extra = "[YakuboEncodes] Bebop the Movie [BD 1080p].mkv"
      fixture = bebop_fixture(1..26, extra, %{"title" => "Bebop the Movie"})

      assert {:needs_mapping, result} = run_fixture(fixture)
      assert result.issue["reason"] == "unresolved_file"
      assert result.issue["relative_paths"] == [extra]
    end
  end

  test "historical frozen replay preserves typed specials for numeric titles and dates" do
    fixture = %{
      "snapshot_version" => 2,
      "parser_context" => %{"title" => "Show", "aliases" => [], "year" => 2020},
      "mappings" => [
        %{
          "identity" => %{
            "source" => "fixture",
            "scheme" => "typed_special",
            "namespace" => "main",
            "canonical_value" => "OVA:1"
          },
          "precedence" => "curated",
          "episode_ids" => [11],
          "evidence" => nil
        }
      ],
      "inventory" => [
        %{
          "relative_path" => "Show OVA 1.mkv",
          "size" => 1000,
          "major_device" => 1,
          "inode" => 201,
          "mtime" => 100
        }
      ],
      "episodes" => [%{"id" => 11, "season_number" => 0, "episode_number" => 1}]
    }

    for {relative_path, canonical_title} <- [
          {"11.22.63 OVA 1.mkv", "11.22.63"},
          {"Show [2021.03.05] OVA 1.mkv", "Show"},
          {"3-2-1 Penguins! OVA 1.mkv", "3-2-1 Penguins!"}
        ] do
      compatible_fixture =
        fixture
        |> put_in(["parser_context", "title"], canonical_title)
        |> put_in(["inventory", Access.at(0), "relative_path"], relative_path)

      assert {:ok, result} = run_fixture(compatible_fixture)
      assert result.assignments == [%{relative_path: relative_path, episode_ids: [11]}]
    end
  end

  test "frozen replay honors a canonical title blocker from the bounded parser context" do
    fixture = %{
      "snapshot_version" => 3,
      "parser_context" => %{
        "title" => "Foo",
        "aliases" => ["A1", "A2", "A3", "A4", "A5", "A6", "A7"],
        "blocked_titles" => ["Foo"],
        "year" => 2020
      },
      "mappings" =>
        Enum.map(2..5, fn episode_number ->
          %{
            "identity" => %{
              "source" => "fixture",
              "scheme" => "absolute",
              "namespace" => "main",
              "canonical_value" => Integer.to_string(episode_number)
            },
            "episode_ids" => [episode_number],
            "precedence" => "manual",
            "evidence" => %{"kind" => "fixture"}
          }
        end),
      "reserved_episode_ids" => [2, 3, 4, 5],
      "episodes" =>
        Enum.map(2..5, fn episode_number ->
          %{
            "id" => episode_number,
            "season_number" => 0,
            "episode_number" => episode_number,
            "title" => "Episode #{episode_number}"
          }
        end),
      "inventory" => [
        %{
          "relative_path" => "[DB] Foo 2 - 05 [1080p].mkv",
          "extension" => ".mkv",
          "size" => 100,
          "sha256" => String.duplicate("a", 64)
        }
      ],
      "expected_inventory_paths" => ["[DB] Foo 2 - 05 [1080p].mkv"]
    }

    assert {:needs_mapping, result} = run_fixture(fixture)
    assert result.issue["reason"] == "unresolved_file"

    downgraded = update_in(fixture["parser_context"], &Map.delete(&1, "blocked_titles"))
    assert {:needs_mapping, downgraded_result} = run_fixture(downgraded)
    assert downgraded_result.issue["reason"] == "invalid_snapshot"

    standard_extension =
      fixture
      |> Map.put("reserved_episode_ids", [2])
      |> Map.put("episodes", [hd(fixture["episodes"])])
      |> Map.update!("mappings", fn mappings ->
        Enum.filter(mappings, &(&1["episode_ids"] == [2])) ++
          [
            %{
              "identity" => %{
                "source" => "cinder",
                "scheme" => "standard",
                "namespace" => "canonical",
                "canonical_value" => "S01E02"
              },
              "episode_ids" => [2],
              "precedence" => "manual",
              "evidence" => %{"kind" => "canonical_standard"}
            }
          ]
      end)
      |> put_in(
        ["inventory"],
        [
          %{
            "relative_path" => "[DB] Foo - The Arc S01E02 [1080p].mkv",
            "extension" => ".mkv",
            "size" => 100,
            "sha256" => String.duplicate("b", 64)
          }
        ]
      )

    assert {:needs_mapping, extension_result} = run_fixture(standard_extension)
    assert extension_result.issue["reason"] == "unresolved_file"
  end

  describe "arc filenames with underscore separators (#2219)" do
    @hana "[a-s_subs]_hanamonogatari_-_01_-_part_1_of_5__pball_[1080p_bd-rip][308FE44C].mkv"
    @koyomi "[a-s_subs]_koyomimonogatari_-_01_-_koyomi_stone__pball_[1080p_bd-rip][1983D052].mkv"

    for {arc, season, first, count, template} <- [
          {"Hanamonogatari", 6, 13, 5, @hana},
          {"Koyomimonogatari", 11, 22, 12, @koyomi}
        ] do
      test "#{arc} uses frozen scene season #{season} for all #{count} files in reverse order" do
        paths = arc_paths(unquote(template), unquote(count))
        first = unquote(first)
        fixture = arc_fixture(unquote(arc), unquote(season), first, paths)
        assert {:ok, result} = run_fixture(update_in(fixture["inventory"], &Enum.reverse/1))
        expected = Map.new(Enum.with_index(paths, first), fn {path, id} -> {path, [id]} end)
        assert assignment_map(result.assignments) == expected

        assert length(result.decisions["files"]) == length(paths)

        for file <- result.decisions["files"] do
          assert %{"source" => "automatic", "parsed" => %{"group" => "a-s_subs"}} = file
        end
      end
    end

    for label <-
          ~w(part_2_of_5 part_1_of_6 part_1_of_5_02 02 title_S06E02 part_two_of_five part_II_of_V part_1_of_5_recap) do
      test "episode 01 with #{label} holds the batch" do
        [_ | rest] = arc_paths(@hana, 5)
        path = String.replace(@hana, "part_1_of_5", unquote(label))
        fixture = arc_fixture("Hanamonogatari", 6, 13, [path | rest])
        assert {:needs_mapping, result} = run_fixture(fixture)
        assert %{"reason" => "unresolved_file", "relative_paths" => [^path]} = result.issue
      end
    end

    for label <- ~w(recap koyomi_RECAP) do
      test "#{label} cannot stand for Koyomimonogatari episode 01" do
        path = String.replace(@koyomi, "koyomi_stone", unquote(label))
        fixture = arc_fixture("Koyomimonogatari", 11, 22, [path])
        assert {:needs_mapping, result} = run_fixture(fixture)
        assert %{"reason" => "unresolved_file", "relative_paths" => [^path]} = result.issue
      end
    end

    test "an episode number in the group position conflicts with episode 01" do
      [_ | rest] = arc_paths(@hana, 5)
      path = String.replace(@hana, "[a-s_subs]", "[S06E02]")
      fixture = arc_fixture("Hanamonogatari", 6, 13, [path | rest])
      assert {:needs_mapping, result} = run_fixture(fixture)
      assert %{"reason" => "unresolved_file", "relative_paths" => [^path]} = result.issue
    end

    for label <- ~w(part_1_of_1 part_1_of_2) do
      test "a lone episode with #{label} stays unresolved" do
        path = String.replace(@hana, "part_1_of_5", unquote(label))

        assert {:needs_mapping, result} =
                 run_fixture(arc_fixture("Hanamonogatari", 6, 13, [path]))

        assert result.issue["reason"] == "unresolved_file"
      end
    end

    test "part 6 of 5 holds even when the grab maps scene episode 06" do
      paths = List.delete_at(arc_paths(@hana, 6), 4)
      fixture = arc_fixture("Hanamonogatari", 6, 13, paths)

      fixture =
        put_in(fixture, ["mappings", Access.at(4), "identity", "canonical_value"], "S06E06")

      path = List.last(paths)

      assert {:needs_mapping, result} = run_fixture(fixture)
      assert %{"reason" => "unresolved_file", "relative_paths" => [^path]} = result.issue

      ordinary = String.replace(path, "part_6_of_5", "finale")

      assert {:ok, _} =
               run_fixture(
                 put_in(fixture, ["inventory", Access.at(4), "relative_path"], ordinary)
               )
    end

    test "a blocked arc stays unresolved" do
      fixture = arc_fixture("Koyomimonogatari", 11, 22, [@koyomi])
      assert {:ok, _} = run_fixture(fixture)
      blocked = put_in(fixture["parser_context"]["blocked_titles"], ["Koyomimonogatari"])
      assert {:needs_mapping, result} = run_fixture(blocked)
      assert result.issue["reason"] == "unresolved_file"
    end

    test "an alias without scene scope cannot borrow an absolute mapping" do
      context = %{"aliases" => ["Koyomimonogatari"]}
      ordinary = "Koyomimonogatari - 01.mkv"
      assert {:ok, _} = run_fixture(bebop_fixture([1], ordinary, context, []))
      assert {:needs_mapping, result} = run_fixture(bebop_fixture([1], @koyomi, context, []))
      assert result.issue["reason"] == "unresolved_file"
    end

    test "two files for the same scene episode hold the batch" do
      paths = [@koyomi, String.replace(@koyomi, "stone", "flower")]
      fixture = arc_fixture("Koyomimonogatari", 11, 22, paths)
      assert {:needs_mapping, result} = run_fixture(fixture)
      assert result.issue["reason"] == "duplicate_episode_assignment"
    end
  end

  defp arc_paths(template, count) do
    for n <- 1..count do
      number = String.pad_leading(Integer.to_string(n), 2, "0")

      template
      |> String.replace("_01_", "_#{number}_")
      |> String.replace("part_1_", "part_#{n}_")
    end
  end

  defp arc_fixture(arc, season, first, paths) do
    scope = %{"source" => "tmdb", "namespace" => "author-order"}
    files = Enum.with_index(paths, 1)

    %{
      "snapshot_version" => 3,
      "parser_context" => %{
        "title" => "Monogatari",
        "year" => 2009,
        "aliases" => [arc],
        "blocked_titles" => ["Monogatari"],
        "scene_titles" => [Map.merge(scope, %{"title" => arc, "season" => season})]
      },
      "mappings" =>
        for {_, n} <- files do
          code = Episode.code(season, n)

          %{
            "identity" => Map.merge(scope, %{"scheme" => "scene", "canonical_value" => code}),
            "scope_title" => arc,
            "precedence" => "inferred",
            "episode_ids" => [first + n - 1],
            "evidence" => nil
          }
        end,
      "episodes" =>
        for {_, n} <- files do
          %{"id" => first + n - 1, "season_number" => 0, "episode_number" => first + n - 1}
        end,
      "inventory" =>
        for {path, n} <- files do
          %{
            "relative_path" => path,
            "size" => 1000,
            "major_device" => 1,
            "inode" => n,
            "mtime" => 100
          }
        end
    }
  end

  test "frozen replay rejects a scoped range that crosses into another subgroup title" do
    fixture = %{
      "snapshot_version" => 2,
      "parser_context" => %{
        "title" => "Show",
        "aliases" => ["Arc A"],
        "scene_titles" => [
          %{
            "title" => "Arc A",
            "season" => 11,
            "source" => "tmdb",
            "namespace" => "author-order"
          }
        ],
        "year" => 2020
      },
      "mappings" => [
        %{
          "identity" => %{
            "source" => "tmdb",
            "scheme" => "scene",
            "namespace" => "author-order",
            "canonical_value" => "S11E01"
          },
          "precedence" => "inferred",
          "scope_title" => "Arc A",
          "episode_ids" => [1],
          "evidence" => nil
        },
        %{
          "identity" => %{
            "source" => "tmdb",
            "scheme" => "scene",
            "namespace" => "author-order",
            "canonical_value" => "S11E02"
          },
          "precedence" => "inferred",
          "scope_title" => "Arc B",
          "episode_ids" => [2],
          "evidence" => nil
        }
      ],
      "inventory" => [
        %{
          "relative_path" => "Arc A 01-02.mkv",
          "size" => 1000,
          "major_device" => 1,
          "inode" => 200,
          "mtime" => 100
        }
      ],
      "episodes" => [
        %{"id" => 1, "season_number" => 0, "episode_number" => 1},
        %{"id" => 2, "season_number" => 0, "episode_number" => 2}
      ]
    }

    assert {:needs_mapping, result} = run_fixture(fixture)
    assert result.issue["reason"] == "invalid_snapshot"

    safe_fixture =
      put_in(
        fixture,
        ["mappings"],
        Enum.map(fixture["mappings"], &Map.put(&1, "scope_title", "Arc A"))
      )

    for relative_path <- [
          "Arc A 01-02-03.mkv",
          "Arc A 01-02--03.mkv",
          "Arc A 01-02-2020-03.mkv",
          "Arc A 01-02-1080p-03.mkv",
          "Arc A 01-02.03.mkv",
          "Arc A 01-02+03.mkv",
          "Arc A 01-02,03.mkv",
          "Arc A 01-02 WEB,03.mkv",
          "Arc A 01-02 WEB 03.mkv",
          "Arc A 01-02−03.mkv"
        ] do
      chained_fixture =
        put_in(safe_fixture, ["inventory", Access.at(0), "relative_path"], relative_path)

      assert {:needs_mapping, chained_result} = run_fixture(chained_fixture)
      assert chained_result.issue["reason"] == "unresolved_file"
    end

    uuid_fixture =
      put_in(
        safe_fixture,
        ["inventory", Access.at(0), "relative_path"],
        "Arc A 01-02.cinder-a1b2c3d4-e5f6-47a8-89b0-c1d2e3f4a5b6.mkv"
      )

    assert {:ok, %{assignments: [%{episode_ids: [1, 2]}]}} = run_fixture(uuid_fixture)

    malicious_mapping = %{
      "identity" => %{
        "source" => "tmdb",
        "scheme" => "scene",
        "namespace" => "author-order",
        "canonical_value" => "S11E03"
      },
      "precedence" => "inferred",
      "scope_title" => "Arc B",
      "episode_ids" => [3],
      "evidence" => nil
    }

    malicious_fixture =
      safe_fixture
      |> update_in(["mappings"], &(&1 ++ [malicious_mapping]))
      |> update_in(
        ["episodes"],
        &(&1 ++ [%{"id" => 3, "season_number" => 0, "episode_number" => 3}])
      )
      |> put_in(
        ["inventory", Access.at(0), "relative_path"],
        "Arc A 01-02-S11E03.mkv"
      )

    assert {:needs_mapping, malicious_result} = run_fixture(malicious_fixture)
    assert malicious_result.issue["reason"] == "invalid_snapshot"
  end

  # Season 1's episodes as #1953 maps them: absolute `n` is episode `n`, ids 1001 up. The files
  # are named by the parser context's title; `file_numbers` picks which episodes have one.
  defp bebop_fixture(reserved, extra, overrides, file_numbers \\ nil) do
    parser_context =
      Map.merge(
        %{"title" => "Cowboy Bebop", "aliases" => [], "blocked_titles" => [], "year" => 1998},
        overrides
      )

    episode_files =
      for n <- file_numbers || reserved do
        number = n |> Integer.to_string() |> String.pad_leading(2, "0")
        "[YakuboEncodes] #{parser_context["title"]} - #{number} [BD 1080p].mkv"
      end

    %{
      "snapshot_version" => 3,
      "parser_context" => parser_context,
      "mappings" =>
        Enum.map(reserved, fn n ->
          %{
            "identity" => %{
              "source" => "cinder",
              "scheme" => "absolute",
              "namespace" => "single_season",
              "canonical_value" => Integer.to_string(n)
            },
            "precedence" => "inferred",
            "episode_ids" => [1000 + n],
            "evidence" => %{"kind" => "single_season_absolute"}
          }
        end),
      "inventory" =>
        (episode_files ++ [extra])
        |> Enum.with_index()
        |> Enum.map(fn {path, index} ->
          %{
            "relative_path" => path,
            "size" => 1_000_000_000,
            "major_device" => 1,
            "inode" => 300 + index,
            "mtime" => 100
          }
        end),
      "episodes" =>
        Enum.map(reserved, &%{"id" => 1000 + &1, "season_number" => 1, "episode_number" => &1})
    }
  end

  defp snapshot_from_fixture(fixture) do
    reserved_ids =
      fixture["reserved_episode_ids"] || Enum.map(fixture["episodes"], & &1["id"])

    parser_context = fixture["parser_context"]
    legacy_context? = Map.keys(parser_context) |> Enum.sort() == ["aliases", "title", "year"]
    version = if fixture["snapshot_version"] == 2 and legacy_context?, do: 2, else: 3

    parser_context =
      if version == 3 do
        parser_context
        |> maybe_add_v3_blocked_titles(fixture["snapshot_version"])
        |> Map.put_new("allow_unscoped_standard", false)
      else
        parser_context
      end

    {mappings, selected_mappings} =
      mappings_with_reservation_authority(fixture["mappings"], reserved_ids)

    selected_values = Enum.map(selected_mappings, &selected_value/1)

    %{
      "version" => version,
      "parser_context" => parser_context,
      "mappings" => mappings,
      "reserved_episode_ids" => reserved_ids,
      "release" => %{
        "coordinates" => Enum.map(selected_values, &selected_coordinate/1)
      },
      "selected_resolution" => %{
        "episode_ids" => reserved_ids,
        "values" => selected_values
      }
    }
  end

  defp maybe_add_v3_blocked_titles(context, 2), do: Map.put_new(context, "blocked_titles", [])
  defp maybe_add_v3_blocked_titles(context, _version), do: context

  defp mappings_with_reservation_authority(mappings, reserved_ids) do
    {mappings, selected} =
      Enum.reduce(reserved_ids, {mappings, []}, fn episode_id, {all, selected} ->
        mapping =
          Enum.find(all, &(&1["episode_ids"] == [episode_id])) || reservation_mapping(episode_id)

        all = if mapping in all, do: all, else: all ++ [mapping]
        {all, selected ++ [mapping]}
      end)

    {mappings, selected}
  end

  defp reservation_mapping(episode_id) do
    %{
      "identity" => %{
        "source" => "fixture",
        "scheme" => "reservation",
        "namespace" => "canonical",
        "canonical_value" => "episode-#{episode_id}"
      },
      "precedence" => "curated",
      "episode_ids" => [episode_id],
      "evidence" => nil
    }
  end

  defp selected_value(mapping) do
    identity = mapping["identity"]

    %{
      "scheme" => identity["scheme"],
      "canonical_value" => identity["canonical_value"],
      "episode_ids" => mapping["episode_ids"],
      "precedence" => mapping["precedence"],
      "mapping_identities" => [identity]
    }
    |> maybe_put_selected_scope(mapping)
  end

  defp selected_coordinate(value) do
    %{"scheme" => value["scheme"], "values" => [value["canonical_value"]]}
    |> maybe_put_selected_scope(value)
  end

  defp maybe_put_selected_scope(value, %{"scope_title" => title, "identity" => identity}) do
    Map.merge(value, %{
      "source" => identity["source"],
      "namespace" => identity["namespace"],
      "scope_title" => TitleAlias.normalize(title)
    })
  end

  defp maybe_put_selected_scope(value, %{"scope_title" => title} = source) do
    Map.merge(value, %{
      "source" => source["source"],
      "namespace" => source["namespace"],
      "scope_title" => TitleAlias.normalize(title)
    })
  end

  defp maybe_put_selected_scope(value, _source), do: value

  defp run_fixture(fixture) do
    snapshot = snapshot_from_fixture(fixture)

    inventory =
      Enum.map(fixture["inventory"], fn entry ->
        %{
          relative_path: entry["relative_path"],
          identity: %{
            size: entry["size"],
            major_device: entry["major_device"],
            inode: entry["inode"],
            mtime: entry["mtime"]
          }
        }
      end)

    episodes =
      Enum.map(fixture["episodes"], fn episode ->
        %{
          id: episode["id"],
          season_number: episode["season_number"],
          episode_number: episode["episode_number"]
        }
      end)

    AnimePreflight.run(snapshot, inventory, episodes)
  end

  defp assignment_map(assignments) do
    Map.new(assignments, &{&1.relative_path, &1.episode_ids})
  end
end
