defmodule Cinder.Subtitles.SweeperTest do
  # async: false — the test mutates the shared Cinder.Subtitles.Provider.OpenSubtitles config,
  # which would race the async open_subtitles_test.exs; set_mox_from_context then runs in global
  # mode (matching an async: false context), which the Sweeper's own GenServer process needs to
  # see the per-test Mox expectations set up here.
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Cinder.CatalogFixtures

  alias Cinder.Catalog.Identity
  alias Cinder.Repo
  alias Cinder.Subtitles.{Sweeper, SweepRun}

  setup :set_mox_from_context
  setup :verify_on_exit!

  # A poll stamps last-run into process-global :persistent_term (PollerSkeleton.status/0); erase it
  # so a recorded run can't bleed into another suite that reads Cinder.Jobs.statuses/0.
  setup do
    on_exit(fn -> :persistent_term.erase({Sweeper, :last_run}) end)
    :ok
  end

  setup do
    saved = Application.get_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, [])

    Application.put_env(
      :cinder,
      Cinder.Subtitles.Provider.OpenSubtitles,
      Keyword.put(saved, :languages, "en")
    )

    on_exit(fn ->
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, saved)
    end)

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)
    stub(Cinder.Library.FilesystemMock, :read, fn _ -> {:error, :enoent} end)
    stub(Cinder.Library.FilesystemMock, :write, fn _, _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :chmod, fn _, _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :rename, fn _, _ -> :ok end)

    :ok
  end

  test "poll/1 stops the tick when a download hits the daily quota (406)" do
    _a = movie_fixture(status: :available, file_path: "/lib/A/A.mkv", imdb_id: "tt1", tmdb_id: 1)
    _b = movie_fixture(status: :available, file_path: "/lib/B/B.mkv", imdb_id: "tt2", tmdb_id: 2)

    # Whichever movie is processed first: sidecar missing, search returns a candidate, download hits
    # quota → the sweep halts, so the OTHER movie is never searched. `expect(:search, 1, ...)` makes
    # a second search a verify failure, proving the halt regardless of DB row order.
    stub(Cinder.Library.FilesystemMock, :lstat, fn _ -> {:error, :enoent} end)

    Cinder.Subtitles.ProviderMock
    |> expect(:search, 1, fn _ ->
      {:ok,
       [
         %{
           file_id: 7,
           language: "en",
           downloads: 1,
           hearing_impaired: false,
           ai_translated: false
         }
       ]}
    end)
    |> expect(:download, 1, fn 7 -> {:error, :quota_exceeded} end)

    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_quota_test})
    assert :ok = Sweeper.poll(pid)
  end

  test "poll/1 is a no-op when no languages are configured" do
    Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "")
    _m = movie_fixture(status: :available, file_path: "/lib/M/M.mkv", imdb_id: "tt1", tmdb_id: 1)
    # No FilesystemMock/ProviderMock expectations at all.
    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_test})
    assert :ok = Sweeper.poll(pid)
  end

  # Issue #143: an A6 episode-group series is scene-numbered on the provider (OpenSubtitles), so
  # the subtitle search must query the scene {season, episode}, not TMDB's canonical number, or it
  # silently misses everything. Frieren-shaped: TMDB S01E29 = scene S02E01.
  test "episode sweep queries the provider with an episode's scene numbering when mapped" do
    parent = self()
    series = series_fixture(tmdb_id: 209_867)
    season = season_fixture(series, %{season_number: 1})
    episode = episode_fixture(season, %{episode_number: 29, file_path: "/lib/F/S01E29.mkv"})

    {:ok, _} =
      Identity.replace_provider_coordinates(series, "tmdb", "group-frieren", "scene", [
        %{
          scheme: "scene",
          canonical_value: "S02E01",
          precedence: :inferred,
          episode_ids: [episode.id]
        }
      ])

    stub(Cinder.Library.FilesystemMock, :lstat, fn _ -> {:error, :enoent} end)
    # After the empty provider result, the local fallback looks for the episode's folder.
    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> false end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn criteria ->
      send(parent, {:searched, criteria})
      {:ok, []}
    end)

    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_test})
    log = capture_log(fn -> assert :ok = Sweeper.poll(pid) end)
    assert_receive {:searched, %{tmdb_id: 209_867, season: 2, episode: 1}}
    refute log =~ "subtitle fetch crashed"
  end

  # #2115: the sweeper keeps its last pass in `subtitle_sweep_run` and arms its first pass after a
  # start from it. The `:schedule` option reports each delay the worker arms, in place of a timer.
  describe "the first pass after a start" do
    @hour 3_600_000
    @minute 60_000

    test "a first pass cut short 20 min ago, with no finish, arms about 40 min and stamps no last run" do
      store!(ago(20 * @minute), nil)
      start_sweeper!()
      assert_armed_about(40 * @minute)
      assert Sweeper.status().last_run_at == nil
    end

    test "a pass stores its start before it runs and keeps the last finish until it returns" do
      test_pid = self()
      old_finish = DateTime.truncate(ago(13 * @hour), :second)
      store!(ago(13 * @hour + 10 * @minute), old_finish)

      _m =
        movie_fixture(status: :available, file_path: "/lib/M/M.mkv", imdb_id: "tt1", tmdb_id: 1)

      stub(Cinder.Library.FilesystemMock, :lstat, fn _ -> {:error, :enoent} end)
      stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> false end)

      expect(Cinder.Subtitles.ProviderMock, :search, fn _criteria ->
        send(test_pid, {:during_pass, stored()})
        {:ok, []}
      end)

      before = DateTime.truncate(DateTime.utc_now(), :second)
      pid = start_sweeper!()
      assert :ok = Sweeper.poll(pid)

      assert_received {:during_pass, %SweepRun{started_at: started_at, finished_at: ^old_finish}}
      assert DateTime.compare(started_at, before) != :lt
      assert %SweepRun{started_at: ^started_at, finished_at: %DateTime{} = finished_at} = stored()
      assert DateTime.compare(finished_at, old_finish) == :gt
    end

    for kind <- [:raise, :throw, :exit] do
      @tag kind: kind
      test "a store read that does #{kind} arms the first pass after 5 minutes and logs a warning",
           %{kind: kind} do
        test_pid = self()

        stub(Cinder.Download.PassLogMock, :load, fn ->
          send(test_pid, :load_called)
          fail(kind)
        end)

        log =
          capture_log(fn ->
            start_sweeper!(pass_log: Cinder.Download.PassLogMock)
            assert_receive :load_called
            assert_receive {:armed, 300_000, :poll}
          end)

        assert log =~ "sweeper pass log load failed"
        assert Sweeper.status().last_run_at == nil
      end
    end
  end

  defp fail(:raise), do: raise("store down")
  defp fail(:throw), do: throw(:store_down)
  defp fail(:exit), do: exit(:store_down)

  defp start_sweeper!(opts \\ []) do
    test_pid = self()

    opts =
      Keyword.merge(
        [
          name: :first_pass_sweeper,
          schedule: fn delay, message -> send(test_pid, {:armed, delay, message}) end
        ],
        opts
      )

    start_supervised!({Sweeper, opts}, id: :first_pass_sweeper)
  end

  defp assert_armed_about(expected_ms) do
    assert_receive {:armed, delay, :poll}
    assert_in_delta delay, expected_ms, 60_000
  end

  defp ago(ms), do: DateTime.utc_now() |> DateTime.add(-ms, :millisecond)

  defp store!(started_at, finished_at) do
    Repo.insert!(%SweepRun{
      id: 1,
      started_at: DateTime.truncate(started_at, :second),
      finished_at: finished_at && DateTime.truncate(finished_at, :second)
    })
  end

  defp stored, do: Repo.get(SweepRun, 1)
end
