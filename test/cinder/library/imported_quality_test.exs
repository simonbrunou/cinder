defmodule Cinder.Library.ImportedQualityTest do
  # Not async: the probe tests switch the global `:media_info` implementation on.
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures
  import ExUnit.CaptureLog
  import Mox

  alias Cinder.Catalog.{Episode, Movie, MovieLifecycle}
  alias Cinder.{ConfigCase, LibraryStubs}
  alias Cinder.Library
  alias Cinder.Library.{ImportedQuality, MediaInfoMock, StagedImport}

  setup :verify_on_exit!

  defp probe_with_mock, do: ConfigCase.put_env(media_info: MediaInfoMock)

  # Real movie and TV libraries on a temp dir, so imports stage and commit for real, plus a
  # download file and a library file with one sidecar each.
  defp real_disk(%{tmp_dir: tmp}) do
    downloads = Path.join(tmp, "downloads")
    movies = Path.join(tmp, "movies")
    dest = Path.join([movies, "Movie (2020)", "Movie (2020).mkv"])
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, "video")
    File.write!(Path.rootname(dest) <> ".en.srt", "1")

    ConfigCase.put_env(
      filesystem: Cinder.Library.Filesystem.Disk,
      path_policy: Cinder.Library.PathPolicy,
      import_roots: [downloads],
      movies_library_path: movies,
      tv_library_path: Path.join(tmp, "tv")
    )

    %{downloads: downloads, dest: dest}
  end

  describe "capture/3" do
    test "probes a file with no cached report, and a failed probe records no languages" do
      probe_with_mock()

      expect(MediaInfoMock, :probe, 2, fn
        "/dl/good.mkv" -> {:ok, %{audio: ["de"], subtitles: ["en"], default_audio: "de"}}
        "/dl/bad.mkv" -> {:error, :enoent}
      end)

      good = ImportedQuality.capture("/dl/good.mkv", [{"/dl/good.mkv", 1}])
      assert {good.audio_languages, good.embedded_subtitles} == {["de"], ["en"]}
      assert good.default_audio_language == "de"

      log =
        capture_log(fn ->
          bad = ImportedQuality.capture("/dl/bad.mkv", [{"/dl/bad.mkv", 1}])
          assert {bad.audio_languages, bad.embedded_subtitles} == {[], []}
        end)

      assert log =~ "media-info probe failed for /dl/bad.mkv"
    end
  end

  describe "for_outcome/4" do
    @describetag :tmp_dir
    setup :real_disk

    @incoming %ImportedQuality{
      resolution: "2160p",
      size: 9,
      language: nil,
      source: "web",
      audio_languages: ["en"],
      default_audio_language: "en",
      embedded_subtitles: [],
      sidecar_subtitles: []
    }

    @recorded %Movie{
      imported_resolution: "1080p",
      imported_size: 5,
      imported_language: nil,
      imported_source: "bluray",
      imported_audio_languages: ["fr"],
      imported_default_audio_language: "fr",
      imported_embedded_subtitles: ["fr"],
      imported_sidecar_subtitles: ["fr"]
    }

    # With no `release_sidecars:` (a single-file download) the commit links none, so the row
    # keeps its whole recorded quality, sidecar list included.
    test "an untouched file keeps what its row recorded", ctx do
      assert ImportedQuality.for_outcome(@incoming, :same_file, @recorded, dest: ctx.dest) ==
               ImportedQuality.of(@recorded)

      log =
        capture_log(fn ->
          assert ImportedQuality.for_outcome(@incoming, :kept, @recorded, dest: ctx.dest) ==
                   ImportedQuality.of(@recorded)
        end)

      assert log =~ ~s(kept existing "1080p" file at #{ctx.dest})
    end

    # Issue #1419: the file is the release's own video and the commit links the release's
    # sidecars next to it, so a recorded row that is not forced keeps its ranked and probed fields
    # and lists the sidecars at `dest`, then the release's.
    # The row's own `["fr"]` is not on disk and drops out.
    test "an untouched file under a recorded row lists the sidecars the commit links", ctx do
      for {release, sidecars} <- [{["de"], ["en", "de"]}, {["en"], ["en"]}, {[], ["en"]}] do
        assert ImportedQuality.for_outcome(@incoming, :same_file, @recorded,
                 dest: ctx.dest,
                 release_sidecars: release
               ) == %{ImportedQuality.of(@recorded) | sidecar_subtitles: sidecars}
      end
    end

    # Issue #128: a row with an unrecorded quality adopts the file it found, sidecars included.
    @tag :capture_log
    test "an untouched file under an unrecorded row adopts the incoming quality", ctx do
      unrecorded = %Movie{imported_sidecar_subtitles: ["de"]}
      assert ImportedQuality.unrecorded?(ImportedQuality.of(unrecorded))

      for outcome <- [:same_file, :kept] do
        assert ImportedQuality.for_outcome(@incoming, outcome, unrecorded, dest: ctx.dest) ==
                 %{@incoming | sidecar_subtitles: ["en"]}
      end
    end
  end

  describe "declined/3" do
    @staged %ImportedQuality{resolution: "720p", size: 3, sidecar_subtitles: ["fr"]}

    test "a decline that placed the file records its stage's quality" do
      assert ImportedQuality.declined(@staged, :placed, %Episode{}) == @staged
    end

    # Issue #822: the file is the release's own video. An unrecorded row takes the stage's sidecar
    # list, which then holds the release's (`for_outcome/4`), but none of the release's parse.
    test "a decline onto the release's own video keeps the row's quality and takes the sidecars" do
      row = %Episode{imported_sidecar_subtitles: nil}

      assert ImportedQuality.declined(@staged, :same_file, row) ==
               %{ImportedQuality.of(row) | sidecar_subtitles: ["fr"]}
    end
  end

  # Issue #921: a stacked movie's record merges its parts here, not in the stager.
  describe "merge_parts/1" do
    @cd1 %ImportedQuality{
      resolution: "1080p",
      size: 7,
      language: "FRENCH",
      source: "bluray",
      audio_languages: ["fr"],
      default_audio_language: "fr",
      embedded_subtitles: ["fr"],
      sidecar_subtitles: ["fr", "en"]
    }

    @cd2 %ImportedQuality{
      resolution: "720p",
      size: 3,
      language: nil,
      source: "web",
      audio_languages: ["en"],
      default_audio_language: "en",
      embedded_subtitles: ["en"],
      sidecar_subtitles: ["de", "en"]
    }

    test "returns one part's quality unchanged" do
      for sidecars <- [nil, [], ["fr", "fr"]] do
        part = %{@cd1 | sidecar_subtitles: sidecars}
        assert ImportedQuality.merge_parts([part]) == part
      end
    end

    # A nil list means "never scanned" (`of/1`), and `[]` would record "scanned, none".
    test "keeps nil only when every part's list is nil" do
      nil1 = %{@cd1 | sidecar_subtitles: nil}
      nil2 = %{@cd2 | sidecar_subtitles: nil}

      assert ImportedQuality.merge_parts([nil1, nil2]) == nil1

      assert ImportedQuality.merge_parts([nil1, @cd2]) == %{
               @cd1
               | sidecar_subtitles: ["de", "en"]
             }

      assert ImportedQuality.merge_parts([@cd1, nil2]) == @cd1

      assert ImportedQuality.merge_parts([nil1, %{@cd2 | sidecar_subtitles: []}]) == %{
               @cd1
               | sidecar_subtitles: []
             }
    end
  end

  # Issue #921: a row recorded before the media-info columns can hold a nil sidecar list. A part
  # whose library file is the release's own video lists the sidecars its commit links (#1419).
  describe "a stacked movie through Library.stage_movie/2" do
    @describetag :tmp_dir
    setup [:real_disk, :stacked_movie]

    # Issue #1419: every part is the release's own video, so the commit links the release's
    # sidecars next to each, and each part's record lists them. Only the second part has one, so
    # the merged list is its `fr`.
    test "a row with no sidecar list takes the parts' lists when every part is the download's file",
         ctx do
      assert {:ok, staged} = Library.stage_movie(ctx.row)

      assert StagedImport.record(staged).quality ==
               %{ImportedQuality.of(ctx.row) | sidecar_subtitles: ["fr"]}

      assert_imports(ctx.row, staged, ["fr"])
    end
  end

  # The import commits and the row stores `sidecars`.
  defp assert_imports(row, staged, sidecars) do
    assert {:ok, _available} = MovieLifecycle.import_staged(row, staged)
    LibraryStubs.await_subtitle_tasks()
    stored = Repo.get!(Movie, row.id)
    assert {stored.status, stored.imported_sidecar_subtitles} == {:available, sidecars}
  end

  # A two-part release imported once, and its row as a row recorded before the media-info columns
  # holds it: a recorded quality and a nil sidecar list. Only the second part has a sidecar.
  defp stacked_movie(%{downloads: downloads}) do
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
    release = "Epic.1960.1080p.BluRay-GRP"
    folder = Path.join(downloads, release)
    File.mkdir_p!(folder)
    for part <- ["CD1", "CD2"], do: File.write!(Path.join(folder, "Epic.#{part}.mkv"), part)
    File.write!(Path.join(folder, "Epic.CD2.fr.srt"), "1")

    movie =
      movie_fixture(%{
        title: "Epic",
        year: 1960,
        status: :downloaded,
        content_path: folder,
        release_title: release
      })

    {:ok, staged} = Library.stage_movie(movie)
    :ok = LibraryStubs.commit_staged(staged)
    LibraryStubs.await_subtitle_tasks()
    record = StagedImport.record(staged)

    row =
      struct!(
        %{movie | file_path: record.file_path, part_file_paths: record.part_file_paths},
        ImportedQuality.columns(%{record.quality | sidecar_subtitles: nil}, Movie)
      )

    %{row: row, library: [record.file_path | record.part_file_paths]}
  end

  describe "of/1 and columns/2" do
    for schema <- [Movie, Episode] do
      test "a stored #{inspect(schema)} row reads back raw and writes back unchanged" do
        schema = unquote(schema)

        row =
          struct!(schema,
            imported_resolution: "1080p",
            imported_size: 7,
            imported_language: nil,
            imported_source: "bluray",
            imported_audio_languages: nil,
            imported_default_audio_language: "en",
            imported_embedded_subtitles: [],
            imported_sidecar_subtitles: ["fr"]
          )

        assert %ImportedQuality{
                 resolution: "1080p",
                 size: 7,
                 language: nil,
                 source: "bluray",
                 audio_languages: nil,
                 default_audio_language: "en",
                 embedded_subtitles: [],
                 sidecar_subtitles: ["fr"]
               } = quality = ImportedQuality.of(row)

        assert ImportedQuality.columns(quality, schema) ==
                 Map.take(Map.from_struct(row), ImportedQuality.column_names(schema))
      end
    end
  end
end
