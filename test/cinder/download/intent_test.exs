defmodule Cinder.Download.IntentTest do
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.IndexerStubs, only: [anime_sweep_pick: 4]

  alias Cinder.Acquisition.Release
  alias Cinder.Catalog
  alias Cinder.Catalog.{Grab, Movie, MovieLifecycle}
  alias Cinder.Download
  alias Cinder.Download.Intent
  alias Cinder.Download.IntentEpisode
  alias Cinder.Repo

  import Cinder.CatalogFixtures
  import Cinder.PollerHelpers, only: [poll_until: 2]

  setup :set_mox_global
  setup :verify_on_exit!

  test "policy reservation validates the exact bounded v1 document and keeps it immutable" do
    title = "[SubsPlease] Show [1080p]"
    snapshot = release_policy_snapshot(title)

    attrs = %{
      operation_key: Ecto.UUID.generate(),
      kind: :movie,
      target_id: 42,
      episode_ids: [],
      protocol: :torrent,
      release: %{"title" => title},
      status: :reserved,
      release_policy_snapshot: snapshot
    }

    assert Intent.reservation_changeset(%Intent{}, attrs).valid?

    invalid = [
      Map.put(snapshot, "version", 2),
      Map.put(snapshot, "required_audio_languages", "ja"),
      Map.put(snapshot, "required_embedded_subtitle_languages", "fr"),
      Map.put(snapshot, "required_audio_languages", [""]),
      Map.put(snapshot, "required_audio_languages", [42]),
      Map.put(snapshot, "required_audio_languages", ["JA"]),
      Map.put(snapshot, "required_audio_languages", ["ja", "ja"]),
      Map.put(snapshot, "release_group", " SubsPlease "),
      Map.put(snapshot, "release_group", 42),
      Map.put(snapshot, "release_title", "Another.Release"),
      Map.put(snapshot, "provenance", %{"source" => "settings"})
    ]

    for malformed <- invalid do
      refute Intent.reservation_changeset(
               %Intent{},
               %{attrs | release_policy_snapshot: malformed}
             ).valid?
    end

    assert {:ok, intent} = %Intent{} |> Intent.reservation_changeset(attrs) |> Repo.insert()

    ignored = Intent.changeset(intent, %{release_policy_snapshot: nil})
    refute get_change(ignored, :release_policy_snapshot)
    assert {:ok, unchanged} = Repo.update(ignored)
    assert unchanged.release_policy_snapshot == snapshot

    immutable =
      Intent.reservation_changeset(unchanged, %{release_policy_snapshot: snapshot})

    assert "is immutable" in errors_on(immutable).release_policy_snapshot
  end

  test "direct incomplete episodic intent is rejected before restart reconciliation client I/O" do
    series = series_fixture(%{monitor_strategy: :all})
    episode = episode_fixture(season_fixture(series))

    assert_invalid_episode_intent_rejected([episode.id, -1], [episode])
  end

  test "reservation rejects mismatched markers and malformed snapshots explicitly" do
    fixture = anime_reservation_fixture()

    assert {:error, :invalid_mapping_snapshot} =
             Download.reserve_intent(%{
               kind: :season_pack,
               target_id: fixture.first.id,
               episode_ids: [fixture.first.id, fixture.second.id],
               protocol: :torrent,
               release: %{fixture.release | mapping_snapshot: nil},
               mapping_snapshot: fixture.snapshot
             })

    assert {:error, :invalid_mapping_snapshot} =
             Download.reserve_intent(%{
               kind: :season_pack,
               target_id: fixture.first.id,
               episode_ids: [fixture.first.id, fixture.second.id],
               protocol: :torrent,
               release: fixture.release,
               mapping_snapshot: nil
             })

    for {label, invalid} <- invalid_snapshots(fixture.snapshot) do
      marked = %{fixture.release | mapping_snapshot: invalid}

      reserved =
        Download.reserve_intent(%{
          kind: :season_pack,
          target_id: fixture.first.id,
          episode_ids: [fixture.first.id, fixture.second.id],
          protocol: :torrent,
          release: marked,
          mapping_snapshot: invalid
        })

      assert match?({:error, :invalid_mapping_snapshot}, reserved),
             "#{label}: #{inspect(reserved)}"
    end

    movie = movie_fixture()

    assert {:error, :invalid_mapping_snapshot} =
             Download.reserve_intent(%{
               kind: :movie,
               target_id: movie.id,
               episode_ids: [],
               protocol: :torrent,
               release: fixture.release,
               mapping_snapshot: fixture.snapshot
             })

    assert Repo.aggregate(Intent, :count) == 0
    assert Repo.aggregate(IntentEpisode, :count) == 0
  end

  test "reservation rejects invalid version-two parser contexts" do
    fixture = anime_reservation_fixture()

    snapshot =
      fixture.snapshot
      |> Map.put("version", 2)
      |> Map.put("parser_context", %{
        "title" => "Frieren",
        "aliases" => [],
        "year" => 2023
      })

    for invalid_context <- [
          nil,
          %{},
          %{"title" => "", "aliases" => [], "year" => 2023},
          %{"title" => "Frieren", "aliases" => [42], "year" => 2023},
          %{"title" => "Frieren", "aliases" => List.duplicate("alias", 8), "year" => 2023},
          %{"title" => "Frieren", "aliases" => [], "year" => "2023"},
          %{"title" => "Frieren", "aliases" => [], "scene_titles" => "bad", "year" => 2023},
          %{
            "title" => "Frieren",
            "aliases" => ["Frozen Alias"],
            "scene_titles" => [%{"title" => "Frozen Alias", "season" => 2}],
            "year" => 2023
          },
          %{
            "title" => "Frieren",
            "aliases" => ["Frozen Alias"],
            "scene_titles" => [
              %{
                "title" => "Unknown Arc",
                "season" => 2,
                "source" => "tmdb",
                "namespace" => "seasons-group"
              }
            ],
            "year" => 2023
          },
          %{
            "title" => "Frieren",
            "aliases" => ["Frozen Alias"],
            "scene_titles" => [
              %{
                "title" => "Frozen Alias",
                "season" => -1,
                "source" => "tmdb",
                "namespace" => "seasons-group"
              }
            ],
            "year" => 2023
          },
          %{
            "title" => "Frieren",
            "aliases" => ["Frieren"],
            "scene_titles" => [
              %{
                "title" => "Frieren",
                "season" => 2,
                "source" => "tmdb",
                "namespace" => "seasons-group"
              }
            ],
            "year" => 2023
          },
          %{
            "title" => "Frieren",
            "aliases" => ["Frozen Alias"],
            "scene_titles" => [
              %{
                "title" => "Frozen Alias",
                "season" => 2,
                "source" => "tmdb",
                "namespace" => "seasons-group"
              },
              %{
                "title" => "frozen alias",
                "season" => 2,
                "source" => "tmdb",
                "namespace" => "seasons-group"
              }
            ],
            "year" => 2023
          }
        ] do
      attrs =
        valid_anime_intent_attrs(fixture, put_in(snapshot["parser_context"], invalid_context))

      refute Intent.reservation_changeset(%Intent{}, attrs).valid?
    end
  end

  test "movie attach stores policy with remote ownership and stale status stores neither" do
    snapshot = release_policy_snapshot("[SubsPlease] Movie [1080p]")

    release = %Release{
      title: snapshot["release_title"],
      download_url: "magnet:?policy-atomic-movie",
      protocol: :torrent,
      release_policy_snapshot: snapshot
    }

    movie = movie_fixture()

    assert {:ok, intent} =
             reserve_marked_movie_intent(movie, release, snapshot, "hash-policy-atomic-movie")

    assert {:ok, %Movie{} = downloading} = Download.reconcile_intent(intent)
    assert downloading.download_id == "hash-policy-atomic-movie"
    assert downloading.release_policy_snapshot == snapshot

    cancelled = movie_fixture()

    assert {:ok, stale} =
             reserve_marked_movie_intent(cancelled, release, snapshot, "hash-policy-stale-movie")

    assert {:ok, _cancelled} = seed_movie_state(cancelled, %{status: :cancelled})

    expect(Cinder.Download.ClientMock, :remove, fn "hash-policy-stale-movie", _opts -> :ok end)

    assert {:error, :stale_target} = Download.reconcile_intent(stale)
    refute Repo.get!(Movie, cancelled.id).release_policy_snapshot
    refute Repo.get(Intent, stale.id)
  end

  test "source-origin provenance survives durable reservation and submission" do
    movie = movie_fixture(%{status: :searching})

    release = %Release{
      title: "Movie.1080p.WEB-GRP",
      download_url: "http://prowlarr:9696/download/1",
      download_url_origin: "http://prowlarr:9696",
      protocol: :torrent
    }

    assert {:ok, intent} = reserve_movie_intent(movie.id, release)
    assert intent.release["download_url_origin"] == "http://prowlarr:9696"

    expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)

    expect(Cinder.Download.ClientMock, :add, fn submitted, _opts ->
      assert submitted.download_url_origin == "http://prowlarr:9696"
      {:ok, "hash-provenance"}
    end)

    assert {:ok, %{download_id: "hash-provenance"}} = Download.reconcile_intent(intent)
  end

  test "concurrent reservations reject overlapping TV episode assignments" do
    series = series_fixture(%{monitor_strategy: :all})
    season = season_fixture(series)
    e1 = episode_fixture(season, %{episode_number: 1})
    e2 = episode_fixture(season, %{episode_number: 2})
    e3 = episode_fixture(season, %{episode_number: 3})

    results =
      concurrently(
        fn -> reserve_episode_intent([e1.id, e2.id], release("Pack.A")) end,
        fn -> reserve_episode_intent([e2.id, e3.id], release("Pack.B")) end
      )

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :download_intent_busy})) == 1
    assert Repo.aggregate(IntentEpisode, :count) == 2
  end

  # Only a hand-edited row holds these: `reserve_intent/1` always stores a non-empty Base64 link.
  # Before #1698 nil and 42 raised FunctionClauseError and "" raised MatchError.
  for {label, stored} <- [{"a nil", nil}, {"an empty", ""}, {"a non-text", 42}] do
    test "#{label} stored link releases a pre-submission intent with no add" do
      assert_link_releases_intent(unquote(stored))
    end
  end

  defp assert_link_releases_intent(stored) do
    movie = movie_fixture(%{status: :searching})
    {:ok, intent} = reserve_movie_intent(movie.id)
    release = Map.put(intent.release, "download_url_ciphertext", stored)
    intent = intent |> Intent.changeset(%{release: release}) |> Repo.update!()
    assert Repo.get!(Intent, intent.id).release["download_url_ciphertext"] == stored

    test_pid = self()
    expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _ -> :not_found end)

    stub(Cinder.Download.ClientMock, :add, fn _release, _opts ->
      send(test_pid, :client_add)
      {:ok, "remote"}
    end)

    assert {:error, :invalid_intent_release} = Download.reconcile_intent(intent)
    refute Repo.get(Intent, intent.id)
    refute_received :client_add
  end

  test "the exhausting movie retry generation atomically becomes its cleanup carrier" do
    Cinder.TestNotifier.subscribe()
    Catalog.subscribe()

    movie = movie_fixture(%{status: :searching})
    {:ok, movie} = seed_movie_state(movie, %{status: :searching, search_attempts: 9})
    {:ok, intent} = reserve_movie_intent(movie.id)

    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _ -> {:error, :timeout} end)

    assert {:error, :timeout} = Download.reconcile_intent(intent)

    assert %{status: :search_failed, search_attempts: 9} =
             Repo.get!(Cinder.Catalog.Movie, movie.id)

    cleanup = Repo.get!(Intent, intent.id)
    assert cleanup.status == :cleanup_pending
    assert cleanup.operation_key == intent.operation_key

    assert_receive {:movie_updated, %{id: movie_id, status: :search_failed}}
    assert_receive {:notify, {:movie_failed, %{id: ^movie_id, status: :search_failed}, :timeout}}
    assert movie_id == movie.id
  end

  test "cancellation racing a submission fences it before add or attachment" do
    movie = movie_fixture(%{status: :searching})
    actor = Cinder.AccountsFixtures.admin_fixture()
    {:ok, intent} = reserve_movie_intent(movie.id)
    parent = self()

    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _ ->
      send(parent, {:lookup_blocked, self()})
      receive do: (:continue -> :not_found)
    end)

    submit = Task.async(fn -> Download.reconcile_intent(intent) end)
    assert_receive {:lookup_blocked, lookup_pid}
    cancel = Task.async(fn -> MovieLifecycle.cancel(movie, actor) end)
    Process.sleep(25)
    send(lookup_pid, :continue)

    assert {:error, :stale_target} = Task.await(submit)
    assert {:ok, %Cinder.Catalog.Movie{status: :cancelled}} = Task.await(cancel)
  end

  test "series cancellation commits unmonitoring before cleanup and preserves a crashed fence" do
    series = series_fixture(%{monitor_strategy: :all})
    season = season_fixture(series)
    episode = episode_fixture(season)
    actor = Cinder.AccountsFixtures.admin_fixture()
    {:ok, intent} = reserve_episode_intent([episode.id], release("Show.Cancel"))

    intent =
      intent
      |> Intent.changeset(%{status: :submitted, remote_id: "hash-tv-fence"})
      |> Repo.update!()

    {:ok, calls} = Agent.start_link(fn -> 0 end)
    parent = self()

    stub(Cinder.Download.ClientMock, :remove, fn _id, _opts ->
      send(
        parent,
        {:remove_observed_episode, Repo.get!(Cinder.Catalog.Episode, episode.id).monitored}
      )

      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 -> Process.exit(self(), :kill)
        _ -> :ok
      end
    end)

    {pid, ref} = spawn_monitor(fn -> Catalog.cancel_series(series, actor) end)
    assert_receive {:remove_observed_episode, false}
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert Repo.get!(Intent, intent.id).status == :cleanup_pending

    assert :ok = Download.reconcile_pending_intents([:episode, :season_pack])
    refute Repo.get(Intent, intent.id)
  end

  test "an accepted movie submission racing cancellation is removed without attachment" do
    movie = movie_fixture(%{status: :searching})
    actor = Cinder.AccountsFixtures.admin_fixture()
    {:ok, intent} = reserve_movie_intent(movie.id)
    parent = self()

    expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _ -> :not_found end)

    expect(Cinder.Download.ClientMock, :add, fn _release, _opts ->
      send(parent, {:movie_remote_accepted, self()})
      receive do: (:return_remote -> {:ok, "hash-racing-cancel"})
    end)

    expect(Cinder.Download.ClientMock, :remove, fn "hash-racing-cancel", _opts -> :ok end)

    submit = Task.async(fn -> Download.reconcile_intent(intent) end)
    assert_receive {:movie_remote_accepted, add_pid}
    cancel = Task.async(fn -> MovieLifecycle.cancel(movie, actor) end)

    poll_until(fn -> Repo.get!(Cinder.Catalog.Movie, movie.id).status == :cancelled end,
      timeout: 10_000
    )

    send(add_pid, :return_remote)

    assert {:ok, :removed} = Task.await(submit)
    assert {:ok, %Cinder.Catalog.Movie{status: :cancelled}} = Task.await(cancel)
    refute Repo.get(Intent, intent.id)
    assert Repo.get!(Cinder.Catalog.Movie, movie.id).download_id == nil
  end

  test "a sweep-style intent cannot become an upgrade after its episode gains a file" do
    series = series_fixture(%{monitor_strategy: :all})
    episode = episode_fixture(season_fixture(series))
    {:ok, intent} = reserve_episode_intent([episode.id], release("Show.Auto"))

    assert {:ok, available} =
             Catalog.transition_episode(episode, %{file_path: "/library/Show.S01E01.mkv"})

    assert Catalog.episode_state(available) == :available
    assert {:error, :stale_target} = Download.reconcile_intent(intent)
    assert Repo.all(Grab) == []
    refute Repo.get(Intent, intent.id)
    assert Repo.reload!(episode).grab_id == nil
  end

  defp reserve_movie_intent(movie_id, chosen \\ release("Movie")) do
    Download.reserve_intent(%{
      kind: :movie,
      target_id: movie_id,
      episode_ids: [],
      protocol: :torrent,
      release: chosen
    })
  end

  defp anime_reservation_fixture do
    # original_language/preferred_language satisfy a dub/dual-mode global default (some callers
    # override the global Anime audio mode for the duration of their test).
    series =
      series_fixture(%{
        monitor_strategy: :all,
        media_profile: :anime,
        original_language: "ja",
        preferred_language: "french"
      })

    season = season_fixture(series)
    first = episode_fixture(season, episode_number: 1)
    second = episode_fixture(season, episode_number: 2)

    coordinate =
      episode_coordinate_fixture(
        series,
        %{
          source: "manual",
          scheme: "absolute",
          namespace: "manual",
          canonical_value: "1-2",
          precedence: :manual
        },
        [first.id, second.id]
      )

    context = Catalog.anime_series_acquisition_context(series)

    candidate = %Release{
      title: "[Group] Show S01E01-S01E02 [1080p]",
      size: 4_000_000_000,
      download_url: "magnet:?xt=urn:btih:anime-snapshot",
      protocol: :torrent,
      resolution: "1080p"
    }

    assert {:ok, %{assignments: [assignment]}} =
             anime_sweep_pick([candidate], context, [first.id, second.id], [])

    %{
      series: series,
      first: first,
      second: second,
      coordinate: coordinate,
      release: assignment.release,
      snapshot: assignment.mapping_snapshot
    }
  end

  defp reserve_marked_movie_intent(movie, release, snapshot, remote_id) do
    with {:ok, intent} <-
           Download.reserve_intent(%{
             kind: :movie,
             target_id: movie.id,
             episode_ids: [],
             protocol: release.protocol,
             release: release,
             release_policy_snapshot: snapshot
           }) do
      {:ok,
       intent
       |> Intent.changeset(%{status: :submitted, remote_id: remote_id})
       |> Repo.update!()}
    end
  end

  defp assert_invalid_episode_intent_rejected(episode_ids, episodes) do
    chosen = release("Direct.Invalid.Episodes")

    assert {:ok, intent} =
             Download.reserve_intent(%{
               kind: :season_pack,
               target_id: hd(episode_ids),
               episode_ids: episode_ids,
               protocol: chosen.protocol,
               release: chosen
             })

    calls = start_supervised!({Agent, fn -> 0 end})

    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _operation_key ->
      Agent.update(calls, &(&1 + 1))
      :not_found
    end)

    stub(Cinder.Download.ClientMock, :add, fn _release, _opts ->
      Agent.update(calls, &(&1 + 1))
      {:ok, "hash-invalid-episodic-intent"}
    end)

    assert {:error, :episode_series_mismatch} = Download.reconcile_intent(Repo.reload!(intent))

    assert Agent.get(calls, & &1) == 0
    refute Repo.get(Intent, intent.id)
    assert Repo.aggregate(Grab, :count) == 0
    Enum.each(episodes, &refute(Repo.reload!(&1).grab_id))
  end

  defp release_policy_snapshot(title) do
    %{
      "version" => 1,
      "required_audio_languages" => ["ja", "fr"],
      "required_embedded_subtitle_languages" => ["fr"],
      "release_group" => "subsplease",
      "release_title" => title
    }
  end

  defp valid_anime_intent_attrs(fixture, mapping_snapshot) do
    %{
      operation_key: Ecto.UUID.generate(),
      kind: :season_pack,
      target_id: fixture.first.id,
      episode_ids: [fixture.first.id, fixture.second.id],
      protocol: :torrent,
      release: %{"title" => fixture.release.title},
      status: :reserved,
      mapping_snapshot: mapping_snapshot
    }
  end

  defp invalid_snapshots(snapshot) do
    first_value = get_in(snapshot, ["selected_resolution", "values", Access.at(0)])
    second_value = get_in(snapshot, ["selected_resolution", "values", Access.at(1)])
    first_identity = hd(first_value["mapping_identities"])

    [
      {"reserved ID mismatch",
       put_in(snapshot, ["reserved_episode_ids"], [hd(snapshot["reserved_episode_ids"])])},
      {"non-integer reserved ID", put_in(snapshot, ["reserved_episode_ids"], ["bad"])},
      {"non-map selected value", put_in(snapshot, ["selected_resolution", "values"], ["bad"])},
      {"empty mapping identity references",
       update_selected_value(snapshot, 0, &Map.put(&1, "mapping_identities", []))},
      {"missing mapping identity reference",
       update_selected_value(snapshot, 0, fn value ->
         Map.put(value, "mapping_identities", [%{first_identity | "source" => "missing"}])
       end)},
      {"duplicate mapping identity references",
       update_selected_value(snapshot, 0, fn value ->
         Map.put(value, "mapping_identities", [first_identity, first_identity])
       end)},
      {"mapping without reserved intersection",
       update_in(snapshot, ["mappings"], fn mappings ->
         mappings ++
           [
             %{
               "identity" => %{
                 "source" => "bad",
                 "scheme" => "absolute",
                 "namespace" => "bad",
                 "canonical_value" => "99"
               },
               "precedence" => "manual",
               "episode_ids" => [999],
               "evidence" => %{}
             }
           ]
       end)},
      {"missing closure coverage", put_in(snapshot, ["mappings"], [hd(snapshot["mappings"])])},
      {"selected scheme mismatch",
       update_selected_value(snapshot, 0, &Map.put(&1, "scheme", "absolute"))},
      {"selected ordered ID mismatch",
       update_selected_value(
         snapshot,
         0,
         &Map.put(&1, "episode_ids", second_value["episode_ids"])
       )},
      {"omitted parsed coordinate value",
       put_in(snapshot, ["selected_resolution", "values"], [first_value])},
      {"duplicated selected coordinate value",
       put_in(
         snapshot,
         ["selected_resolution", "values"],
         [first_value, first_value, second_value]
       )},
      {"selected coordinate absent from release",
       update_selected_value(snapshot, 0, &Map.put(&1, "canonical_value", "S09E09"))},
      {"selected episode concatenation mismatch",
       put_in(
         snapshot,
         ["selected_resolution", "episode_ids"],
         Enum.reverse(snapshot["selected_resolution"]["episode_ids"])
       )}
    ]
  end

  defp update_selected_value(snapshot, index, fun) do
    update_in(snapshot, ["selected_resolution", "values"], fn values ->
      List.update_at(values, index, fun)
    end)
  end

  defp reserve_episode_intent(episode_ids, chosen) do
    Download.reserve_intent(%{
      kind: if(length(episode_ids) == 1, do: :episode, else: :season_pack),
      target_id: hd(episode_ids),
      episode_ids: episode_ids,
      protocol: :torrent,
      release: chosen
    })
  end

  defp release(title),
    do: %Release{title: title, download_url: "magnet:?xt=urn:btih:#{title}", protocol: :torrent}

  defp concurrently(first, second) do
    parent = self()
    second = second || first

    tasks =
      for fun <- [first, second] do
        Task.async(fn ->
          send(parent, {:ready, self()})
          receive do: (:go -> fun.())
        end)
      end

    pids =
      for _ <- 1..2,
          do:
            (
              assert_receive {:ready, pid}
              pid
            )

    Enum.each(pids, &send(&1, :go))
    Enum.map(tasks, &Task.await/1)
  end
end
