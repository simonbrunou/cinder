defmodule Cinder.LibraryMediaInfoTest do
  # async: false — toggles the optional :media_info impl via Application env for this module only.
  # DataCase (not bare ExUnit.Case): stage_movie now writes an ImportStage journal row.
  use Cinder.DataCase, async: false

  import Mox
  import ExUnit.CaptureLog

  alias Cinder.Catalog.{Episode, Movie, Season, Series}
  alias Cinder.Library
  alias Cinder.Library.StagedImport

  @tv_lib "/tmp/cinder-test-tv-library"

  @lib "/tmp/cinder-test-library"
  @source "/dl/movie.mkv"
  @dest "#{@lib}/Movie (2024) {tmdb-42}/Movie (2024) {tmdb-42}.mkv"

  setup :verify_on_exit!

  setup do
    stub(Cinder.Library.FilesystemMock, :chmod, fn _path, _mode -> :ok end)

    # Enable the optional audio probe for this module (disabled by default in config/test.exs).
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
    on_exit(fn -> Application.delete_env(:cinder, :media_info) end)
    :ok
  end

  # A French movie ('original' → wants French audio) downloaded as a single file.
  defp french_movie do
    %Movie{
      title: "Movie",
      year: 2024,
      tmdb_id: 42,
      file_path: @source,
      preferred_language: "original",
      original_language: "fr"
    }
  end

  # The primary file a successful `stage_movie/2` staged.
  defp staged_dest({:ok, staged}), do: {:ok, StagedImport.record(staged).file_path}
  defp staged_dest(error), do: error

  test "parks a confirmed wrong-language file without importing it" do
    expect(Cinder.Library.FilesystemMock, :dir?, fn @source -> false end)

    expect(Cinder.Library.MediaInfoMock, :probe, fn @source ->
      {:ok, %{audio: ["hun"], subtitles: []}}
    end)

    # No lstat/mkdir_p/ln/scan — the stage short-circuits before touching the filesystem further.

    assert {:error, :wrong_audio_language} = Library.stage_movie(french_movie())
  end

  test "imports when the probe reports no usable language (can't verify, don't over-park)" do
    stub(Cinder.Library.MediaInfoMock, :probe, fn @source ->
      {:ok, %{audio: [], subtitles: []}}
    end)

    Cinder.LibraryStubs.stub_import_ok(1)

    assert {:ok, @dest} = staged_dest(Library.stage_movie(french_movie()))
  end

  test "imports when the probe errors (e.g. ffprobe not installed)" do
    stub(Cinder.Library.MediaInfoMock, :probe, fn @source -> {:error, :enoent} end)
    Cinder.LibraryStubs.stub_import_ok(1)

    log =
      capture_log(fn ->
        assert {:ok, @dest} = staged_dest(Library.stage_movie(french_movie()))
      end)

    assert log =~ "media-info audio check skipped for /dl/movie.mkv: :enoent"
    assert log =~ "media-info probe failed for /dl/movie.mkv: {:error, :enoent}"
  end

  test "an 'any' pick still captures via probe but never parks (no wanted language to verify)" do
    # capture_media/1 probes on every import; with no wanted language verify_audio adds no park.
    stub(Cinder.Library.MediaInfoMock, :probe, fn @source ->
      {:ok, %{audio: ["eng"], subtitles: []}}
    end)

    Cinder.LibraryStubs.stub_import_ok(1)

    assert {:ok, @dest} =
             staged_dest(Library.stage_movie(%{french_movie() | preferred_language: "any"}))
  end

  test "imports for a language outside the registry (can't verify → don't false-park)" do
    # Croatian original_language ("hr") isn't in the registry, so the wanted set is unknown — the
    # correctly-Croatian file must import, not park.
    movie = %{french_movie() | original_language: "hr"}

    stub(Cinder.Library.MediaInfoMock, :probe, fn @source ->
      {:ok, %{audio: ["hrv"], subtitles: []}}
    end)

    Cinder.LibraryStubs.stub_import_ok(1)

    assert {:ok, @dest} = staged_dest(Library.stage_movie(movie))
  end

  # A release can spell the right title and hold another film. Only a clearly SHORTER file is
  # evidence of that (15% AND 10 minutes): an extended cut, PAL speed-up, or a short film a few
  # minutes off must still import, and a file the probe can't time can't be judged at all.
  test "rejects a movie file far shorter than its TMDB runtime, and nothing else" do
    Cinder.LibraryStubs.stub_import_ok(1)
    movie = %{french_movie() | preferred_language: "any"}

    cases = [
      {121, 98, :reject},
      {121, 102, :reject},
      {121, 104, :import},
      {121, 116, :import},
      {121, 160, :import},
      {50, 42, :import},
      {121, nil, :import},
      {nil, 98, :import}
    ]

    for {tmdb, file, expected} <- cases do
      duration = file && file * 60.0

      stub(Cinder.Library.MediaInfoMock, :probe, fn @source ->
        {:ok, %{audio: [], subtitles: [], duration: duration}}
      end)

      result = Library.stage_movie(%{movie | runtime: tmdb})

      case expected do
        :reject ->
          assert match?(
                   {:error,
                    {:release_policy_mismatch,
                     %{tmdb_runtime_minutes: ^tmdb, file_runtime_minutes: ^file}}},
                   result
                 ),
                 "#{file} min for a #{tmdb} min movie should be rejected"

        :import ->
          assert match?({:ok, @dest}, staged_dest(result)),
                 "#{inspect(file)} min for a #{inspect(tmdb)} min movie should import"

          {:ok, stage} = result
          StagedImport.rollback(stage)
      end
    end
  end

  # A French series ('original') episode with its season/series preloaded (what the TvPoller passes).
  defp french_ep(id, ep_num) do
    series = %Series{
      title: "Show",
      year: 2008,
      tmdb_id: 1,
      original_language: "fr",
      preferred_language: "original"
    }

    %Episode{id: id, episode_number: ep_num, season: %Season{season_number: 1, series: series}}
  end

  test "TV: a wrong-language episode file is dropped to unmatched; the right one imports" do
    files = [
      {"/dl/Show.S01E01.1080p.mkv", 3_000_000_000},
      {"/dl/Show.S01E02.1080p.mkv", 3_000_000_000}
    ]

    Cinder.LibraryStubs.stub_import_ok(3_000_000_000)
    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)
    stub(Cinder.Library.FilesystemMock, :find_files, fn _ -> {:ok, files} end)

    # E01 is French audio (kept); E02 is a Hungarian dub (dropped).
    stub(Cinder.Library.MediaInfoMock, :probe, fn
      "/dl/Show.S01E01.1080p.mkv" -> {:ok, %{audio: ["fra"], subtitles: []}}
      "/dl/Show.S01E02.1080p.mkv" -> {:ok, %{audio: ["hun"], subtitles: []}}
    end)

    log =
      capture_log(fn ->
        assert {:ok, staged, ["/dl/Show.S01E02.1080p.mkv"]} =
                 Library.stage_episodes("/dl", [french_ep(1, 1), french_ep(2, 2)])

        assert [{1, dest}] = Cinder.LibraryStubs.episode_dests(staged)

        assert dest ==
                 "#{@tv_lib}/Show (2008) {tmdb-1}/Season 01/Show (2008) {tmdb-1} - S01E01.mkv"
      end)

    assert log =~
             "import skipped 1 unmatched file(s): [\"/dl/Show.S01E02.1080p.mkv\"]"
  end

  test "TV: an all-wrong-language pack imports nothing (the grab then re-searches)" do
    files = [
      {"/dl/Show.S01E01.1080p.mkv", 3_000_000_000},
      {"/dl/Show.S01E02.1080p.mkv", 3_000_000_000}
    ]

    stub(Cinder.Library.FilesystemMock, :dir?, fn _ -> true end)
    stub(Cinder.Library.FilesystemMock, :find_files, fn _ -> {:ok, files} end)

    stub(Cinder.Library.MediaInfoMock, :probe, fn _ -> {:ok, %{audio: ["hun"], subtitles: []}} end)

    log =
      capture_log(fn ->
        assert {:ok, staged, unmatched} =
                 Library.stage_episodes("/dl", [french_ep(1, 1), french_ep(2, 2)])

        assert StagedImport.record(staged) == []

        assert Enum.sort(unmatched) ==
                 Enum.sort(["/dl/Show.S01E01.1080p.mkv", "/dl/Show.S01E02.1080p.mkv"])
      end)

    assert log =~ "import skipped 2 unmatched file(s):"
  end
end
