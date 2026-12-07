defmodule Cinder.Subtitles.SidecarTransactionReplaceTest do
  # Drives the sidecar replacement transaction directly, on real temp directories through the
  # `Cinder.Library.Filesystem` seam: no engine, no media probe. Crashes are a killed process at a
  # `Cinder.Test.BarrierFilesystem` barrier, or a pending record written by hand. This module
  # covers `replace/4`, and corrections over a sidecar hardlinked into a download with the
  # disposal steps their recovery runs; `Cinder.Test.SidecarTransactionCase` holds the setup and
  # helpers it shares with its sibling modules (#1474).
  use Cinder.DataCase, async: false
  use Cinder.Test.SidecarTransactionCase

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1, fail_in_order: 1]
  import ExUnit.CaptureLog

  alias Cinder.Subtitles.{Manifest, SidecarTransaction}
  alias Cinder.Test.DiskTask

  # Issue #860: a release sidecar is a hardlink into a download that may still be seeding. A
  # correction exchanges a new inode in, and the inode it displaces keeps its bytes there.
  describe "publish/4 over a sidecar hardlinked into a download" do
    test "a sidecar with no other name still goes through discard_bound when replaced after the exchange",
         %{
           video: video,
           path: path,
           tmp_dir: tmp
         } do
      fail_once(%{operation: :discard_bound, source_contains: Path.basename(path), reason: :eio})

      assert {:error, {:external_preservation_discard_failed, :eio}} =
               replace_after_exchange(path, tmp, fn -> manual(video, 1_000) end)

      assert File.read!(path) == "newer"
    end

    test "a sweep retires a killed correction's workspace its recovery kept, and a reset goes on",
         %{video: video, path: path, original: original, tmp_dir: tmp} do
      download = hardlink_download!(path, tmp)
      workspace = kill_at_fresh_tombstone!(video, path, download)
      # The recovery tries the rename twice: its cleanup finishes the disposal (#1149), then the
      # final record's retirement does.
      rename_failure = %{operation: :rename, source_contains: @tombstone, reason: :eio}
      fail_in_order([rename_failure, rename_failure])

      {result, log} = with_log(fn -> recover(video) end)
      assert {:ok, %{sync: %{status: "aligned"}}} = result
      assert log =~ "subtitle workspace kept at #{workspace}: :eio"
      refute log =~ "subtitle workspace removed"
      assert Enum.sort(File.ls!(workspace)) == [@staged, @tombstone]

      age!(workspace)
      assert :ok = reconcile(video)
      refute File.exists?(workspace)
      assert File.stat!(download).links == 1

      assert :ok = reset(video)
      assert File.read!(path) == original
      assert File.read!(download) == original
      assert File.stat!(download).links == 1
    end

    # #1187: the immutable original holds the staged bytes, but the pending record names the
    # workspace, so the sweep leaves it to the recovery.
    test "reconcile leaves a correction's workspace whose fresh tombstone could not be created to its recovery",
         %{video: video, path: path, original: original, tmp_dir: tmp} do
      download = hardlink_download!(path, tmp)
      fail_once(%{operation: :create_bound, source_contains: @tombstone, reason: :enospc})

      assert {:error, {:publication_committed, {:tombstone_replace_failed, :enospc}}} =
               manual(video, 1_000)

      assert [workspace] = workspaces(path)
      age!(workspace)

      assert :ok = reconcile(video)
      assert File.ls!(workspace) == [@staged]
      assert same_inode?(Path.join(workspace, @staged), download)
      assert File.stat!(download).links == 2
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")

      assert {:ok, %{sync: %{status: "aligned"}}} = recover(video)
      refute File.exists?(workspace)
      assert File.read!(download) == original
      assert File.stat!(download).links == 1
    end

    # #1187: the check before the rename cannot open the staged name, so the disposal removes its
    # fresh tombstone and the staged name alone holds the download's inode. A failed open, not a
    # mode 000 file: CI runs the suite as root, which opens that file anyway.
    test "a staged name the check cannot open after the sidecar was replaced leaves a workspace a sweep retires",
         %{video: video, path: path, original: original, backup: backup, tmp_dir: tmp} do
      download = hardlink_download!(path, tmp)

      assert {:error, {:external_preservation_replace_failed, :concurrent_change}} =
               replace_after_exchange(
                 path,
                 tmp,
                 fn -> manual(video, 1_000) end,
                 &fail_staged_check/2
               )

      assert_staged_download_swept(video, path, original, backup, download)
    end

    # #1190, with the disposal failing as in #1156: the workspace keeps the download's inode
    # beside the fresh tombstone, and the recovery's final record retires both.
    test "a sidecar that fails to open after the exchange, then a failed tombstone rename, leaves the pending record",
         %{video: video, path: path, original: original, backup: backup, tmp_dir: tmp} do
      download = hardlink_download!(path, tmp)
      rename_failure = %{operation: :rename, source_contains: @tombstone, reason: :eio}

      assert {:error,
              {:publication_committed,
               {:published_target_unverified, {:tombstone_replace_failed, :eio}}}} =
               fail_target_open_after_exchange(path, fn -> manual(video, 1_000) end, [
                 rename_failure
               ])

      assert_failed_rename_entries(path, original, download)

      assert_unacknowledged_correction(video, path, original, backup)
      assert workspaces(path) == []
      assert File.read!(download) == original
      assert File.stat!(download).links == 1
    end
  end

  # #1290: a recovery's cleanup logs the workspace it could not finish disposing of as kept. When
  # the final record's retirement then removes it, the recovery logs that removal too.
  describe "recover/2 and restore_original/2 after a failed disposal step" do
    for {state, reason} <- [
          {:fresh_tombstone, :eio},
          {:no_fresh_tombstone, {:tombstone_replace_failed, :eio}},
          {:committed_rename, {:tombstone_replace_failed, {:effect_committed, "rename", :eio}}},
          {:committed_discard, {:discard_failed, {:effect_committed, "discard_bound", :eio}}},
          {:unclosed_staged, :eio}
        ],
        entry <- [:recover, :reset] do
      test "#{entry} logs the removal of a workspace its cleanup kept (#{state})", %{
        video: video,
        path: path,
        original: original,
        tmp_dir: tmp
      } do
        {workspace, download} = interrupt_disposal!(unquote(state), video, path, tmp)

        {result, log} = with_log(fn -> run_recovery(unquote(entry), video) end)

        assert_recovery_result(unquote(entry), result, video, path, original)
        assert_removal_logged(log, workspace, unquote(Macro.escape(reason)))
        refute File.exists?(workspace)
        assert_download_kept(download, original)
      end
    end

    test "a cleanup beside the expected bytes fails when the staged file then fails to close", %{
      path: path
    } do
      {result, _workspace} = cleanup_kept_beside_expected(path, true)
      assert result == {:error, {:descriptor_close_failed, :ebadf}}
    end

    # The removal line follows only the correction's own workspace: a reversal's workspace that
    # the same recovery keeps gets no retirement, so no removal line either.
    test "a reversal workspace a recovery keeps gets no removal line", %{
      video: video,
      path: path
    } do
      use_barrier(%{operation: :discard_bound, phase: :before, contains: Path.basename(path)})
      kill_at_barrier(fn -> manual(video, 1_000) end, :discard_bound)
      assert [staged] = workspace_staged_files(path)
      own = Path.dirname(staged)
      pending = Manifest.sync(Manifest.read(video), "en")

      reversal_id =
        SidecarTransaction.AtomicFile.reversal_id(
          path,
          pending.applied_sha256,
          pending.expected_sha256
        )

      reversal = plant_workspace!(path, %{@staged => File.read!(path)}, reversal_id)
      reversal_staged = Path.join(reversal, @staged)
      fail_once(%{operation: :discard_bound, source_contains: reversal_staged, reason: :eio})

      {result, log} = with_log(fn -> recover(video) end)

      assert {:ok, %{sync: %{status: "aligned"}}} = result
      assert log =~ "subtitle workspace kept at #{reversal}: {:discard_failed, :eio}"
      refute log =~ "subtitle workspace removed"
      refute File.exists?(own)
      assert File.read!(reversal_staged) == File.read!(path)
    end
  end

  # Issue #340: the fetch side journals the previous record before retiring its original.
  describe "replace/4" do
    test "an original that fails to retire stays journaled for reconcile", %{
      video: video,
      backup: backup
    } do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)

      fail_once(%{
        operation: :discard_bound,
        source_contains: Path.basename(backup),
        reason: :eio
      })

      log =
        capture_log(fn ->
          assert :ok = replace(video, "1\n00:00:10,000 --> 00:00:11,000\nReplacement\n\n")
        end)

      assert log =~ "subtitle replacement cleanup remains journaled"
      assert File.exists?(backup)
      assert Manifest.replacement_cleanup_sync(Manifest.read(video), "en") == record

      assert :ok = SidecarTransaction.reconcile(video, moviehash!(video))
      assert File.read!(backup) == ""
      assert Manifest.replacement_cleanup_sync(Manifest.read(video), "en") == nil
    end

    test "bytes the sidecar already holds are recorded without a write", %{
      video: video,
      path: path,
      original: original
    } do
      assert :ok = replace(video, original)
      assert File.read!(path) == original
      assert %{origin: "opensubtitles_id"} = Manifest.read(video).tracks["en"]
      assert workspaces(path) == []
    end

    test "a fetch never overwrites bytes edited after its snapshot", %{video: video, path: path} do
      use_barrier(%{
        operation: :mkdir_exclusive,
        phase: :before,
        contains: ".cinder-subtitle-sync-cas-"
      })

      task = Task.async(fn -> replace(video, @replacement) end)

      assert_receive {:filesystem_barrier, pid, ref, :mkdir_exclusive, _workspace},
                     DiskTask.timeout_ms()

      File.write!(path, "edited")
      send(pid, {ref, :continue})

      assert {:error, {:write, {:error, :concurrent_change}}} = DiskTask.await(task)
      assert File.read!(path) == "edited"
      assert %{origin: "opensubtitles_hash"} = Manifest.read(video).tracks["en"]
      assert workspaces(path) == []
    end

    test "a fetch leaves bytes edited just before its exchange alone", %{video: video, path: path} do
      use_barrier(%{operation: :exchange, phase: :before, contains: ".cinder-subtitle-sync-"})

      task = Task.async(fn -> replace(video, @replacement) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.write!(path, "edited")
      send(pid, {ref, :continue})

      assert {:error, {:write, {:error, :captured_target_changed}}} = DiskTask.await(task)
      assert File.read!(path) == "edited"
      assert %{origin: "opensubtitles_hash"} = Manifest.read(video).tracks["en"]
      assert workspaces(path) == []
    end

    test "a fetch never replaces a sidecar that appeared after its snapshot", %{video: video} do
      target = Path.rootname(video) <> ".fr.srt"
      use_barrier(%{operation: :rename_exclusive, phase: :before, contains: "cas-"})

      task = Task.async(fn -> replace_fr(video, @replacement) end)

      assert_receive {:filesystem_barrier, pid, ref, :rename_exclusive, _staged},
                     DiskTask.timeout_ms()

      File.write!(target, "external")
      send(pid, {ref, :continue})

      assert {:error, {:write, {:error, :concurrent_change}}} = DiskTask.await(task)
      assert File.read!(target) == "external"
      refute Map.has_key?(Manifest.read(video).tracks, "fr")
      assert workspaces(target) == []
    end

    test "a sidecar replaced right after the fetch's exchange keeps the newer file", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      download = hardlink_download!(path, tmp)

      assert {:error, {:write, {:error, :concurrent_change}}} =
               replace_after_exchange(path, tmp, fn -> replace(video, @replacement) end)

      assert File.read!(path) == "newer"
      assert File.read!(download) == original
      assert workspaces(path) == []
    end

    # #1322: `swap/3` keeps the failed rollback as its result.
    test "a staged name that fails to open twice right after the fetch's exchange reports a failed rollback",
         %{video: video, path: path} do
      {result, _log} =
        with_log(fn ->
          fail_staged_open_after_exchange(fn -> replace(video, @replacement) end, [
            staged_open_failure()
          ])
        end)

      assert {:error, {:write, {:error, @rollback_failed}}} = result
      assert File.read!(path) == @replacement
    end

    # A release sidecar is a hardlink into the download, which may still be seeding.
    test "a fetched replacement never empties the file it displaced", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      download = hardlink_download!(path, tmp)

      assert :ok = replace(video, @replacement)
      assert File.read!(path) == @replacement
      assert File.read!(download) == original
    end

    test "staged and workspace descriptors that fail to close after the create record the track",
         %{video: video} do
      target = Path.rootname(video) <> ".fr.srt"

      fail_in_order([
        %{operation: :open_bound, source_contains: ".fr.srt", reason: :eio},
        %{
          operation: :close_bound,
          source_contains: ".cinder-subtitle-sync-write-staged",
          reason: :eio
        },
        directory_close_failure()
      ])

      log = capture_log(fn -> assert :ok = replace_fr(video, @replacement) end)

      assert log =~
               "{:operation_and_descriptor_close_failed, {:descriptor_close_failed, :eio}, :eio}"

      assert_fetched_track(video, target, "fr", "embedded")
    end

    test "identical bytes created first stay unrecorded when the workspace fails to close", %{
      video: video
    } do
      target = Path.rootname(video) <> ".fr.srt"
      use_barrier(%{operation: :rename_exclusive, phase: :before, contains: "cas-"})
      fail_in_order([directory_close_failure()])

      task = Task.async(fn -> replace_fr(video, @replacement) end)

      assert_receive {:filesystem_barrier, pid, ref, :rename_exclusive, _staged},
                     DiskTask.timeout_ms()

      File.write!(target, @replacement)
      send(pid, {ref, :continue})

      assert {:error,
              {:write,
               {:error, {:operation_and_descriptor_close_failed, :concurrent_change, :eio}}}} =
               DiskTask.await(task)

      refute Map.has_key?(Manifest.read(video).tracks, "fr")
    end

    test "a rollback that cannot read back what it retracted puts it back", %{video: video} do
      target = Path.rootname(video) <> ".fr.srt"

      fail_in_order([
        %{
          operation: :write_exclusive,
          source_contains: ".cinder-subtitle-manifest-",
          reason: :eio
        },
        %{
          operation: :open_bound,
          source_contains: ".cinder-subtitle-sync-write-staged",
          reason: :eio
        }
      ])

      log =
        capture_log(fn ->
          assert {:error, {:manifest, {:error, :eio}}} = replace_fr(video, @replacement)
        end)

      assert log =~ "subtitle rollback failed"
      assert log =~ "retract_unverified"
      assert File.read!(target) == @replacement
      assert workspaces(target) == []
    end

    # #1202: an unreadable manifest names no previous record to journal, so nothing is published.
    test "a replacement whose manifest read fails publishes nothing", %{
      video: video,
      path: path,
      backup: backup
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      sidecar = %{video_path: video, sidecar_path: path, language: "en"}
      moviehash = moviehash!(video)
      manifest = File.read!(Manifest.path(video))
      current = File.read!(path)
      original = File.read!(backup)
      fail_once(%{operation: :read, source_contains: ".cinder-subtitles.json", reason: :eio})

      log =
        capture_log(fn ->
          assert {:error, {:manifest, {:error, {:unreadable_manifest, :eio}}}} =
                   SidecarTransaction.replace(
                     sidecar,
                     @replacement,
                     "opensubtitles_id",
                     moviehash
                   )
        end)

      assert log =~ "subtitle manifest cannot be read for #{video}: :eio"
      assert File.read!(path) == current
      assert File.read!(Manifest.path(video)) == manifest
      assert File.read!(backup) == original
      assert workspaces(path) == []
    end

    test "a failed manifest write never empties the file the replacement displaced", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      download = hardlink_download!(path, tmp)
      fail_manifest_once()

      assert {:error, {:manifest, {:error, :eio}}} = replace(video, @replacement)
      assert File.read!(path) == original
      assert File.read!(download) == original
    end

    test "a rollback never overwrites a replacement edited after it was published", %{
      video: video,
      path: path
    } do
      log = edit_during_failed_manifest(path, fn -> replace(video, @replacement) end)

      assert log =~ "subtitle rollback failed"
      assert File.read!(path) == "edited"
    end

    test "a rollback never removes a created sidecar edited after it was published", %{
      video: video
    } do
      target = Path.rootname(video) <> ".fr.srt"

      log = edit_during_failed_manifest(target, fn -> replace_fr(video, @replacement) end)
      assert log =~ "subtitle rollback failed"
      assert File.read!(target) == "edited"
    end
  end
end
