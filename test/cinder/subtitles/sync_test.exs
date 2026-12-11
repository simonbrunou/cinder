defmodule Cinder.Subtitles.SyncTest do
  use Cinder.DataCase, async: false

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1]
  import ExUnit.CaptureLog, only: [with_log: 1]
  import Mox

  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Subtitles.{Manifest, Moviehash, Sync}
  alias Cinder.Subtitles.SidecarTransaction.Backup
  alias Cinder.Test.DiskTask

  @moduletag :tmp_dir

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{tmp_dir: tmp} do
    keys = [
      :filesystem,
      :path_policy,
      :movies_library_path,
      :tv_library_path,
      :media_info,
      :subtitle_sync_engine,
      :subtitle_sync_engine_report,
      :filesystem_barrier,
      :filesystem_failure
    ]

    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})
    movies = Path.join(tmp, "movies")
    tv = Path.join(tmp, "tv")
    File.mkdir_p!(movies)
    File.mkdir_p!(tv)
    Application.put_env(:cinder, :filesystem, Cinder.Library.Filesystem.Disk)
    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :movies_library_path, movies)
    Application.put_env(:cinder, :tv_library_path, tv)
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
    Application.put_env(:cinder, :subtitle_sync_engine, Cinder.Subtitles.Sync.EngineMock)
    stub(Cinder.Library.MediaInfoMock, :frame_rate, fn _video -> {:ok, 24_000 / 1001} end)

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    video = Path.join(movies, "Movie/Movie.mkv")
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, String.duplicate("v", 131_072))
    %{video: video}
  end

  test "restores legacy embedded corrections before language-matched reanalysis", %{video: video} do
    path = managed_srt!(video, "fr")
    original = File.read!(path)
    corrected = shifted_subtitle(original)
    backup = owned_backup!(video, path, original, "fr")
    File.write!(path, corrected)

    assert :ok =
             Manifest.put_sync(video, "fr", %{
               status: "aligned",
               method: "embedded",
               moviehash: "stale-moviehash",
               source_sha256: digest(original),
               applied_sha256: digest(corrected),
               offset_ms: 1_000,
               rate: 1.0,
               score: 30.0,
               reason: nil
             })

    expect(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      {:ok, [%{index: 2, language: "en", forced?: false, default?: true, packet_count: 20}]}
    end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn reference, input, output ->
      assert File.read!(reference) == File.read!(video)
      assert File.read!(input) == original
      File.write!(output, original)
      {:review, %{reason: :low_confidence, score: 1.0, offset_ms: 0, rate: 1.0}}
    end)

    assert [%{method: "audio", status: :review}] = Sync.analyze_video(video)
    assert File.read!(path) == original
    assert File.read!(backup) == ""
    assert %{method: "audio", status: "review"} = Manifest.sync(Manifest.read(video), "fr")
  end

  test "low-confidence audio leaves bytes unchanged and marks operator review", %{video: video} do
    path = managed_srt!(video)
    original = File.read!(path)
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn reference, input, output ->
      assert File.read!(reference) == File.read!(video)
      assert File.read!(input) == original
      File.write!(output, original)
      {:review, %{reason: :low_confidence, score: 1.0, offset_ms: 0, rate: 1.0}}
    end)

    assert [%{status: :review}] = Sync.analyze_video(video)
    assert File.read!(path) == original
    refute File.exists?(Backup.path(path))

    assert %{status: "review", reason: "low_confidence"} =
             Manifest.sync(Manifest.read(video), "en")
  end

  test "video replacement rejects a mismatched immutable backup", %{video: video} do
    path = managed_srt!(video)
    [item] = Sync.discover(video)
    assert {:ok, :corrected, _} = Sync.manual(item, 1_000, 1.0)
    corrected = File.read!(path)
    metadata = Manifest.sync(Manifest.read(video), "en")
    backup = Backup.path(path)
    File.write!(backup, String.replace(subtitle(".srt"), "One", "Wrong"))
    File.write!(video, "x" <> String.duplicate("v", 131_071))
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    assert [%{status: :review, reason: "replacement_cleanup_failed"}] =
             Sync.analyze_video(video)

    assert File.read!(path) == corrected
    assert File.exists?(backup)

    assert %{status: "review", reason: "replacement_cleanup_failed"} =
             updated =
             Manifest.sync(Manifest.read(video), "en")

    assert updated.source_sha256 == metadata.source_sha256
    assert updated.applied_sha256 == metadata.applied_sha256
    assert updated.moviehash == metadata.moviehash
  end

  test "moviehash read failure blocks analysis without cleanup or metadata mutation", %{
    video: video
  } do
    path = managed_srt!(video)
    [item] = Sync.discover(video)
    original = File.read!(path)
    assert {:ok, :corrected, _} = Sync.manual(item, 1_000, 1.0)
    corrected = File.read!(path)
    backup = Backup.path(path)
    metadata = Manifest.sync(Manifest.read(video), "en")

    fail_once(%{
      operation: :moviehash_data,
      source_contains: Path.basename(video),
      reason: :eio
    })

    assert [%{status: :review, reason: "moviehash_unavailable"}] = Sync.analyze_video(video)
    assert File.read!(path) == corrected
    assert File.read!(backup) == original
    assert Manifest.sync(Manifest.read(video), "en") == metadata
  end

  test "a too-small video also preserves synchronization state", %{video: video} do
    path = managed_srt!(video)
    [item] = Sync.discover(video)
    assert {:ok, :corrected, _} = Sync.manual(item, 1_000, 1.0)
    corrected = File.read!(path)
    backup = Backup.path(path)
    metadata = Manifest.sync(Manifest.read(video), "en")
    File.write!(video, "short")

    assert [%{status: :review, reason: "moviehash_unavailable"}] = Sync.analyze_video(video)
    assert File.read!(path) == corrected
    assert File.exists?(backup)
    assert Manifest.sync(Manifest.read(video), "en") == metadata
  end

  test "engine path binding rejects a sidecar swapped to an external symlink", %{
    video: video,
    tmp_dir: tmp
  } do
    path = managed_srt!(video)
    outside = Path.join(tmp, "outside.srt")
    File.write!(outside, subtitle(".srt"))
    Application.put_env(:cinder, :filesystem, Cinder.Test.BarrierFilesystem)

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :open_bound,
      phase: :before,
      contains: Path.basename(path),
      once: true
    })

    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)
    task = Task.async(fn -> Sync.analyze_video(video) end)

    assert_receive {:filesystem_barrier, pid, ref, :open_bound, ^path}, DiskTask.timeout_ms()
    File.rm!(path)
    File.ln_s!(outside, path)
    send(pid, {ref, :continue})

    assert [%{status: :failed}] = DiskTask.await(task)
    assert File.read!(outside) == subtitle(".srt")
    refute File.exists?(Backup.path(path))

    refute Enum.any?(File.ls!(Path.dirname(path)), fn name ->
             String.starts_with?(name, ".cinder-subtitle-sync-")
           end)
  end

  test "review results never adopt sidecar bytes changed during engine execution", %{video: video} do
    path = managed_srt!(video)
    original = File.read!(path)
    external = String.replace(original, "One", "External edit")
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn _reference, _input, _output ->
      File.write!(path, external)
      {:review, %{reason: :low_confidence, score: 1.0, offset_ms: 0, rate: 1.0}}
    end)

    assert [%{status: :failed, reason: :concurrent_change}] = Sync.analyze_video(video)
    assert File.read!(path) == external
    assert Manifest.sync(Manifest.read(video), "en") == nil
  end

  test "same-name replacement before first analysis is review-only", %{video: video} do
    path = managed_srt!(video)
    external = String.replace(subtitle(".srt"), "One", "External edit")
    File.write!(path, external)

    assert [%{status: :review, reason: "externally_modified"}] = Sync.analyze_video(video)
    assert File.read!(path) == external
    refute File.exists?(Backup.path(path))
  end

  test "malformed successful engine output is never published", %{video: video} do
    path = managed_srt!(video)
    original = File.read!(path)
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn _reference, _input, output ->
      File.write!(output, "not a complete subtitle\n")
      {:ok, %{score: 30.0, offset_ms: 1_000, rate: 1.0}}
    end)

    assert [%{status: :failed, reason: :invalid_engine_output}] = Sync.analyze_video(video)
    assert File.read!(path) == original
    refute File.exists?(Backup.path(path))
    assert Manifest.sync(Manifest.read(video), "en") == nil
  end

  test "automatic correction never overwrites bytes edited while the engine is running", %{
    video: video
  } do
    path = managed_srt!(video)
    original = File.read!(path)
    external = String.replace(original, "One", "External edit")
    owner = self()
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn reference, input, output ->
      assert File.read!(reference) == File.read!(video)
      assert File.read!(input) == original
      send(owner, {:engine_started, self()})

      receive do
        :release -> :ok
      end

      File.write!(output, shifted_subtitle(original))
      {:ok, %{score: 30.0, offset_ms: 1_000, rate: 1.0}}
    end)

    task = Task.async(fn -> Sync.analyze_video(video) end)
    assert_receive {:engine_started, engine}, DiskTask.timeout_ms()
    File.write!(path, external)
    send(engine, :release)

    assert [%{status: :failed, reason: :concurrent_change}] = DiskTask.await(task)
    assert File.read!(path) == external
    refute File.exists?(Backup.path(path))
    assert Manifest.sync(Manifest.read(video), "en") == nil
  end

  test "manual apply rejects a sidecar changed during moviehash lookup", %{video: video} do
    path = managed_srt!(video)
    original = File.read!(path)
    external = String.replace(original, "One", "External edit")
    [item] = Sync.discover(video)
    assert {:ok, fingerprint} = Sync.fingerprint(item)
    Application.put_env(:cinder, :filesystem, Cinder.Test.BarrierFilesystem)

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :moviehash_data,
      contains: Path.basename(video),
      once: true
    })

    task = Task.async(fn -> Sync.manual(item, 1_000, 1.0, fingerprint) end)
    assert_receive {:filesystem_barrier, pid, ref, :moviehash_data, ^video}, DiskTask.timeout_ms()
    File.write!(path, external)
    send(pid, {ref, :continue})

    assert {:error, :externally_modified} = DiskTask.await(task)
    assert File.read!(path) == external
    refute File.exists?(Backup.path(path))
    assert Manifest.sync(Manifest.read(video), "en") == nil
  end

  test "outer input close failure after engine publication preserves the result", %{
    video: video
  } do
    path = managed_srt!(video)
    original = File.read!(path)
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)

    expect(Cinder.Subtitles.Sync.EngineMock, :sync, fn _reference, _input, output ->
      File.write!(output, shifted_subtitle(original))
      {:ok, %{score: 30.0, offset_ms: 1_000, rate: 1.0}}
    end)

    fail_once(%{
      operation: :close_bound,
      source_contains: Path.basename(video),
      reason: :eio
    })

    {results, log} = with_log(fn -> Sync.analyze_video(video) end)
    assert [%{status: :corrected}] = results
    assert log =~ "descriptor close failed after completed subtitle analysis"
    assert File.read!(path) =~ "00:00:02,000"
    assert %{status: "aligned"} = Manifest.sync(Manifest.read(video), "en")
  end

  defp managed_srt!(video, language \\ "en") do
    path = sidecar(video, language, ".srt")
    content = subtitle(".srt")
    File.write!(path, content)

    assert :ok =
             Manifest.put(
               video,
               moviehash!(video),
               language,
               "opensubtitles_hash",
               path,
               digest(content)
             )

    path
  end

  defp owned_backup!(video, sidecar, content, language) do
    backup = Backup.path(sidecar)
    assert {:ok, bound} = Disk.create_bound(backup, content)
    assert :ok = Manifest.put_backup_tombstone(video, language, bound.identity)
    assert :ok = Disk.close_bound(bound)
    backup
  end

  defp shifted_subtitle(content) do
    String.replace(
      content,
      "00:00:01,000 --> 00:00:02,000",
      "00:00:02,000 --> 00:00:03,000"
    )
  end

  defp digest(content),
    do: content |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

  defp sidecar(video, language, extension),
    do: Path.rootname(video) <> ".#{language}" <> extension

  defp subtitle(".srt"), do: "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n"
  defp subtitle(".vtt"), do: "WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n"

  defp subtitle(extension) when extension in [".ass", ".ssa"],
    do:
      "[Events]\n" <>
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" <>
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,One\n"

  defp moviehash!(video) do
    assert {:ok, hash} = Moviehash.of_file(video)
    hash
  end
end
