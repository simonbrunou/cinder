defmodule Cinder.Subtitles.SidecarTransactionRecoverTest do
  # Drives the sidecar replacement transaction directly, on real temp directories through the
  # `Cinder.Library.Filesystem` seam: no engine, no media probe. Crashes are a killed process at a
  # `Cinder.Test.BarrierFilesystem` barrier, or a pending record written by hand. This module
  # covers `recover/2`; `Cinder.Test.SidecarTransactionCase`
  # holds the setup and helpers it shares with its sibling modules (#1474).
  use Cinder.DataCase, async: false
  use Cinder.Test.SidecarTransactionCase

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1]
  import ExUnit.CaptureLog

  alias Cinder.Subtitles.{Manifest, SidecarTransaction}

  describe "recover/2 with a pending record" do
    test "finalizes a pending record whose bytes were already exchanged", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)
      corrected = File.read!(path)
      assert :ok = Manifest.put_sync(video, "en", pending(record, original))

      assert {:ok, %{sync: ^record}} = recover(video)
      assert File.read!(path) == corrected
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == record
    end

    test "holds an automatic correction whose staged bytes are gone for review", %{
      video: video,
      path: path,
      original: original
    } do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)
      automatic = %{record | method: "audio", score: 30.0}
      assert :ok = Manifest.put_sync(video, "en", pending(automatic, original))
      File.write!(path, original)

      assert {:review, :apply_recovery_failed, _sidecar} = recover(video)
      assert File.read!(path) == original
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end

    # A disposal step that fails leaves the workspace to the warning `retire/2` logs, and the
    # correction still records: its sidecar holds the corrected bytes.
    test "a recovery whose disposal fails still records the correction", %{
      video: video,
      path: path,
      original: original
    } do
      use_barrier(%{operation: :discard_bound, phase: :before, contains: Path.basename(path)})
      kill_at_barrier(fn -> manual(video, 1_000) end, :discard_bound)
      assert [staged] = workspace_staged_files(path)
      workspace = Path.dirname(staged)
      fail_once(%{operation: :discard_bound, source_contains: @staged, reason: :eio})

      {result, log} = with_log(fn -> recover(video) end)
      assert {:ok, %{sync: %{status: "aligned"}}} = result
      assert %{status: "aligned"} = Manifest.sync(Manifest.read(video), "en")
      assert log =~ "subtitle workspace kept at #{workspace}: {:discard_failed, :eio}"
      assert log =~ "subtitle workspace kept at #{workspace}: :not_a_tombstone"
      assert File.read!(staged) == original
    end

    # A manual correction is recomputed from the original (`replay`), an automatic one is
    # published from its staged bytes (`resume_staged`).
    for {kind, interruption, method} <- [
          {"a manual", :manual, "manual"},
          {"an automatic", :automatic, "audio"}
        ] do
      test "records #{kind} correction whose recovery published it unacknowledged", %{
        video: video,
        path: path
      } do
        interrupt_before_exchange!(video, unquote(interruption))

        {result, _log} = fail_close_after_exchange(path, [:staged], fn -> recover(video) end)

        assert_recorded_correction(result, video, path, unquote(method))
      end
    end

    # An automatic recovery hands off to the same `AtomicFile.write/4` and `finalize/1` clauses
    # as a manual one, so the three tests below run the manual kind only.
    test "records a manual correction whose recovery exchange went unacknowledged", %{
      video: video,
      path: path
    } do
      interrupt_before_exchange!(video, :manual)

      fail_once(%{
        operation: :exchange,
        source_contains: ".cinder-subtitle-sync-write-",
        phase: :post_effect,
        reason: :eio
      })

      assert_recorded_correction(recover(video), video, path, "manual")
    end

    test "holds a manual correction whose recovery exchange failed for review", %{
      video: video,
      path: path,
      original: original
    } do
      interrupt_before_exchange!(video, :manual)

      fail_once(%{
        operation: :exchange,
        source_contains: ".cinder-subtitle-sync-write-",
        reason: :eio
      })

      assert {:review, :apply_recovery_failed, _sidecar} = recover(video)
      assert File.read!(path) == original
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end

    test "holds a manual correction whose original changed during an unacknowledged recovery",
         %{video: video, path: path, backup: backup} do
      interrupt_before_exchange!(video, :manual)

      {result, _log} =
        fail_close_after_exchange(path, [:staged], fn -> recover(video) end,
          paused: fn -> File.write!(backup, "tampered") end
        )

      assert {:review, :apply_recovery_failed, _sidecar} = result
      assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end
  end

  describe "recover/2 after the video or the bytes changed" do
    # #1169: the cleanup after a changed video restores the original through the reversal a reset
    # makes. Its failed discard left the corrected bytes at the reversal's staged name, and the
    # same correction on the new video derives the same reversal id.
    test "the same correction and reset go on after a cleanup whose discard failed", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      corrected = File.read!(path)
      File.write!(video, @changed_video)
      fail_displaced_discard_once(path)

      {result, log} = with_log(fn -> recover(video) end)
      assert {:ok, %{sync: nil}} = result
      assert log =~ "discard_failed"
      assert File.read!(path) == original
      assert [staged] = workspace_staged_files(path)
      assert File.read!(staged) == corrected

      assert {:ok, :corrected, _} = manual(video, 1_000)
      assert File.read!(path) == corrected
      assert {:ok, %{sync: %{status: "aligned"}}} = recover(video)
      assert %{status: "aligned"} = Manifest.sync(Manifest.read(video), "en")
      assert :ok = reset(video)
      assert_reset_finished(video, path, original, backup)
      assert_settled_reversal(path, staged)
    end

    test "an original that will not retire stays journaled until reconcile retires it", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)
      File.write!(video, @changed_video)

      fail_once(%{
        operation: :discard_bound,
        source_contains: ".cinder-sync-original",
        reason: :eacces
      })

      assert {:review, :replacement_cleanup_failed, %{sync: nil}} = recover(video)
      assert File.read!(path) == original
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
      assert Manifest.replacement_cleanup_sync(Manifest.read(video), "en") == record

      assert :ok = SidecarTransaction.reconcile(video, moviehash!(video))
      assert File.read!(backup) == ""
      assert Manifest.replacement_cleanup_sync(Manifest.read(video), "en") == nil
    end

    test "a replaced video with no original closes its journal without blocking", %{
      video: video,
      original: original,
      backup: backup
    } do
      record = record(moviehash!(video), original, original, %{offset_ms: 0})

      assert {:ok, :aligned, _} =
               SidecarTransaction.publish(sidecar(video), original, original, record)

      File.write!(video, @changed_video)

      assert {:ok, %{sync: nil}} = recover(video)
      assert Manifest.replacement_cleanup_sync(Manifest.read(video), "en") == nil
      refute File.exists?(backup)
    end
  end

  describe "recover/2 without a record" do
    test "never retires an original it cannot prove", %{video: video, path: path} do
      backup = owned_backup!(video, path, "unrelated file")

      assert {:review, :replacement_cleanup_failed, _sidecar} = recover(video)
      assert File.read!(backup) == "unrelated file"
      assert SidecarTransaction.stranded_backup?(path)
    end

    test "refuses matching bytes under a different backup inode", %{
      video: video,
      path: path,
      original: original
    } do
      backup = owned_backup!(video, path, original)
      replacement = backup <> ".replacement"
      File.write!(replacement, original)
      File.rename!(replacement, backup)

      assert {:review, :replacement_cleanup_failed, _sidecar} = recover(video)
      assert File.read!(backup) == original
    end

    test "leaves an unsafe backup path stranded", %{video: video, path: path, backup: backup} do
      File.ln_s!(path, backup)

      assert SidecarTransaction.stranded_backup?(path)
      assert {:review, :replacement_cleanup_failed, _sidecar} = recover(video)
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(backup)
    end
  end
end
