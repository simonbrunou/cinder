defmodule Cinder.Library.KeptFileSidecarsTest do
  @moduledoc """
  #784: an import whose destination already holds a better file keeps that file (the `:kept`
  outcome). The declined release's sidecars must not land next to it: they were timed for the
  release's video, and the kept file's recorded sidecar list would no longer match the disk. #291
  fixed the arbitrated TV decline; these cover the movie import and the plain TV import.

  #822: when the file at the destination is the release's own video (the `:same_file` outcome), the
  commit links the release's sidecars next to it, and the record lists them.

  #918: the subtitle manifest takes over only the sidecars the commit placed, or ones it already
  tracks. A subtitle the user put next to the video stays theirs, so no fetch overwrites it.

  Real temp directories throughout: what is under test is which subtitle files land on disk.
  """
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures
  import Mox

  alias Cinder.{ConfigCase, Library, LibraryStubs, Subtitles}
  alias Cinder.Library.{MediaServerMock, StagedImport}
  alias Cinder.Subtitles.{Manifest, ProviderMock}

  @moduletag :tmp_dir

  # An in-progress replacement cleanup, which a re-mark must never erase.
  @cleanup_journal %{
    "status" => "aligned",
    "method" => "manual",
    "moviehash" => nil,
    "source_sha256" => String.duplicate("a", 64),
    "applied_sha256" => String.duplicate("b", 64),
    "offset_ms" => 1000,
    "rate" => 1.0
  }

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{tmp_dir: tmp} do
    downloads = Path.join(tmp, "downloads")
    movies = Path.join(tmp, "movies")
    tv = Path.join(tmp, "tv")
    Enum.each([downloads, movies, tv], &File.mkdir_p!/1)

    ConfigCase.put_env(
      filesystem: Cinder.Library.Filesystem.Disk,
      path_policy: Cinder.Library.PathPolicy,
      import_roots: [downloads],
      explicit_import_roots: [downloads],
      movies_library_path: movies,
      tv_library_path: tv,
      move_on_import: false
    )

    {:ok, downloads: downloads, movies: movies, tv: tv}
  end

  # #822: the record is what the post-import subtitle fetch reads as the languages the release
  # brought, so it must list the sidecars the commit links next to the release's own video.
  describe "an import whose destination already holds the release's own video" do
    # A single-file download brings no sidecars: the subtitle beside it in the downloads folder
    # belongs to nothing this import knows about.
    test "a single-file download records and links none", %{
      downloads: downloads,
      movies: movies
    } do
      for {tmdb_id, opts, row} <- [{8224, [replace: true], :recorded}, {8225, [], :unrecorded}] do
        name = "Movie.2020.720p.WEB-GRP-#{tmdb_id}"
        file = Path.join(downloads, name <> ".mkv")
        File.write!(file, "release")
        File.write!(Path.join(downloads, name <> ".fr.srt"), "1")
        dest = release_video_at(file, movie_dest(movies, tmdb_id))
        movie = same_file_movie(tmdb_id, file, row_attrs(row, dest))

        expect_scan(:movies)

        assert {:ok, staged} = Library.stage_movie(movie, opts)
        assert %{file_path: ^dest, quality: quality} = StagedImport.record(staged)
        assert :ok = LibraryStubs.commit_staged(staged)

        # Positive anchor: the commit ran its effects, so the empty lists are not vacuous.
        assert_receive {:scanned, :movies}
        LibraryStubs.await_subtitle_tasks()
        assert quality.sidecar_subtitles == []
        assert sidecars_on_disk(dest) == []
      end
    end
  end

  # #918: every stager hands the commit's subtitle task the sidecar languages it recorded next to
  # the file, and the task marks a language only when the commit placed its canonical
  # `<video>.<lang>.srt` or the manifest already tracks it. Each test puts the user's own canonical
  # sidecar for a recorded language at the destination. A sidecar the commit placed (French,
  # unless the test says otherwise) is the positive anchor: the marking ran.
  describe "the subtitle manifest after an import" do
    # A tracked language is marked as before #918: re-marked as a release sidecar unless
    # `keep_registered?` protects it (a hash-verified track, an in-progress cleanup journal).
    test "an import keeps marking the sidecars the manifest already tracks", %{
      downloads: downloads,
      movies: movies
    } do
      folder = release_folder(downloads, "Movie.2020.720p.WEB-GRP")
      dest = release_video_at(folder_video(folder), movie_dest(movies, 9187))
      Enum.each(["de", "en", "fr", "it"], &hand_placed!(dest, &1))

      File.write!(
        Manifest.path(dest),
        LibraryStubs.subtitle_manifest_json(dest, %{
          "en" => %{"origin" => "translated"},
          "fr" => %{"origin" => "opensubtitles_hash"},
          "de" => %{
            "origin" => "opensubtitles_id",
            "managed_sha256" => String.duplicate("c", 64),
            "replacement_cleanup_sync" => @cleanup_journal
          }
        })
      )

      movie =
        same_file_movie(9187, folder, %{
          file_path: dest,
          imported_resolution: "720p",
          imported_source: "WEBDL",
          imported_size: 7
        })

      expect_scan(:movies)

      assert {:ok, staged} = Library.stage_movie(movie, replace: true)
      assert %{file_path: ^dest, quality: quality} = StagedImport.record(staged)
      assert :ok = LibraryStubs.commit_staged(staged)

      assert_receive {:scanned, :movies}
      LibraryStubs.await_subtitle_tasks()
      assert Enum.sort(quality.sidecar_subtitles) == ["de", "en", "fr", "it"]

      tracks = Manifest.read(dest).tracks
      assert tracks["en"].origin == "release_sidecar"
      assert tracks["fr"].origin == "opensubtitles_hash"
      assert tracks["de"].origin == "opensubtitles_id"
      assert tracks["de"].replacement_cleanup_sync.source_sha256 == String.duplicate("a", 64)
      refute managed?(dest, "it")
    end

    # The import's own subtitle task fetches right after the marking, so a hand-placed sidecar the
    # marking took over would be overwritten at once.
    test "the import's own subtitle fetch leaves a hand-placed sidecar's bytes unchanged", %{
      downloads: downloads,
      movies: movies
    } do
      # Earlier tasks run while subtitles are still off (#685).
      LibraryStubs.await_subtitle_tasks()
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "en")
      stub_en_provider()
      dest = forced_reimport_with_hand_placed_en!(downloads, movies, 9188)

      # Positive anchor: the fetch found an `en` candidate, so only the manifest kept it out.
      assert_received {:searched, "en"}
      refute_received {:downloaded, _file_id}
      assert hand_placed?(dest, "en")
      refute managed?(dest, "en")
    end

    # An import with subtitles off marks without fetching; a sweep's fetch then runs once they are
    # on.
    test "a later subtitle fetch leaves a hand-placed sidecar's bytes unchanged", %{
      downloads: downloads,
      movies: movies
    } do
      stub_en_provider()
      dest = forced_reimport_with_hand_placed_en!(downloads, movies, 9191)
      refute_received {:searched, _language}
      # Positive anchor: the marking ran and took the fr the commit linked.
      assert managed?(dest, "fr")

      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "en")
      assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, dest, :movies)

      assert_received {:searched, "en"}
      refute_received {:downloaded, _file_id}
      assert hand_placed?(dest, "en")
      refute managed?(dest, "en")
    end
  end

  # A forced re-import of a folder release onto its own video, next to which the user put an
  # `en` sidecar the row records; returns the destination once the commit's subtitle task ran.
  defp forced_reimport_with_hand_placed_en!(downloads, movies, tmdb_id) do
    folder = release_folder(downloads, "Movie.2020.720p.WEB-GRP")
    dest = release_video_at(folder_video(folder), movie_dest(movies, tmdb_id))
    hand_placed!(dest, "en")

    movie =
      same_file_movie(tmdb_id, folder, %{
        file_path: dest,
        imported_resolution: "720p",
        imported_source: "WEBDL",
        imported_size: 7,
        imported_sidecar_subtitles: ["en"]
      })

    assert {:ok, staged} = Library.stage_movie(movie, replace: true)
    assert :ok = LibraryStubs.commit_staged(staged)
    LibraryStubs.await_subtitle_tasks()
    dest
  end

  # A provider with an `en` candidate for any search, and a download that would replace the
  # sidecar. The commit's scan and a subtitle publication's scan both pass.
  defp stub_en_provider do
    parent = self()

    stub(MediaServerMock, :scan, fn kind ->
      send(parent, {:scanned, kind})
      :ok
    end)

    stub(ProviderMock, :search, fn %{languages: [language]} ->
      send(parent, {:searched, language})
      {:ok, [%{file_id: 1, language: language, downloads: 1}]}
    end)

    stub(ProviderMock, :download, fn file_id ->
      send(parent, {:downloaded, file_id})
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nPROVIDER\n\n"}
    end)
  end

  # A release folder: one video named after the folder, and its sidecars (French by default).
  defp release_folder(downloads, name, sidecars \\ ["fr.srt"]) do
    folder = Path.join(downloads, name)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, name <> ".mkv"), "release")
    Enum.each(sidecars, &File.write!(Path.join(folder, "#{name}.#{&1}"), "1"))
    folder
  end

  defp folder_video(folder), do: Path.join(folder, Path.basename(folder) <> ".mkv")

  # The release's own video at `dest`, one inode: what a replay or a forced re-import finds there.
  defp release_video_at(video, dest) do
    File.mkdir_p!(Path.dirname(dest))
    File.ln!(video, dest)
    dest
  end

  # `part` is a stack part's suffix (`Naming.movie_part_dest/4`).
  defp movie_dest(movies, tmdb_id, part \\ "") do
    name = "Movie (2020) {tmdb-#{tmdb_id}}"
    Path.join([movies, name, name <> part <> ".mkv"])
  end

  defp same_file_movie(tmdb_id, content_path, attrs) do
    %{
      tmdb_id: tmdb_id,
      title: "Movie",
      year: 2020,
      status: :downloaded,
      content_path: content_path,
      release_title: "Movie.2020.720p.WEB-GRP"
    }
    |> Map.merge(attrs)
    |> movie_fixture()
  end

  # A row that holds `dest` with a recorded quality, or one that holds nothing and records nothing.
  defp row_attrs(:recorded, dest),
    do: %{file_path: dest, imported_resolution: "720p", imported_size: 7}

  defp row_attrs(:unrecorded, _dest), do: %{}

  # The languages of the `<video stem>.<language>.srt` files next to `video`, sorted. No glob: the
  # `{tmdb-N}` in a library name is a wildcard alternation.
  defp sidecars_on_disk(video) do
    prefix = Path.basename(Path.rootname(video)) <> "."

    video
    |> Path.dirname()
    |> File.ls!()
    |> Enum.filter(&(String.starts_with?(&1, prefix) and Path.extname(&1) == ".srt"))
    |> Enum.map(&(&1 |> String.replace_prefix(prefix, "") |> Path.rootname()))
    |> Enum.sort()
  end

  defp managed?(video, language), do: video |> Manifest.read() |> Manifest.managed?(language)

  # The user's own `<video>.<language>.srt`, with bytes no release or provider writes.
  defp hand_placed!(video, language),
    do: File.write!(Path.rootname(video) <> ".#{language}.srt", "hand #{language}")

  defp hand_placed?(video, language),
    do: File.read!(Path.rootname(video) <> ".#{language}.srt") == "hand #{language}"

  # The commit's media-server scan runs in this process; it is the proof the effects ran.
  defp expect_scan(kind) do
    parent = self()

    expect(MediaServerMock, :scan, fn ^kind ->
      send(parent, {:scanned, kind})
      :ok
    end)
  end
end
