defmodule Cinder.LibrarySubtitlesTest do
  # async: false — this test opts the subtitles feature ON by mutating the shared
  # Cinder.Subtitles.Provider.OpenSubtitles :languages config (blank by default in
  # config/test.exs specifically so the async:true library_test.exs suite is unaffected). That
  # global mutation would race concurrently-running async tests, so this file — like
  # subtitles_test.exs — stays async: false and merges (not replaces) the config to preserve
  # base_url/api_key/req_options for anything else reading it.
  #
  # The import-time fetch now runs on a supervised Task (off the poller tick), so the provider call
  # happens in a *different* process than the test: set_mox_from_context puts Mox in global mode so
  # that task can use these expectations, and each test blocks on assert_receive until the task has
  # actually dispatched the fetch.
  # DataCase (not bare ExUnit.Case): stage_movie now writes an ImportStage journal row.
  use Cinder.DataCase, async: false

  import Mox

  alias Cinder.Catalog.Movie
  alias Cinder.{Library, LibraryStubs, Subtitles}
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Library.StagedImport

  setup :set_mox_from_context
  setup :verify_on_exit!

  @tv_lib "/tmp/cinder-test-tv-library"
  @gb 1_000_000_000

  # Stands in for an earlier module's fire-and-forget import that leaves a task in the shared
  # Fetcher: the task reads the wanted languages only once its criteria thunk returns, i.e. late
  # enough to land after this module's setup has switched subtitles on (see the drain below).
  setup context do
    if context[:stale_fetcher_job] do
      Subtitles.fetch_after_import(
        fn ->
          Process.sleep(300)
          %{tmdb_id: 1, season: 1, episode: 1}
        end,
        "#{@tv_lib}/Show (2008) {tmdb-1}/Season 01/Show (2008) {tmdb-1} - S01E01.mkv",
        :tv,
        []
      )
    end

    :ok
  end

  # #685: the Fetcher is one process shared by the whole suite and most import tests enqueue onto
  # it without waiting. A task left over from an earlier test or module can still be in flight
  # when the setup below switches subtitles on and the test installs its expectations; its provider
  # search then consumes one of THIS test's expected calls and the test's own fetch never reaches
  # the provider. Let every previously-enqueued task finish first, while subtitles are still off
  # and no expectations exist.
  setup do
    LibraryStubs.await_subtitle_tasks()
    :ok
  end

  setup do
    saved = Application.get_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, [])
    subtitle_fs = start_supervised!({Agent, fn -> %{} end})

    on_exit(fn ->
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, saved)
    end)

    Application.put_env(
      :cinder,
      Cinder.Subtitles.Provider.OpenSubtitles,
      Keyword.put(saved, :languages, "en")
    )

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)

    stub(Cinder.Library.FilesystemMock, :read, fn path ->
      case Agent.get(subtitle_fs, &Map.get(&1, path)) do
        content when is_binary(content) -> {:ok, content}
        _ -> {:error, :enoent}
      end
    end)

    write = fn path, content ->
      content = IO.iodata_to_binary(content)

      Agent.update(subtitle_fs, fn files ->
        files
        |> Map.put(path, content)
        |> Map.update(:writes, [{path, content}], &[{path, content} | &1])
      end)

      :ok
    end

    stub(Cinder.Library.FilesystemMock, :write, write)
    stub(Cinder.Library.FilesystemMock, :chmod, fn _path, _mode -> :ok end)
    stub(Cinder.Library.FilesystemMock, :write_exclusive, write)

    stub(Cinder.Library.FilesystemMock, :rename, fn source, dest ->
      Agent.get_and_update(subtitle_fs, fn files ->
        {:ok, files |> Map.delete(source) |> Map.put(dest, Map.fetch!(files, source))}
      end)
    end)

    stub(Cinder.Library.FilesystemMock, :lstat, fn path ->
      if Agent.get(subtitle_fs, &Map.has_key?(&1, path)) do
        {:ok, %File.Stat{type: :regular, size: 1}}
      else
        {:error, :enoent}
      end
    end)

    # An import now looks for the video's own track first (spec 069): these files carry none.
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn _video -> {:ok, []} end)

    {:ok, subtitle_fs: subtitle_fs}
  end

  defp commit!(staged), do: LibraryStubs.commit_staged(staged)

  # The subtitle half of an import against a real library under `tmp`: the sidecar a download
  # replaces is published through real descriptors (`AtomicFile`), so the filesystem mock
  # delegates to `Disk`, and only the staged video keeps its stubs. Manifest writes are still
  # recorded in `fs`'s `:writes`.
  defp real_subtitle_library!(tmp, root_key, fs) do
    library = Path.join(tmp, "library")
    saved = Application.fetch_env!(:cinder, root_key)
    on_exit(fn -> Application.put_env(:cinder, root_key, saved) end)
    Application.put_env(:cinder, root_key, library)

    stub_with(Cinder.Library.FilesystemMock, Disk)
    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)
    stub(Cinder.Library.FilesystemMock, :backing_identity, fn _ -> {:error, :outside_roots} end)

    stub(Cinder.Library.FilesystemMock, :rm, fn path ->
      if LibraryStubs.staging_path?(path), do: :ok, else: Disk.rm(path)
    end)

    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn path, content ->
      Agent.update(fs, fn files ->
        Map.update(files, :writes, [{path, content}], &[{path, content} | &1])
      end)

      Disk.write_exclusive(path, content)
    end)

    library
  end

  defp staged_video_lstat(path, size) do
    if LibraryStubs.candidate_path?(path),
      do: {:ok, %File.Stat{size: size, inode: 2, major_device: 1}},
      else: Disk.lstat(path)
  end

  defp stub_release_sidecar_link(source_sidecar, dest_sidecar) do
    stub(Cinder.Library.FilesystemMock, :ln, fn
      ^source_sidecar, ^dest_sidecar ->
        File.mkdir_p!(Path.dirname(dest_sidecar))
        File.write!(dest_sidecar, "release SRT")

      _src, _dest ->
        :ok
    end)
  end

  @tag :tmp_dir
  test "folder movie import passes linked sidecars to the movies subtitle task", %{
    subtitle_fs: fs,
    tmp_dir: tmp
  } do
    parent = self()
    library = real_subtitle_library!(tmp, :movies_library_path, fs)

    movie = %Movie{
      title: "Heat",
      year: 1995,
      tmdb_id: 949,
      imdb_id: "tt0113277",
      file_path: "/dl/Heat"
    }

    source = "/dl/Heat/Movie.mkv"
    source_sidecar = "/dl/Heat/Movie.en.srt"
    dest = "#{library}/Heat (1995) {tmdb-949}/Heat (1995) {tmdb-949}.mkv"
    dest_sidecar = Path.rootname(dest) <> ".en.srt"

    # Probed both during staging (resolve_source) and again at commit (the sidecar scan
    # re-checks the source dir); stubbed rather than pinned to an exact count.
    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)

    stub(Cinder.Library.FilesystemMock, :find_files, fn "/dl/Heat" ->
      {:ok, [{source, 1 * @gb}, {source_sidecar, 1_000}]}
    end)

    stub(Cinder.Library.FilesystemMock, :lstat, fn
      ^source -> {:ok, %File.Stat{size: 1 * @gb, inode: 1}}
      path -> staged_video_lstat(path, 1 * @gb)
    end)

    stub_release_sidecar_link(source_sidecar, dest_sidecar)

    expect(Cinder.Library.MediaServerMock, :scan, 2, fn :movies ->
      send(parent, :movie_scan)
      :ok
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn %{imdb_id: "tt0113277", languages: ["en"]} ->
      send(parent, :subtitle_search)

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

    expect(Cinder.Subtitles.ProviderMock, :download, fn 7 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nreplacement SRT\n\n"}
    end)

    assert {:ok, stage} = Library.stage_movie(movie)
    assert %{file_path: ^dest, quality: quality} = StagedImport.record(stage)
    assert quality.sidecar_subtitles == ["en"]
    assert :ok = commit!(stage)

    # The first scan comes from the commit itself; the search and the second scan come from the
    # Fetcher's task, which publishes through real Disk subprocesses and outlasted a 5 s
    # assert_receive on a loaded runner (#1007). Drain the Fetcher, then read the mailbox.
    LibraryStubs.await_subtitle_tasks()
    assert_received :movie_scan
    assert_received :subtitle_search
    assert_received :movie_scan

    assert Enum.any?(Agent.get(fs, &Map.get(&1, :writes, [])), fn {_path, content} ->
             content =~ "release_sidecar"
           end)
  end
end
