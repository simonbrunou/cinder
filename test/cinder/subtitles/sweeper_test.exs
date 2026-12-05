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

  @tag :tmp_dir
  test "movie sweep refreshes the movies library after a committed subtitle", %{tmp_dir: tmp} do
    parent = self()
    video = real_library_video!(tmp, "movies/M/M.mkv")
    _m = movie_fixture(status: :available, file_path: video, imdb_id: "tt1", tmdb_id: 1)

    Cinder.Subtitles.ProviderMock
    |> expect(:search, fn %{imdb_id: "tt1", languages: ["en"]} ->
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
    |> expect(:download, fn 7 -> {:ok, "1\n00:00:01,000 --> 00:00:02,000\nSRT\n\n"} end)

    expect(Cinder.Library.MediaServerMock, :scan, fn kind ->
      send(parent, {:subtitle_scan, kind})
      :ok
    end)

    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_test})
    assert :ok = Sweeper.poll(pid)
    assert_receive {:subtitle_scan, :movies}
    assert File.read!(Path.rootname(video) <> ".en.srt") =~ "SRT"
  end

  test "movie sweep checks every path in a movie stack" do
    parent = self()
    primary = "/lib/M/M.mkv"
    part = "/lib/M/M-cd2.mkv"
    primary_sidecar = Path.rootname(primary) <> ".en.srt"
    part_sidecar = Path.rootname(part) <> ".en.srt"
    movie = movie_fixture(status: :available, file_path: primary, imdb_id: "tt1", tmdb_id: 1)
    assert {:ok, _movie} = seed_movie_state(movie, %{part_file_paths: [part]})

    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> false end)

    expect(Cinder.Library.FilesystemMock, :lstat, 2, fn path ->
      send(parent, {:subtitle_path, path})
      {:error, :enoent}
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, 2, fn %{imdb_id: "tt1", languages: ["en"]} ->
      send(parent, :subtitle_search)
      {:ok, []}
    end)

    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_movie_stack_test})
    assert :ok = Sweeper.poll(pid)
    assert_receive {:subtitle_path, ^primary_sidecar}
    assert_receive {:subtitle_path, ^part_sidecar}
    assert_receive :subtitle_search
    assert_receive :subtitle_search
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

  @tag :tmp_dir
  test "episode sweep refreshes the TV library after a committed subtitle", %{tmp_dir: tmp} do
    parent = self()
    video = real_library_video!(tmp, "tv/S/S02E05.mkv")
    series = series_fixture(tmdb_id: 42)
    season = season_fixture(series, %{season_number: 2})
    _ep = episode_fixture(season, %{episode_number: 5, file_path: video})

    Cinder.Subtitles.ProviderMock
    |> expect(:search, fn %{tmdb_id: 42, season: 2, episode: 5, languages: ["en"]} ->
      {:ok,
       [
         %{
           file_id: 9,
           language: "en",
           downloads: 1,
           hearing_impaired: false,
           ai_translated: false
         }
       ]}
    end)
    |> expect(:download, fn 9 -> {:ok, "1\n00:00:01,000 --> 00:00:02,000\nSRT\n\n"} end)

    expect(Cinder.Library.MediaServerMock, :scan, fn kind ->
      send(parent, {:subtitle_scan, kind})
      :ok
    end)

    {:ok, pid} = start_supervised({Sweeper, name: :sweeper_test})
    assert :ok = Sweeper.poll(pid)
    assert_receive {:subtitle_scan, :tv}
    assert File.read!(Path.rootname(video) <> ".en.srt") =~ "SRT"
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

    test "a pass that finished 13 h ago arms the first pass after 5 minutes" do
      store!(ago(13 * @hour + 10 * @minute), ago(13 * @hour))
      start_sweeper!()
      assert_receive {:armed, 300_000, :poll}
    end

    test "a pass that finished 1 h ago arms the first pass about 11 h later" do
      store!(ago(@hour + 10 * @minute), ago(@hour))
      start_sweeper!()
      assert_armed_about(11 * @hour)
    end

    test "no stored pass arms the first pass after 5 minutes" do
      start_sweeper!()
      assert_receive {:armed, 300_000, :poll}
    end

    test "a pass cut short 30 min ago arms the first pass about 30 min later" do
      store!(ago(30 * @minute), ago(20 * @hour))
      start_sweeper!()
      assert_armed_about(30 * @minute)
    end

    test "a first pass cut short 20 min ago, with no finish, arms about 40 min and stamps no last run" do
      store!(ago(20 * @minute), nil)
      start_sweeper!()
      assert_armed_about(40 * @minute)
      assert Sweeper.status().last_run_at == nil
    end

    test "a finish stored 2 h in the future arms one interval at most" do
      store!(ago(10 * @minute), ago(-2 * @hour))
      start_sweeper!()
      assert_receive {:armed, 43_200_000, :poll}
    end

    test "a scheduled pass stores its times and arms the next one 12 h later" do
      pid = start_sweeper!()
      assert_receive {:armed, 300_000, :poll}

      before = DateTime.truncate(DateTime.utc_now(), :second)
      send(pid, :poll)
      assert_receive {:armed, 43_200_000, :poll}

      assert %SweepRun{started_at: started_at, finished_at: finished_at} = stored()
      assert DateTime.compare(started_at, before) != :lt
      assert DateTime.compare(finished_at, started_at) != :lt
      assert Sweeper.status().last_run_at == finished_at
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

    test "SweepRun.record_finish/2 stores the pass's own start over a stale one, to the second" do
      store!(ago(30 * @hour), ago(29 * @hour))
      started_at = ~U[2026-12-05 10:00:00.654321Z]
      finished_at = ~U[2026-12-05 10:20:00.123456Z]

      assert :ok = SweepRun.record_finish(started_at, finished_at)

      assert %SweepRun{
               started_at: ~U[2026-12-05 10:00:00Z],
               finished_at: ~U[2026-12-05 10:20:00Z]
             } = stored()
    end

    test "a pass through poll/1 stores its times and arms no pass" do
      pid = start_sweeper!()
      assert_receive {:armed, 300_000, :poll}

      assert :ok = Sweeper.poll(pid)
      refute_received {:armed, _delay, _message}
      assert %SweepRun{finished_at: %DateTime{}} = stored()
    end

    test "after a restart, status/0 reads the stored finish of a pass run through poll/1" do
      pid = start_sweeper!()
      assert_receive {:armed, 300_000, :poll}
      assert :ok = Sweeper.poll(pid)
      assert %SweepRun{finished_at: %DateTime{} = finished_at} = stored()

      stop_supervised!(:first_pass_sweeper)
      # A deploy starts a new VM: nothing of the old stamp is left.
      :persistent_term.erase({Sweeper, :last_run})
      assert Sweeper.status().last_run_at == nil

      start_sweeper!()
      # The worker reads the store after start_link returns, and arms its first pass after the
      # read, so the armed delay shows the read is done.
      assert_armed_about(12 * @hour)
      assert Sweeper.status().last_run_at == finished_at
    end

    test "a stamp already set when the worker starts is kept over an older stored finish" do
      store!(ago(13 * @hour + 10 * @minute), ago(13 * @hour))
      newer = DateTime.truncate(DateTime.utc_now(), :second)
      :persistent_term.put({Sweeper, :last_run}, newer)

      start_sweeper!()
      assert_receive {:armed, _delay, :poll}
      assert Sweeper.status().last_run_at == newer
    end

    test "status/0 answers while the worker is suspended" do
      store!(ago(@hour + 10 * @minute), ago(@hour))
      pid = start_sweeper!()
      assert_receive {:armed, _delay, :poll}
      :ok = :sys.suspend(pid)
      on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)

      assert %{last_run_at: %DateTime{}} = Sweeper.status()
      :sys.resume(pid)
    end

    test "a pass the 406 quota halted stores its finish" do
      _a =
        movie_fixture(status: :available, file_path: "/lib/A/A.mkv", imdb_id: "tt1", tmdb_id: 1)

      _b =
        movie_fixture(status: :available, file_path: "/lib/B/B.mkv", imdb_id: "tt2", tmdb_id: 2)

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

      pid = start_sweeper!()
      assert :ok = Sweeper.poll(pid)
      assert %SweepRun{finished_at: %DateTime{}} = stored()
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

      @tag kind: kind
      test "store writes that #{kind} after a scheduled pass leave the worker alive and arm the next",
           %{kind: kind} do
        test_pid = self()
        stub(Cinder.Download.PassLogMock, :load, fn -> nil end)

        stub(Cinder.Download.PassLogMock, :record_start, fn _started_at ->
          send(test_pid, :start_called)
          fail(kind)
        end)

        stub(Cinder.Download.PassLogMock, :record_finish, fn _started_at, _finished_at ->
          send(test_pid, :finish_called)
          fail(kind)
        end)

        pid = start_sweeper!(pass_log: Cinder.Download.PassLogMock)
        assert_receive {:armed, 300_000, :poll}

        log =
          capture_log(fn ->
            send(pid, :poll)
            assert_receive :start_called
            assert_receive :finish_called
            assert_receive {:armed, 43_200_000, :poll}
          end)

        assert log =~ "sweeper pass log record_start failed"
        assert log =~ "sweeper pass log record_finish failed"
        assert %DateTime{} = Sweeper.status().last_run_at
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

  # A committed subtitle is published through the real rooted helper, so the video sits in a real
  # library under `tmp` and the filesystem mock delegates to `Disk`.
  defp real_library_video!(tmp, relative) do
    keys = [:path_policy, :movies_library_path, :tv_library_path]
    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :movies_library_path, Path.join(tmp, "movies"))
    Application.put_env(:cinder, :tv_library_path, Path.join(tmp, "tv"))
    stub_with(Cinder.Library.FilesystemMock, Cinder.Library.Filesystem.Disk)
    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)

    video = Path.join(tmp, relative)
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, "video")
    video
  end
end
