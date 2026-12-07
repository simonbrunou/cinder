defmodule Cinder.LibraryTest do
  # In-test-process unit tests: expect + verify_on_exit!, no DB, no disk.
  use Cinder.DataCase, async: false

  import Mox
  import ExUnit.CaptureLog

  alias Cinder.Catalog.{Episode, Grab, GrabFile, Movie, Season, Series}
  alias Cinder.Library
  alias Cinder.Library.{ImportStage, StagedImport}

  defmodule DisappearingPathPolicy do
    def source_file(path, _roots, _extensions, _opts) do
      calls = Application.fetch_env!(:cinder, :disappearing_path_policy_calls)
      call = Agent.get_and_update(calls, &{&1, &1 + 1})

      if call == 0, do: {:ok, Path.expand(path)}, else: {:error, :unsafe_source}
    end

    defdelegate destination(path, root, opts), to: Cinder.Test.PermissivePathPolicy
    defdelegate check_destination(path, root, opts), to: Cinder.Test.PermissivePathPolicy
    defdelegate deletable_file(path, roots, opts), to: Cinder.Test.PermissivePathPolicy
    defdelegate deletable_source(path, roots, opts), to: Cinder.Test.PermissivePathPolicy
    defdelegate walk(path, opts), to: Cinder.Test.PermissivePathPolicy
  end

  setup :verify_on_exit!

  setup do
    stub(Cinder.Library.FilesystemMock, :chmod, fn _path, _mode -> :ok end)
    :ok
  end

  @lib "/tmp/cinder-test-library"
  @tv_lib "/tmp/cinder-test-tv-library"
  @gb 1_000_000_000
  @anime_fixture_path "test/support/fixtures/anime/import-v1.json"
  @external_resource @anime_fixture_path
  @anime_cases @anime_fixture_path |> File.read!() |> Jason.decode!() |> Map.fetch!("cases")

  # An in-memory episode with its season/series preloaded (what wanted_episodes/the poller pass).
  defp ep(id, ep_num, season_num \\ 1, series_attrs \\ []) do
    series = struct(%Series{title: "Show", year: 2008, tmdb_id: 1}, series_attrs)

    %Episode{
      id: id,
      episode_number: ep_num,
      season: %Season{season_number: season_num, series: series}
    }
  end

  # Commits a `stage_movie`/`stage_episodes` result the way production does: the writer marks the
  # journal rows `:committed` in its transaction before the staged import runs its post-commit
  # effects — mirror that ordering here without a lifecycle write, since these unit tests assert
  # on the library layer only.
  defp commit!(staged), do: Cinder.LibraryStubs.commit_staged(staged)

  describe "inventory_anime_videos/1" do
    setup do
      saved_path_policy = Application.get_env(:cinder, :path_policy)
      saved_import_roots = Application.get_env(:cinder, :import_roots)

      Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
      Application.put_env(:cinder, :import_roots, ["/downloads"])

      on_exit(fn ->
        restore_env(:path_policy, saved_path_policy)
        restore_env(:import_roots, saved_import_roots)
      end)

      :ok
    end

    test "retains PathPolicy rejection for symlink and out-of-root sources" do
      symlink = "/downloads/escaped.mkv"

      stub_virtual_tree(
        %{
          "/" => dir_stat(1),
          "/downloads" => dir_stat(2),
          symlink => %File.Stat{type: :symlink, inode: 30, major_device: 7}
        },
        %{}
      )

      assert {:error, :unsafe_source} = Library.inventory_anime_videos(symlink)
      assert {:error, :unsafe_source} = Library.inventory_anime_videos("/outside/video.mkv")
    end

    defp stub_virtual_tree(stats, listings) do
      stub(Cinder.Library.FilesystemMock, :lstat, fn path -> Map.fetch(stats, path) end)
      stub(Cinder.Library.FilesystemMock, :ls, fn path -> Map.fetch(listings, path) end)
    end

    defp dir_stat(inode),
      do: %File.Stat{type: :directory, inode: inode, major_device: 7}

    defp file_stat(inode, size, mtime),
      do: %File.Stat{
        type: :regular,
        inode: inode,
        major_device: 7,
        size: size,
        mtime: mtime
      }

    defp restore_env(key, nil), do: Application.delete_env(:cinder, key)
    defp restore_env(key, value), do: Application.put_env(:cinder, key, value)
  end

  # #1448: the default video media list of `Cinder.Download.ContentPolicy` holds only the
  # extensions the importers accept (`video_extensions/0`), so these containers and disc entries
  # left it. That is safe only while the movie, episode and anime importers refuse each of them,
  # in a folder and as a single file. The `.mkv` control after each table shows the same tree
  # stubs let a kept container through.
  describe "the containers outside video_extensions/0" do
    @refused_containers ~w(.m2ts .mpg .mpeg .webm .flv .ogm .iso .img .vob .ifo .bup)

    setup do
      Cinder.ConfigCase.put_env(
        path_policy: Cinder.Library.PathPolicy,
        import_roots: ["/downloads"]
      )
    end

    test "leave a folder with an executable beside them nothing to import" do
      results =
        Map.new(@refused_containers, fn ext ->
          virtual_release(%{"/downloads/X" => ["X.2020.1080p#{ext}", "Codec.exe"]})
          {ext, import_results("/downloads/X")}
        end)

      expected =
        Map.new(@refused_containers, fn ext ->
          movie =
            if ext == ".iso", do: {:error, :unsupported_disc}, else: {:error, :no_video_file}

          {ext, {movie, {:ok, [], []}, {:ok, %{files: [], folder?: true}}}}
        end)

      assert results == expected

      virtual_release(%{"/downloads/X" => ["X.2020.1080p.mkv", "Codec.exe"]})

      assert {:ok, %{files: [%{relative_path: "X.2020.1080p.mkv"}]}} =
               Library.inventory_anime_videos("/downloads/X")
    end

    test "leave a DVD rip's VIDEO_TS folder nothing to import" do
      virtual_release(%{
        "/downloads/X" => ["VIDEO_TS", "Codec.exe"],
        "/downloads/X/VIDEO_TS" => ["VTS_01_1.VOB", "VIDEO_TS.IFO", "VIDEO_TS.BUP"]
      })

      assert import_results("/downloads/X") ==
               {{:error, :unsupported_disc}, {:ok, [], []}, {:ok, %{files: [], folder?: true}}}
    end

    # The episode and anime importers read a lone file they do not accept as a download with no
    # video, as they read a folder of them above (#1586); the movie importer refuses it.
    test "leave a single-file download nothing to import" do
      results =
        Map.new(@refused_containers, fn ext ->
          virtual_release(%{"/downloads" => ["X.2020.1080p#{ext}"]})
          {ext, import_results("/downloads/X.2020.1080p#{ext}")}
        end)

      expected =
        Map.new(@refused_containers, fn ext ->
          movie =
            if ext == ".iso", do: {:error, :unsupported_disc}, else: {:error, :unsafe_source}

          {ext, {movie, {:ok, [], []}, {:ok, %{files: [], folder?: false}}}}
        end)

      assert results == expected

      virtual_release(%{"/downloads" => ["X.2020.1080p.mkv"]})

      assert {:ok, %{files: [%{relative_path: "X.2020.1080p.mkv"}], folder?: false}} =
               Library.inventory_anime_videos("/downloads/X.2020.1080p.mkv")
    end

    # The PathPolicy refusals that mean a host fault, not a bad release, stay `:unsafe_source`.
    test "a lone symlink, device file or file outside the import roots is :unsafe_source" do
      cases = [
        {"/downloads/X.S07E01.1080p.7z", %File.Stat{type: :symlink, inode: 40, major_device: 7}},
        {"/downloads/X.S07E01.1080p.7z", %File.Stat{type: :device, inode: 41, major_device: 7}},
        {"/elsewhere/X.S07E01.1080p.7z", file_stat(42, 10, {{2026, 7, 13}, {12, 1, 0}})}
      ]

      for {path, stat} <- cases do
        stats = %{
          "/" => dir_stat(1),
          "/downloads" => dir_stat(2),
          "/elsewhere" => dir_stat(3),
          path => stat
        }

        stub_virtual_tree(stats, %{"/downloads" => [Path.basename(path)]})
        {_movie, episodes, anime} = import_results(path)

        assert {path, stat.type, episodes, anime} ==
                 {path, stat.type, {:error, :unsafe_source}, {:error, :unsafe_source}}
      end
    end

    # What the movie, episode and anime importers make of the download at `path`. The episode
    # import's staged import reads as the rows it recorded.
    defp import_results(path) do
      episodes =
        case Library.stage_episodes(path, [ep(7, 1)]) do
          {:ok, staged, unmatched} -> {:ok, StagedImport.record(staged), unmatched}
          error -> error
        end

      {Library.stage_movie(%Movie{title: "X", year: 2020, file_path: path}), episodes,
       Library.inventory_anime_videos(path)}
    end

    # Stubs a tree under `/downloads` from `%{dir => names}`: `/downloads/X` and each listed name
    # that is a key of the map are directories, and every other listed name is a 10-byte file.
    defp virtual_release(listings) do
      entries =
        for {dir, names} <- listings, name <- names, do: Path.join(dir, name)

      stats =
        entries
        |> Enum.with_index(30)
        |> Map.new(fn {path, inode} ->
          stat =
            if Map.has_key?(listings, path),
              do: dir_stat(inode),
              else: file_stat(inode, 10, {{2026, 7, 13}, {12, 1, 0}})

          {path, stat}
        end)
        |> Map.merge(%{"/" => dir_stat(1), "/downloads" => dir_stat(2)})
        |> Map.put_new("/downloads/X", dir_stat(3))

      stub_virtual_tree(stats, listings)
    end
  end

  describe "stage_anime_episodes/2" do
    setup do
      saved_path_policy = Application.get_env(:cinder, :path_policy)
      saved_import_roots = Application.get_env(:cinder, :import_roots)

      Application.put_env(:cinder, :path_policy, Cinder.Test.PermissivePathPolicy)
      Application.put_env(:cinder, :import_roots, ["/downloads"])

      on_exit(fn ->
        restore_env(:path_policy, saved_path_policy)
        restore_env(:import_roots, saved_import_roots)
      end)

      :ok
    end

    test "a shared story source is policy-probed once and its report supplies stage metadata" do
      fixture = anime_fixture("many-to-many-mapping")
      source = Path.join(fixture["absolute_download_root"], "Frieren - 12.mkv")
      grab = %{anime_grab(fixture) | release_policy_snapshot: release_policy_snapshot()}
      enable_media_info()
      stub_anime_filesystem(fixture)

      expect(Cinder.Library.MediaInfoMock, :probe_policy, fn ^source ->
        {:ok, policy_report()}
      end)

      assert {:ok, staged} = Library.stage_anime_episodes(grab, anime_preflight(fixture))
      assert length(rows(staged)) == 2

      assert Enum.all?(rows(staged), fn stage ->
               stage.quality.audio_languages == ["ja", "fr"] and
                 stage.quality.embedded_subtitles == ["fr"]
             end)
    end

    test "positively ignored extras are never policy-probed" do
      fixture = anime_fixture("positive-extras") |> normalize_fixture_mtimes()
      story = Path.join(fixture["absolute_download_root"], "Frieren - 1.mkv")
      grab = %{anime_grab(fixture) | release_policy_snapshot: release_policy_snapshot()}
      enable_media_info()
      stub_anime_filesystem(fixture)

      expect(Cinder.Library.MediaInfoMock, :probe_policy, fn ^story ->
        {:ok, policy_report()}
      end)

      assert {:ok, staged} = Library.stage_anime_episodes(grab, anime_preflight(fixture))
      assert [%{episode_id: 101} = stage] = rows(staged)

      assert stage.quality.audio_languages == ["ja", "fr"]
      assert Repo.aggregate(ImportStage, :count) == 1
    end

    test "a container disappearing after inventory validation restarts preflight" do
      fixture = anime_fixture("cross-season-output")
      grab = anime_grab(fixture)
      virtual = stub_anime_filesystem(fixture)
      {:ok, dir_calls} = Agent.start_link(fn -> [true, false] end)
      {:ok, policy_calls} = Agent.start_link(fn -> 0 end)
      root = fixture["absolute_download_root"]

      Application.put_env(:cinder, :path_policy, DisappearingPathPolicy)
      Application.put_env(:cinder, :disappearing_path_policy_calls, policy_calls)
      on_exit(fn -> Application.delete_env(:cinder, :disappearing_path_policy_calls) end)

      stub(Cinder.Library.FilesystemMock, :dir?, fn ^root -> next_call(dir_calls, false) end)

      assert {:restart_preflight, :inventory_changed} =
               Library.stage_anime_episodes(grab, anime_preflight(fixture))

      assert Repo.aggregate(ImportStage, :count) == 0
      assert Agent.get(virtual, & &1.links) == []
    end

    test "rejects assignments outside the grab's authoritative episode set" do
      fixture = anime_fixture("many-to-many-mapping")
      grab = anime_grab(fixture)
      stub_anime_filesystem(fixture)

      preflight = %{
        anime_preflight(fixture)
        | assignments: [%{relative_path: "Frieren - 12.mkv", episode_ids: [999]}]
      }

      assert {:error, :invalid_anime_assignment} =
               Library.stage_anime_episodes(grab, preflight)

      assert Repo.aggregate(ImportStage, :count) == 0
    end
  end

  test "scan failure is best-effort: import still succeeds once the file is linked" do
    movie = %Movie{title: "Heat", year: 1995, tmdb_id: 9799, file_path: "/dl/Heat.mkv"}
    dest = "#{@lib}/Heat (1995) {tmdb-9799}/Heat (1995) {tmdb-9799}.mkv"

    Cinder.LibraryStubs.stub_import_ok(1)
    stub(Cinder.Library.MediaServerMock, :scan, fn _kind -> {:error, :econnrefused} end)

    assert {:ok, stage} = Library.stage_movie(movie)

    assert %{file_path: ^dest} = movie(stage)

    log = capture_log(fn -> assert :ok = commit!(stage) end)
    assert log =~ "media-server scan failed"
  end

  test "RAR-packed movie fails explicitly instead of pretending no media exists" do
    movie = %Movie{title: "X", year: 2000, file_path: "/dl/X"}

    expect(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)

    expect(Cinder.Library.FilesystemMock, :find_files, fn _ ->
      {:ok, [{"/dl/X/sample.mkv", 500}, {"/dl/X/b.rar", 9_999}]}
    end)

    # No mkdir_p / ln / scan expected: an unexpected mock call raises.
    assert {:error, :unsupported_archive} = Library.stage_movie(movie)
  end

  # A small video counts as a sample when a Unicode space delimits its token, so it is no
  # feature candidate and the archive beside it, even a smaller one, still refuses the import.
  for {label, space} <- [{"a no-break", "\u{a0}"}, {"an ideographic", "\u{3000}"}] do
    test "a sample whose token follows #{label} space does not outweigh the archive (#1452)" do
      movie = %Movie{title: "X", year: 2000, file_path: "/dl/X"}

      expect(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)

      expect(Cinder.Library.FilesystemMock, :find_files, fn _ ->
        {:ok, [{"/dl/X/X" <> unquote(space) <> "sample.mkv", 500}, {"/dl/X/b.zip", 400}]}
      end)

      # No lstat / mkdir_p / ln / scan expected: an unexpected mock call raises.
      assert {:error, :unsupported_archive} = Library.stage_movie(movie)
    end
  end

  test "nil file_path → {:error, :no_file_path}, no FS calls" do
    assert {:error, :no_file_path} =
             Library.stage_movie(%Movie{title: "X", year: 2000, file_path: nil})
  end

  test "a title that sanitizes to empty falls back to a tmdb-based folder" do
    movie = %Movie{title: "???", year: 2010, tmdb_id: 555, file_path: "/dl/x.mkv"}
    dest = "#{@lib}/tmdb-555/tmdb-555.mkv"

    Cinder.LibraryStubs.stub_import_ok(1)

    assert {:ok, stage} = Library.stage_movie(movie)

    assert %{file_path: ^dest} = movie(stage)
    assert :ok = commit!(stage)
  end

  test "a dots-only title (path-traversal attempt) falls back to a tmdb-based folder" do
    # ".." would otherwise Path.join to escape the library root; route it to the tmdb fallback.
    movie = %Movie{title: "..", year: 2010, tmdb_id: 888, file_path: "/dl/x.mkv"}
    dest = "#{@lib}/tmdb-888/tmdb-888.mkv"

    Cinder.LibraryStubs.stub_import_ok(1)

    assert {:ok, stage} = Library.stage_movie(movie)

    assert %{file_path: ^dest} = movie(stage)
    assert :ok = commit!(stage)
  end

  test "TV: a residual part whose destination is already taken stages nothing" do
    source = "/dl/Show.extra.mkv"
    primary = "#{@tv_lib}/Show (2008) {tmdb-1}/Season 01/Show (2008) {tmdb-1} - S01E03.mkv"
    episode = %{ep(7, 3) | file_path: primary}
    grab = %Grab{content_path: source}
    file = %GrabFile{id: 11, relative_path: Path.basename(source), size: @gb, device: 1, inode: 1}

    Cinder.LibraryStubs.stub_import_ok(@gb)

    # Another file already sits at the part's destination.
    stub(Cinder.Library.FilesystemMock, :lstat, fn path ->
      if String.starts_with?(path, @tv_lib <> "/") and String.ends_with?(path, "-part-11.mkv"),
        do: {:ok, %File.Stat{type: :regular, size: 5, inode: 99, major_device: 1}},
        else: Cinder.LibraryStubs.import_lstat(path, @gb)
    end)

    expect(Cinder.Library.FilesystemMock, :ln, 0, fn _src, _dest -> :ok end)

    assert {:error, :part_destination_occupied} =
             Library.stage_grab_file_part(grab, file, episode)

    refute Repo.exists?(ImportStage)
  end

  # File-to-episode matching, the half of a TV import that decides which download file becomes
  # which episode. Stubbed filesystem and media server (order-independent calls); the assertions
  # read which destination each episode was staged at.
  describe "stage_episodes/3 file matching" do
    defp stub_dir(files) do
      stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)
      stub(Cinder.Library.FilesystemMock, :find_files, fn _ -> {:ok, files} end)
    end

    # Library paths are empty, so every match stages as a fresh placement.
    defp stub_link_ok do
      stub(Cinder.Library.FilesystemMock, :lstat, &Cinder.LibraryStubs.import_lstat(&1, @gb))
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :ln, fn _src, _dest -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rm, fn _path -> :ok end)
      stub(Cinder.Library.MediaServerMock, :scan, fn _kind -> :ok end)
    end

    for {label, space} <- [{"a no-break", "\u{a0}"}, {"an ideographic", "\u{3000}"}] do
      test "a larger sample whose token follows #{label} space loses its episode (#1452)" do
        real = "/dl/Show.S01E05.1080p.WEB-GRP.mkv"
        sample = "/dl/Show.S01E05" <> unquote(space) <> "sample.mkv"
        stub_dir([{real, 60_000_000}, {sample, 90_000_000}])
        stub_link_ok()
        test_pid = self()

        stub(Cinder.Library.FilesystemMock, :ln, fn src, _dest ->
          send(test_pid, {:ln, src})
          :ok
        end)

        assert {:ok, staged, []} = Library.stage_episodes("/dl", [ep(1, 5)])
        assert [{1, _dest}] = episode_dests(staged)
        assert_received {:ln, ^real}
        refute_received {:ln, ^sample}
      end
    end

    test "a sample naming an episode outside the grab still comes back unmatched" do
      # Only a sample superseded by a real file is dropped; one naming an episode outside the grab
      # is still an unidentified video and stays visible.
      stub_dir([
        {"/dl/Show.S01E01.mkv", 3 * @gb},
        {"/dl/Sample/sample-show.s01e02.mkv", 50_000_000}
      ])

      stub_link_ok()

      capture_log(fn ->
        assert {:ok, staged, ["/dl/Sample/sample-show.s01e02.mkv"]} =
                 Library.stage_episodes("/dl", [ep(1, 1)])

        assert [{1, _dest}] = episode_dests(staged)
      end)
    end

    test "video+sample with no SxxEyy: largest-wins assigns the episode, drops the sample" do
      stub_dir([{"/dl/show.finale.mkv", 9 * @gb}, {"/dl/sample.mkv", 50_000_000}])
      stub_link_ok()

      assert {:ok, staged, []} = Library.stage_episodes("/dl", [ep(1, 3)])

      assert episode_dests(staged) == [
               {1, "#{@tv_lib}/Show (2008) {tmdb-1}/Season 01/Show (2008) {tmdb-1} - S01E03.mkv"}
             ]
    end

    test "no video file stages nothing" do
      stub_dir([{"/dl/readme.nfo", 10}])

      assert {:ok, staged, []} = Library.stage_episodes("/dl", [ep(1, 1)])
      assert episode_dests(staged) == []
      refute Repo.exists?(ImportStage)
    end

    test "a destination already holding this exact file stages a no-op (idempotent re-import)" do
      stub_dir([{"/dl/Show.S01E01.mkv", 3 * @gb}])
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      # Same inode and device for source and dest: already our hardlink, so nothing is linked.
      stub(Cinder.Library.FilesystemMock, :lstat, fn _ ->
        {:ok, %File.Stat{type: :regular, size: @gb, inode: 7, major_device: 1}}
      end)

      expect(Cinder.Library.FilesystemMock, :ln, 0, fn _src, _dest -> :ok end)

      assert {:ok, staged, []} = Library.stage_episodes("/dl", [ep(1, 1)])
      assert [{1, _dest}] = episode_dests(staged)
      assert [%ImportStage{kind: :noop}] = Repo.all(ImportStage)
    end

    test "nil content_path → {:error, :no_content_path}" do
      assert {:error, :no_content_path} = Library.stage_episodes(nil, [ep(1, 1)])
    end

    test "a vanished content_path folder surfaces {:error, reason}, not an empty import" do
      # dir? is false for a nonexistent path too (unmounted volume): without the lstat guard
      # the folder name would pass as a "lone file", filter to no videos, and park+blocklist.
      stub(Cinder.Library.FilesystemMock, :dir?, fn "/dl/gone" -> false end)
      expect(Cinder.Library.FilesystemMock, :lstat, fn "/dl/gone" -> {:error, :enoent} end)

      assert {:error, :enoent} = Library.stage_episodes("/dl/gone", [ep(1, 1)])
    end

    # #1586: a lone file that is no video reads as an empty import only once `lstat` finds a
    # regular file, whatever the path policy let through.
    test "a lone non-video path that lstat reads as a symlink surfaces :unsafe_source" do
      stub(Cinder.Library.FilesystemMock, :dir?, fn "/dl/Show.S01E01.7z" -> false end)

      expect(Cinder.Library.FilesystemMock, :lstat, fn "/dl/Show.S01E01.7z" ->
        {:ok, %File.Stat{type: :symlink}}
      end)

      assert {:error, :unsafe_source} = Library.stage_episodes("/dl/Show.S01E01.7z", [ep(1, 1)])
    end
  end

  defp episode_dests(staged), do: Cinder.LibraryStubs.episode_dests(staged)

  # The staged import's record as maps, for assertions that read one field of each row.
  defp rows(staged) do
    for {episode_id, dest, quality, placed?} <- StagedImport.record(staged),
        do: %{episode_id: episode_id, dest: dest, quality: quality, placed?: placed?}
  end

  # The movie record `Library.stage_movie/2` stages for its writer.
  defp movie(staged), do: StagedImport.record(staged)

  describe "delete_file/1" do
    test "nil/blank path is a no-op (no filesystem calls)" do
      assert :ok = Cinder.Library.delete_file(nil)
      assert :ok = Cinder.Library.delete_file("")
    end

    test "a missing file is idempotent (:ok) and still prunes" do
      path = "#{@lib}/Gone (2000)/Gone (2000).mkv"
      expect(Cinder.Library.FilesystemMock, :rm, fn ^path -> {:error, :enoent} end)
      expect(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enoent} end)

      assert :ok = Cinder.Library.delete_file(path)
    end

    test "a real unlink error is surfaced and nothing is pruned" do
      path = "#{@lib}/Locked (2000)/Locked (2000).mkv"
      expect(Cinder.Library.FilesystemMock, :rm, fn ^path -> {:error, :eacces} end)
      # no rmdir expectation -> verify_on_exit! fails if pruning is attempted.

      assert {:error, :eacces} = Cinder.Library.delete_file(path)
    end
  end

  describe "delete_download_source/1 (issue #115)" do
    setup do
      saved_explicit_roots = Application.get_env(:cinder, :explicit_import_roots)
      Application.put_env(:cinder, :explicit_import_roots, ["/downloads"])

      on_exit(fn -> restore_env(:explicit_import_roots, saved_explicit_roots) end)

      :ok
    end

    test "nil/blank path is a no-op (no filesystem calls)" do
      assert :ok = Cinder.Library.delete_download_source(nil)
      assert :ok = Cinder.Library.delete_download_source("")
    end

    test "deletes the whole per-operation directory via rm_rf" do
      path = "/downloads/cinder-abc123"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^path -> {:ok, [path]} end)

      assert :ok = Cinder.Library.delete_download_source(path)
    end

    test "deletes a lone file when there's no wrapper directory" do
      path = "/downloads/movie.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^path -> {:ok, [path]} end)

      assert :ok = Cinder.Library.delete_download_source(path)
    end

    test "a missing/already-gone path is idempotent (:ok)" do
      path = "/downloads/cinder-gone"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^path -> {:ok, []} end)

      assert :ok = Cinder.Library.delete_download_source(path)
    end

    test "a real rm_rf error is surfaced" do
      path = "/downloads/cinder-locked"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^path -> {:error, :eacces, path} end)

      assert {:error, :eacces} = Cinder.Library.delete_download_source(path)
    end

    test "with only inferred/absent import roots, deletion refuses (no rm_rf)" do
      Application.delete_env(:cinder, :explicit_import_roots)

      assert {:error, :import_roots_not_explicit} =
               Cinder.Library.delete_download_source("/downloads/cinder-abc123")
    end
  end

  describe "delete_download_source/1 through the real PathPolicy (issue #119 review)" do
    setup do
      saved_path_policy = Application.get_env(:cinder, :path_policy)
      saved_explicit_roots = Application.get_env(:cinder, :explicit_import_roots)

      Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
      Application.put_env(:cinder, :explicit_import_roots, ["/downloads"])

      on_exit(fn ->
        restore_env(:path_policy, saved_path_policy)
        restore_env(:explicit_import_roots, saved_explicit_roots)
      end)

      :ok
    end

    test "an in-root source directory deletes" do
      path = "/downloads/cinder-abc123"

      stub(Cinder.Library.FilesystemMock, :lstat, fn
        ^path -> {:ok, %File.Stat{type: :directory}}
        _ancestor -> {:ok, %File.Stat{type: :directory}}
      end)

      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^path -> {:ok, [path]} end)

      assert :ok = Cinder.Library.delete_download_source(path)
    end

    test "a path outside the configured root refuses (no rm_rf)" do
      assert {:error, :unsafe_delete} =
               Cinder.Library.delete_download_source("/etc/cinder-outside")
    end

    test "the import root itself refuses (no rm_rf)" do
      stub(Cinder.Library.FilesystemMock, :lstat, fn _path ->
        {:ok, %File.Stat{type: :directory}}
      end)

      assert {:error, :unsafe_delete} = Cinder.Library.delete_download_source("/downloads")
    end
  end

  describe "delete_download_source/1 job-folder pruning (issue #658)" do
    @key "57431e49-0b5c-4d2e-9f6a-3c1d2e4f5a6b"
    @job "/downloads/Show S01E08.cinder-#{@key}"

    setup do
      saved_path_policy = Application.get_env(:cinder, :path_policy)
      saved_explicit_roots = Application.get_env(:cinder, :explicit_import_roots)

      Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
      Application.put_env(:cinder, :explicit_import_roots, ["/downloads"])

      stub(Cinder.Library.FilesystemMock, :lstat, fn _path ->
        {:ok, %File.Stat{type: :directory}}
      end)

      on_exit(fn ->
        restore_env(:path_policy, saved_path_policy)
        restore_env(:explicit_import_roots, saved_explicit_roots)
      end)

      :ok
    end

    test "a file inside a .cinder-<key> job folder is removed along with the emptied folder" do
      file = @job <> "/Show S01E08.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)
      expect(Cinder.Library.FilesystemMock, :rmdir, fn @job -> :ok end)

      assert :ok = Cinder.Library.delete_download_source(file)
    end

    test "the bare cinder-<key> name (empty release title) is a job folder too" do
      folder = "/downloads/cinder-#{@key}"
      file = folder <> "/a.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)
      expect(Cinder.Library.FilesystemMock, :rmdir, fn ^folder -> :ok end)

      assert :ok = Cinder.Library.delete_download_source(file)
    end

    test "SABnzbd's replace_dots spelling (<title> cinder-<key>) is a job folder too" do
      folder = "/downloads/Show S01E08 cinder-#{@key}"
      file = folder <> "/a.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)
      expect(Cinder.Library.FilesystemMock, :rmdir, fn ^folder -> :ok end)

      assert :ok = Cinder.Library.delete_download_source(file)
    end

    test "a non-empty job folder is left alone (rmdir refuses) and the delete still succeeds" do
      file = @job <> "/Show S01E08.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)
      expect(Cinder.Library.FilesystemMock, :rmdir, fn @job -> {:error, :eexist} end)

      assert :ok = Cinder.Library.delete_download_source(file)
    end

    test "a parent that is not a .cinder-<key> folder is left alone (no rmdir)" do
      for parent <- [
            "/downloads/Show S01E08",
            "/downloads/Show.cinder-123",
            "/downloads/Show.cinder-#{@key}-extra",
            "/downloads/Showcinder-#{@key}"
          ] do
        file = parent <> "/Show.mkv"
        expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)

        assert :ok = Cinder.Library.delete_download_source(file)
      end

      # no rmdir expectation -> Mox fails the call if pruning were attempted.
    end

    test "an import root named like a job folder is never removed" do
      Application.put_env(:cinder, :explicit_import_roots, ["/downloads/root.cinder-#{@key}"])
      file = "/downloads/root.cinder-#{@key}/Show.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:ok, [file]} end)

      assert :ok = Cinder.Library.delete_download_source(file)
    end

    test "a job folder that is a symlink refuses the whole delete (no rm_rf, no rmdir)" do
      file = @job <> "/Show.mkv"

      stub(Cinder.Library.FilesystemMock, :lstat, fn
        @job -> {:ok, %File.Stat{type: :symlink}}
        _path -> {:ok, %File.Stat{type: :directory}}
      end)

      assert {:error, :unsafe_delete} = Cinder.Library.delete_download_source(file)
    end

    test "a failed rm_rf does not touch the parent" do
      file = @job <> "/Show.mkv"
      expect(Cinder.Library.FilesystemMock, :rm_rf, fn ^file -> {:error, :eacces, file} end)

      assert {:error, :eacces} = Cinder.Library.delete_download_source(file)
    end
  end

  defp anime_fixture(id), do: Enum.find(@anime_cases, &(&1["id"] == id))

  defp normalize_fixture_mtimes(fixture) do
    mtime = "2026-07-13T12:00:00"

    fixture =
      update_in(fixture["inventory"], &Enum.map(&1, fn file -> Map.put(file, "mtime", mtime) end))

    update_in(fixture["expected"]["decisions"]["files"], fn files ->
      Enum.map(files, &Map.put(&1, "mtime", mtime))
    end)
  end

  defp anime_grab(fixture) do
    series = %Series{title: "Frieren", year: 2023, tmdb_id: 209_867}

    episodes =
      Enum.map(fixture["episodes"], fn episode ->
        %Episode{
          id: episode["id"],
          episode_number: episode["episode_number"],
          season: %Season{
            season_number: episode["season_number"],
            series: series
          }
        }
      end)

    %Grab{content_path: fixture["absolute_download_root"], episodes: episodes}
  end

  defp anime_preflight(fixture, inventory \\ nil) do
    inventory = inventory || fixture["inventory"]
    decision_files = fixture["expected"]["decisions"]["files"]

    decisions =
      Map.put(
        fixture["expected"]["decisions"],
        "files",
        Enum.map(inventory, fn identity ->
          decision =
            Enum.find(decision_files, %{}, &(&1["relative_path"] == identity["relative_path"]))

          Map.merge(decision, identity)
        end)
      )

    assignments =
      Enum.map(fixture["expected"]["assignments"] || fixture["before_assignments"], fn
        {relative_path, episode_ids} ->
          %{relative_path: relative_path, episode_ids: episode_ids}
      end)

    %{assignments: assignments, decisions: decisions, folder?: true}
  end

  defp stub_anime_filesystem(fixture, opts \\ []) do
    inventory = Keyword.get(opts, :inventory, fixture["inventory"])
    root = fixture["absolute_download_root"]
    fail_on = Keyword.get(opts, :fail_on)

    files =
      Map.new(inventory, fn entry ->
        {Path.join(root, entry["relative_path"]), anime_file_stat(entry)}
      end)

    {:ok, virtual} = Agent.start_link(fn -> %{files: files, links: []} end)

    stub(Cinder.Library.FilesystemMock, :dir?, &(&1 == root))

    stub(Cinder.Library.FilesystemMock, :find_files, fn ^root ->
      {:ok,
       Enum.map(inventory, fn entry ->
         {Path.join(root, entry["relative_path"]), entry["size"]}
       end)}
    end)

    stub(Cinder.Library.FilesystemMock, :lstat, fn path ->
      virtual_lstat(virtual, path)
    end)

    stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _path -> :ok end)

    stub(Cinder.Library.FilesystemMock, :ln, fn source, target ->
      anime_link(virtual, source, target, fail_on)
    end)

    stub(Cinder.Library.FilesystemMock, :rm, fn path ->
      Agent.update(virtual, fn state -> %{state | files: Map.delete(state.files, path)} end)
      :ok
    end)

    stub(Cinder.Library.FilesystemMock, :rmdir, fn _path -> {:error, :enotempty} end)
    stub(Cinder.Library.FilesystemMock, :rename, fn _source, _target -> :ok end)

    virtual
  end

  defp enable_media_info do
    saved = Application.get_env(:cinder, :media_info)
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:cinder, :media_info, saved),
        else: Application.delete_env(:cinder, :media_info)
    end)
  end

  defp release_policy_snapshot do
    %{
      "version" => 1,
      "required_audio_languages" => ["ja", "fr"],
      "required_embedded_subtitle_languages" => ["fr"],
      "release_group" => "subsplease",
      "release_title" => "Anime.Release"
    }
  end

  defp policy_report(overrides \\ []) do
    Map.merge(
      %{
        audio: ["ja", "fr"],
        subtitles: ["fr"],
        audio_unknown?: false,
        subtitle_unknown?: false
      },
      Map.new(overrides)
    )
  end

  defp anime_file_stat(entry) do
    %File.Stat{
      type: :regular,
      size: entry["size"],
      major_device: entry["major_device"],
      inode: entry["inode"],
      mtime: entry["mtime"] |> NaiveDateTime.from_iso8601!() |> NaiveDateTime.to_erl()
    }
  end

  defp anime_link(virtual, source, target, fail_on) do
    if stage_failure?(target, fail_on),
      do: {:error, :eacces},
      else: link_virtual_file(virtual, source, target)
  end

  defp stage_failure?(target, fail_on) when is_binary(fail_on),
    do:
      String.contains?(target, fail_on) &&
        Cinder.LibraryStubs.candidate_path?(target)

  defp stage_failure?(_target, _fail_on), do: false

  defp virtual_lstat(virtual, path) do
    case Agent.get(virtual, fn state -> Map.fetch(state.files, path) end) do
      {:ok, stat} -> {:ok, stat}
      :error -> {:error, :enoent}
    end
  end

  defp link_virtual_file(virtual, source, target) do
    Agent.get_and_update(virtual, fn state ->
      case Map.fetch(state.files, source) do
        {:ok, stat} ->
          {:ok,
           %{
             state
             | files: Map.put(state.files, target, stat),
               links: [{source, target} | state.links]
           }}

        :error ->
          {{:error, :enoent}, state}
      end
    end)
  end

  defp next_call(agent, default) do
    Agent.get_and_update(agent, fn
      [value | rest] -> {value, rest}
      [] -> {default, []}
    end)
  end
end
