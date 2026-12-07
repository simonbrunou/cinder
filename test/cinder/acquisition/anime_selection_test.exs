defmodule Cinder.Acquisition.AnimeSelectionTest do
  use ExUnit.Case, async: true

  import Mox
  import Cinder.AnimeFixtures, only: [neutral_anime_policy: 1]
  import Cinder.IndexerStubs, only: [anime_sweep_pick: 4]

  alias Cinder.Acquisition.Anime
  alias Cinder.Acquisition.IndexerMock
  alias Cinder.Acquisition.Release
  alias Cinder.Download.Intent

  @fixture_path "test/support/fixtures/anime/acquisition-v1.json"
  @preferences_fixture_path "test/support/fixtures/anime/preferences-v1.json"

  setup :verify_on_exit!

  setup_all do
    fixture = @fixture_path |> File.read!() |> Jason.decode!()
    preferences_fixture = @preferences_fixture_path |> File.read!() |> Jason.decode!()
    assert fixture["version"] == 1
    assert preferences_fixture["version"] == 1

    %{
      cases: fixture["selection_cases"],
      preference_cases: preferences_fixture["cases"]
    }
  end

  test "satisfies every versioned stable-ID selection case", %{cases: cases} do
    for selection_case <- cases do
      result =
        anime_sweep_pick(
          Enum.map(selection_case["candidates"], &release_from_fixture/1),
          context_from_fixture(selection_case["context"]),
          selection_case["wanted_episode_ids"],
          opts_from_fixture(selection_case["opts"] || %{})
        )

      assert result_for_fixture(result) == selection_case["expect"], selection_case["id"]
    end
  end

  test "an omitted over-limit canonical title blocks numeric parsing through a retained prefix" do
    canonical_title = "Foo 2 " <> String.duplicate("x", 195)

    context =
      absolute_context(1..2)
      |> Map.put(:title, canonical_title)
      |> Map.put(:aliases, [%{title: "Foo", kind: :alternative, precedence: :manual}])

    # The indexer reports the series' TVDB id, so the search hands the name to the judge (#699).
    release =
      Release.new(raw("#{canonical_title} [1080p]", "over-limit-canonical-prefix", tvdb_id: 99))

    assert length(String.codepoints(canonical_title)) == 201
    assert :no_match = anime_sweep_pick([release], context, [2], [])

    assert [%Release{mapping_snapshot: nil, resolved_episode_ids: nil}] =
             Anime.episode_candidates([release], context, [2])
  end

  test "manual typed-special resolution declines an empty bounded parser snapshot" do
    context = %{
      kind: :series,
      title: String.duplicate("x", 201),
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      episodes: [episode(11, 0, 2)],
      mappings: [mapping("fixture", "typed_special", "main", "OVA:2", [11])]
    }

    release = Release.new(raw("OVA 2 [1080p]", "typed-special-without-title"))

    assert [%Release{mapping_snapshot: nil, resolved_episode_ids: nil}] =
             Anime.episode_candidates([release], context, [11])
  end

  test "automatic and manual standard selection preserve bounded metadata and checksums" do
    context = simple_standard_context()

    metadata =
      [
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
        "2021.03",
        "H 264",
        "H 265"
      ] ++ Enum.map([8, 32, 40, 64], &String.pad_trailing("E03", &1, "A"))

    for metadata <- metadata do
      release = Release.new(raw("Show S01E01 [#{metadata}] [1080p]", metadata))

      assert {:ok, %{assignments: [%{mapping_snapshot: snapshot}]}} =
               anime_sweep_pick([release], context, [11], [])

      assert Intent.valid_mapping_snapshot?(snapshot, :episode, [11])

      assert [%Release{mapping_snapshot: manual_snapshot, resolved_episode_ids: [11]}] =
               Anime.episode_candidates([release], context, [11])

      assert Intent.valid_mapping_snapshot?(manual_snapshot, :episode, [11])
    end
  end

  test "a batch named with Nyaa.si's inserted S01 before its range resolves to season 1 (#1951)" do
    context = %{
      simple_standard_context()
      | episodes: [episode(11, 1, 1), episode(12, 1, 2)],
        mappings: [
          mapping("cinder", "standard", "canonical", "S01E01", [11]),
          mapping("cinder", "standard", "canonical", "S01E02", [12])
        ]
    }

    release = Release.new(raw("[Erai-raws] Show S01  - 01 ~ 02 [1080p][BATCH]", "batch"))

    assert [%Release{role: :story, resolved_episode_ids: [11, 12]}] =
             Anime.episode_candidates([release], context, [11, 12])
  end

  test "manual typed-special selection preserves numeric titles and dates" do
    cases = [
      {"11.22.63 OVA 1 [1080p].mkv", "11.22.63"},
      {"Show [2021.03.05] OVA 1 [1080p].mkv", "Show"},
      {"3-2-1 Penguins! OVA 1 [1080p].mkv", "3-2-1 Penguins!"}
    ]

    for {title, canonical_title} <- cases do
      context = %{
        kind: :series,
        title: canonical_title,
        year: 2020,
        tvdb_id: 99,
        aliases: [],
        episodes: [episode(11, 0, 1)],
        mappings: [mapping("fixture", "typed_special", "main", "OVA:1", [11])]
      }

      release = Release.new(raw(title, title))

      assert [%Release{mapping_snapshot: manual_snapshot, resolved_episode_ids: [11]}] =
               Anime.episode_candidates([release], context, [11])

      assert Intent.valid_mapping_snapshot?(manual_snapshot, :episode, [11])
    end
  end

  test "automatic selection returns no match when snapshot validation drops every assignment" do
    over_limit_scope = String.duplicate("x", 201)

    context = %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      scene_titles: [],
      episodes: [episode(11, 1, 1), episode(12, 1, 2)],
      mappings: [
        mapping("tmdb", "scene", "selected-order", "S01E01", [11], :manual)
        |> Map.put(:scope_title, over_limit_scope),
        mapping("tmdb", "scene", "selected-order", "S01E02", [12], :manual)
        |> Map.put(:scope_title, over_limit_scope),
        mapping("fixture", "absolute", "main", "1", [11], :inferred)
      ]
    }

    release = Release.new(raw("Show S01E01 [1080p]", "invalid-generated-snapshot"))
    safe = Release.new(raw("Show - 1 [720p]", "valid-lower-ranked-snapshot"))

    assert length(String.codepoints(over_limit_scope)) == 201
    assert :no_match = anime_sweep_pick([release], context, [11], [])

    assert {:ok, %{assignments: [%{release: selected}]}} =
             anime_sweep_pick([safe], context, [11], [])

    assert selected.download_url == "valid-lower-ranked-snapshot"

    assert {:ok, %{assignments: [%{release: selected}]}} =
             anime_sweep_pick([release, safe], context, [11], [])

    assert selected.download_url == "valid-lower-ranked-snapshot"

    assert [%Release{mapping_snapshot: nil, resolved_episode_ids: nil}] =
             Anime.episode_candidates([release], context, [11])

    now = ~U[2026-08-05 12:00:00Z]

    unsafe_preferred =
      Release.new(raw("[Trusted] Show S01E01 [1080p]", "unsafe-preferred"))

    safe_delayed =
      Release.new(raw("[Other] Show - 1 [720p]", "safe-delayed", published_at: now))

    unsafe_delayed =
      Release.new(
        raw("[Other] Show S01E01 [1080p]", "unsafe-delayed",
          published_at: DateTime.add(now, -1000, :second)
        )
      )

    unsafe_bridge =
      Release.new(
        raw("[Other] Show S01E01-E02 [1080p]", "unsafe-delayed-bridge",
          published_at: DateTime.add(now, -1000, :second)
        )
      )

    selection_opts = [
      anime_policy: policy(preferred_groups: ["trusted"], group_fallback_delay: 3600),
      now: now
    ]

    assert :no_match = anime_sweep_pick([unsafe_delayed], context, [11], selection_opts)
    assert :no_match = anime_sweep_pick([unsafe_bridge], context, [11, 12], selection_opts)

    assert {:waiting_for_preferred_group, %{episode_ids: [11], retry_at: retry_at}} =
             anime_sweep_pick([safe_delayed], context, [11], selection_opts)

    assert retry_at == DateTime.add(now, 3600, :second)

    assert {:waiting_for_preferred_group, %{episode_ids: [11], retry_at: ^retry_at}} =
             anime_sweep_pick(
               [unsafe_bridge, safe_delayed],
               context,
               [11, 12],
               selection_opts
             )

    assert {:waiting_for_preferred_group, %{episode_ids: [11], retry_at: ^retry_at}} =
             anime_sweep_pick(
               [unsafe_preferred, safe_delayed],
               context,
               [11],
               selection_opts
             )
  end

  # #317 took this release on the TVDB-scoped query alone. #699 reverses that on purpose: an
  # alternate title now needs the indexer to report the series' own TVDB id on the result, and
  # the parser still reads its exact coordinate.
  test "an ID-scoped result keeps an exact standard coordinate under an alternate title only with the series' TVDB id (#699)" do
    context = %{
      kind: :series,
      title: "Show",
      year: nil,
      tvdb_id: 99,
      aliases: [],
      episodes: [episode(11, 1, 1)],
      mappings: [mapping("cinder", "standard", "canonical", "S01E01", [11])]
    }

    id_release = fn tvdb_id ->
      Release.new(
        raw("86 Eighty-Six S01E01 [1080p]", "id-scoped-alternate",
          query_origins: [:id_scoped],
          tvdb_id: tvdb_id
        )
      )
    end

    assert :no_match = anime_sweep_pick([id_release.(nil)], context, [11], [])
    assert :no_match = anime_sweep_pick([id_release.(77)], context, [11], [])

    assert {:ok, %{assignments: [assignment]}} =
             anime_sweep_pick([id_release.(99)], context, [11], [])

    assert assignment.episode_ids == [11]
    assert assignment.mapping_snapshot["parser_context"]["allow_unscoped_standard"] == true
    assert Intent.valid_mapping_snapshot?(assignment.mapping_snapshot, :episode, [11])

    year_context = %{context | year: 2020}
    year_release = Release.new(raw("Show (2020) S01E01 [1080p]", "title-year"))

    assert {:ok, %{assignments: [%{episode_ids: [11]}]}} =
             anime_sweep_pick([year_release], year_context, [11], [])
  end

  test "selected assignments carry the same full-closure snapshot on both markers" do
    context = %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      episodes: [episode(11, 1, 1), episode(12, 1, 2), episode(13, 1, 3)],
      mappings: [
        mapping("cinder", "standard", "canonical", "S01E01", [11]),
        mapping("cinder", "standard", "canonical", "S01E02", [12]),
        mapping("fixture", "absolute", "combined", "1-3", [11, 12, 13])
      ]
    }

    release = Release.new(raw("[Group] Show S01E01-S01E02 [1080p]", "standard-pack"))

    assert {:ok, %{assignments: [assignment]}} =
             anime_sweep_pick([release], context, [11, 12], [])

    snapshot = assignment.mapping_snapshot

    assert snapshot["version"] == 3
    assert snapshot["reserved_episode_ids"] == [11, 12]
    assert snapshot["selected_resolution"]["episode_ids"] == [11, 12]
    assert Enum.any?(snapshot["mappings"], &(&1["episode_ids"] == [11, 12, 13]))
    assert assignment.release.mapping_snapshot == snapshot

    combining_over_limit = String.duplicate("a\u0301", 100) <> "a"

    for parser_context <- [
          Map.put(snapshot["parser_context"], "title", combining_over_limit),
          Map.put(snapshot["parser_context"], "aliases", [combining_over_limit]),
          Map.put(snapshot["parser_context"], "aliases", ["Duplicate", " duplicate "]),
          Map.put(snapshot["parser_context"], "blocked_titles", [combining_over_limit]),
          Map.put(snapshot["parser_context"], "allow_unscoped_standard", "yes")
        ] do
      refute Intent.valid_mapping_snapshot?(
               Map.put(snapshot, "parser_context", parser_context),
               :episode,
               [11, 12]
             )
    end

    [first_mapping | other_mappings] = snapshot["mappings"]

    overlong_scope_snapshot =
      Map.put(
        snapshot,
        "mappings",
        [Map.put(first_mapping, "scope_title", combining_over_limit) | other_mappings]
      )

    refute Intent.valid_mapping_snapshot?(overlong_scope_snapshot, :episode, [11, 12])

    long_alias = String.duplicate("é", 201)

    for aliases <- [[long_alias], ["Duplicate", " duplicate "]] do
      legacy = %{
        snapshot
        | "version" => 2,
          "parser_context" => %{"title" => "Show", "aliases" => aliases, "year" => 2020}
      }

      assert Intent.valid_mapping_snapshot?(legacy, :episode, [11, 12])
    end

    metadata_release =
      Release.new(raw("[Group] Show S01E01-E02 H.264 10-bit 24fps 2ch [1080p]", "metadata-pack"))

    assert {:ok, %{assignments: [%{episode_ids: [11, 12]}]}} =
             anime_sweep_pick([metadata_release], context, [11, 12], [])

    for {title, url} <- [
          {"[Group] Show S01E02-S01E01 [1080p]", "descending-standard-pack"},
          {"[Group] Show S01E01-E02-2020-E03 [1080p]", "year-laundered-standard-pack"},
          {"[Group] Show S01E01-E02-1080p-E03 [1080p]", "quality-laundered-standard-pack"},
          {"[Group] Show S01E01-E02 WEB S02E03 [1080p]", "space-laundered-standard-pack"},
          {"[Group] Show S01E01-E02 x264.E03 [1080p]", "dotted-standard-pack"},
          {"[Group] Show S01E01-E02 x264E03 [1080p]", "codec-standard-pack"},
          {"[Group] Show S01E01-E02 x264S01E03 [1080p]", "qualified-codec-standard-pack"},
          {"[Group] Show S01E01-E02 CRC32E03 [1080p]", "crc-standard-pack"},
          {"[Group] Show S01E01-E02 AV1E03 [1080p]", "av1-standard-pack"},
          {"[Group] Show S01E01-E02 WEBE03 [1080p]", "web-standard-pack"},
          {"[Group] Show S01E01-E02 1080pE03", "resolution-standard-pack"},
          {"[Group] Show S01E01-E02 10bitE03 [1080p]", "bit-standard-pack"},
          {"[Group] Show S01E01-E02 24fpsE03 [1080p]", "rate-standard-pack"},
          {"[Group] Show S01E01-E02 2chE03 [1080p]", "channels-standard-pack"}
        ] do
      malformed = Release.new(raw(title, url))
      assert :no_match = anime_sweep_pick([malformed], context, [11, 12], [])

      assert [%{resolved_episode_ids: nil, mapping_snapshot: nil}] =
               Anime.episode_candidates([malformed], context, [11, 12])
    end

    for {title, url} <- [
          {"[Group] Show S01E01(E02) [1080p]", "parenthesized-standard-tail"},
          {"[Group] Show S01E01-S1000E01 [1080p]", "over-width-standard-tail"}
        ] do
      malformed = Release.new(raw(title, url))
      assert :no_match = anime_sweep_pick([malformed], context, [11], [])

      assert [%{resolved_episode_ids: nil, mapping_snapshot: nil}] =
               Anime.episode_candidates([malformed], context, [11])
    end
  end

  test "snapshot builder freezes the exact complete Catalog mapping closure" do
    mappings = [
      mapping("cinder", "standard", "canonical", "S01E01", [11, 12]),
      mapping("fixture", "absolute", "main", "12", [12, 13]),
      mapping("fixture", "scene", "scene", "12", [11, 14]),
      mapping("provider", "provider", "group", "p12", [12, 15]),
      mapping("fixture", "absolute", "irrelevant", "99", [99])
    ]

    context = %{
      kind: :series,
      title: "Frieren: Beyond Journey's End",
      year: 2023,
      tvdb_id: 99,
      aliases: [%{title: "Sousou no Frieren"}, %{title: "葬送のフリーレン"}],
      episodes: [],
      mappings: mappings
    }

    selected_identity = hd(mappings).identity

    release = %Release{
      title: "[Group] Show S01E01 [1080p]",
      protocol: :torrent,
      group: "Group",
      coordinates: [%{scheme: "standard", values: ["S01E01"]}],
      resolved_episode_ids: [11, 12],
      resolution_evidence: [
        %{
          scheme: "standard",
          canonical_value: "S01E01",
          episode_ids: [11, 12],
          precedence: :manual,
          mapping_identities: [selected_identity]
        }
      ]
    }

    snapshot = Anime.build_mapping_snapshot(release, [11, 12], context)

    assert snapshot["version"] == 3

    assert snapshot["parser_context"] == %{
             "title" => "Frieren: Beyond Journey's End",
             "aliases" => ["Sousou no Frieren", "葬送のフリーレン"],
             "blocked_titles" => [],
             "allow_unscoped_standard" => false,
             "year" => 2023
           }

    assert snapshot["mappings"] == Enum.map(Enum.take(mappings, 4), &snapshot_mapping/1)

    legacy_snapshot =
      snapshot
      |> Map.put("version", 2)
      |> update_in(["parser_context"], &Map.delete(&1, "blocked_titles"))
      |> update_in(["parser_context"], &Map.delete(&1, "allow_unscoped_standard"))

    assert Intent.valid_mapping_snapshot?(legacy_snapshot, :season_pack, [11, 12])

    assert snapshot["selected_resolution"]["values"] == [
             %{
               "scheme" => "standard",
               "canonical_value" => "S01E01",
               "episode_ids" => [11, 12],
               "precedence" => "manual",
               "mapping_identities" => [stringify_identity(selected_identity)]
             }
           ]
  end

  test "snapshot-invalid delayed evidence cannot complete a partial search" do
    now = ~U[2026-08-05 12:00:00Z]
    over_limit_scope = String.duplicate("x", 201)

    context = %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      scene_titles: [],
      episodes: [episode(11, 1, 1)],
      mappings: [
        mapping("tmdb", "scene", "selected-order", "S01E01", [11], :manual)
        |> Map.put(:scope_title, over_limit_scope)
      ]
    }

    invalid_delayed =
      raw("[Other] Show S01E01 [1080p]", "invalid-delayed-search-result", published_at: now)

    expect(IndexerMock, :search_tv, fn 99, "Show", 1 -> {:error, :timeout} end)

    expect(IndexerMock, :search_tv_query, 2, fn _query, categories: [5070] ->
      {:ok, [invalid_delayed]}
    end)

    assert {:error, :incomplete_search} =
             Anime.best_episodes(IndexerMock, context, [11],
               anime_policy: policy(preferred_groups: ["trusted"], group_fallback_delay: 3600),
               now: now
             )
  end

  test "Anime movie selection applies the same hard policy without changing Standard scoring", %{
    preference_cases: cases
  } do
    blocked =
      Release.new(%{
        title: "[BadGroup] Suzume 2022 [1080p] [JA Audio] [FR Subs]",
        size: 2_000_000_000,
        download_url: "blocked-movie",
        published_at: ~U[2026-07-13 12:00:00Z]
      })

    preferred = preference_release(cases, "movie-preferred")

    policy =
      policy(
        required_audio_languages: ["ja"],
        embedded_subtitle_mode: :require,
        subtitle_languages: ["fr"],
        blocked_groups: ["badgroup"]
      )

    assert {:ok, %Release{title: "[SubsPlease] Suzume 2022 [1080p] [JA Audio] [FR Subs]"}} =
             Anime.select_movie(
               [blocked, preferred],
               anime_policy: policy
             )
  end

  test "undated candidates are automatic-omitted but manual-visible with exact stable IDs", %{
    preference_cases: cases
  } do
    release = preference_release(cases, "unknown-undated")
    context = preference_context()
    policy = policy(preferred_groups: ["subsplease"])
    opts = [anime_policy: policy]

    assert :no_match = anime_sweep_pick([release], context, [11, 12], opts)

    assert [manual] = Anime.episode_candidates([release], context, [11, 12])
    assert manual.resolved_episode_ids == [11, 12]
    assert manual.mapping_snapshot["version"] == 3
    assert manual.mapping_snapshot["reserved_episode_ids"] == [11, 12]

    invalid = %{
      release
      | title: "[Mystery] Frieren - 29 [1080p] invalid-date",
        published_at: "bad"
    }

    assert :no_match = anime_sweep_pick([invalid], context, [11, 12], opts)

    assert [%Release{title: title}] =
             Anime.episode_candidates([invalid], context, [11, 12])

    assert title =~ "invalid-date"
  end

  defp result_for_fixture(:no_match), do: %{"status" => "no_match", "assignments" => []}

  defp result_for_fixture({:ok, %{assignments: assignments}}) do
    %{
      "status" => "ok",
      "assignments" =>
        Enum.map(assignments, fn assignment ->
          %{"title" => assignment.release.title, "episode_ids" => assignment.episode_ids}
        end)
    }
  end

  defp context_from_fixture(context) do
    %{
      kind: :series,
      title: context["title"],
      year: context["year"],
      tvdb_id: context["tvdb_id"],
      aliases: [],
      episodes:
        Enum.map(context["episodes"], fn episode ->
          %{
            id: episode["id"],
            season_number: episode["season_number"],
            episode_number: episode["episode_number"]
          }
        end),
      mappings: Enum.map(context["mappings"], &mapping_from_fixture/1)
    }
  end

  defp mapping_from_fixture(mapping) do
    mapping(
      mapping["source"],
      mapping["scheme"],
      mapping["namespace"],
      mapping["canonical_value"],
      mapping["episode_ids"],
      String.to_existing_atom(mapping["precedence"])
    )
  end

  defp release_from_fixture(candidate) do
    candidate
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
    |> Map.update!(:protocol, &String.to_existing_atom/1)
    |> Release.new()
  end

  defp opts_from_fixture(opts) do
    Enum.map(opts, fn
      {"protocols", protocols} -> {:protocols, Enum.map(protocols, &String.to_existing_atom/1)}
      {key, value} -> {String.to_existing_atom(key), value}
    end)
  end

  defp simple_standard_context do
    %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      episodes: [episode(11, 1, 1)],
      mappings: [mapping("cinder", "standard", "canonical", "S01E01", [11])]
    }
  end

  defp absolute_context(range) do
    ids = Enum.to_list(range)

    %{
      kind: :series,
      title: "Show",
      year: 2020,
      tvdb_id: 99,
      aliases: [],
      episodes: Enum.map(ids, &episode(&1, 1, &1)),
      mappings: Enum.map(ids, &mapping("fixture", "absolute", "main", to_string(&1), [&1]))
    }
  end

  defp episode(id, season, number),
    do: %{id: id, season_number: season, episode_number: number}

  defp mapping(source, scheme, namespace, value, episode_ids, precedence \\ :manual) do
    %{
      identity: %{
        source: source,
        scheme: scheme,
        namespace: namespace,
        canonical_value: value
      },
      precedence: precedence,
      episode_ids: episode_ids,
      evidence: %{"kind" => "fixture"}
    }
  end

  defp raw(title, download_url, attrs \\ []) do
    Map.merge(
      %{
        title: title,
        size: 2_000_000_000,
        download_url: download_url,
        download_url_origin: nil,
        protocol: :torrent,
        category_ids: [],
        indexer_id: nil,
        published_at: nil
      },
      Map.new(attrs)
    )
  end

  defp preference_release(cases, id) do
    fixture_case = Enum.find(cases, &(&1["id"] == id))

    Release.new(%{
      title: fixture_case["title"],
      size: 2_000_000_000,
      download_url: id,
      protocol: :torrent,
      published_at: parse_datetime(fixture_case["published_at"])
    })
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(value) do
    {:ok, datetime, 0} = DateTime.from_iso8601(value)
    datetime
  end

  defp preference_context do
    %{
      kind: :series,
      title: "Frieren",
      year: 2023,
      tvdb_id: 99,
      aliases: [],
      episodes: [episode(11, 1, 29), episode(12, 0, 0)],
      mappings: [mapping("fixture", "absolute", "main", "29", [11, 12])]
    }
  end

  # The neutral policy with no group wait, unless a test sets one.
  defp policy(overrides), do: neutral_anime_policy([group_fallback_delay: 0] ++ overrides)

  defp snapshot_mapping(mapping) do
    %{
      "identity" => stringify_identity(mapping.identity),
      "precedence" => Atom.to_string(mapping.precedence),
      "episode_ids" => mapping.episode_ids,
      "evidence" => mapping.evidence
    }
  end

  defp stringify_identity(identity) do
    %{
      "source" => identity.source,
      "scheme" => identity.scheme,
      "namespace" => identity.namespace,
      "canonical_value" => identity.canonical_value
    }
  end
end
