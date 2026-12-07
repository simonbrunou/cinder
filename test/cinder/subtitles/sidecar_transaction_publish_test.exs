defmodule Cinder.Subtitles.SidecarTransactionPublishTest do
  # Drives the sidecar replacement transaction directly, on real temp directories through the
  # `Cinder.Library.Filesystem` seam: no engine, no media probe. Crashes are a killed process at a
  # `Cinder.Test.BarrierFilesystem` barrier, or a pending record written by hand. This module
  # covers `publish/4`, also on a mergerfs library; `Cinder.Test.SidecarTransactionCase` holds the
  # setup and helpers it shares with its sibling modules (#1474).
  use Cinder.DataCase, async: false
  use Cinder.Test.SidecarTransactionCase

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1, fail_in_order: 1]

  alias Cinder.Subtitles.{Manifest, SidecarTransaction}
  alias Cinder.Subtitles.Sync.Timing
  alias Cinder.Test.DiskTask

  describe "publish/4" do
    test "unchanged bytes record the alignment without rewriting or keeping an original", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      before = File.stat!(path).mtime
      record = record(moviehash!(video), original, original, %{offset_ms: 0})

      assert {:ok, :aligned, _} =
               SidecarTransaction.publish(sidecar(video), original, original, record)

      assert File.read!(path) == original
      assert File.stat!(path).mtime == before
      refute File.exists?(backup)
      assert Manifest.sync(Manifest.read(video), "en") == record
    end

    test "bytes edited just before the exchange are left alone", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      external = String.replace(original, "One", "External edit")
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.write!(path, external)
      send(pid, {ref, :continue})

      assert {:error, :concurrent_change} = DiskTask.await(task)
      assert File.read!(path) == external
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a sidecar atomically replaced just before the exchange is restored", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      external = String.replace(original, "One", "Atomic replacement")
      replacement = path <> ".replacement"
      File.write!(replacement, external)

      use_barrier(%{
        operation: :exchange,
        phase: :before,
        contains: ".cinder-subtitle-sync-write-"
      })

      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.rename!(replacement, path)
      send(pid, {ref, :continue})

      assert {:error, :concurrent_change} = DiskTask.await(task)
      assert File.read!(path) == external
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "staged and directory descriptors that both fail to close keep the pending record", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      {result, _log} =
        fail_close_after_exchange(path, [:staged, :directory], fn -> manual(video, 1_000) end)

      assert {:error, {:publication_committed, {:descriptor_close_failed, :eio}}} = result
      assert_unacknowledged_correction(video, path, original, backup)
    end

    # #1190: the check after the exchange cannot open the sidecar, which holds the corrected
    # bytes, so the publication is committed and the pending record stays for the recovery.
    test "a sidecar with no other name that fails to open right after the exchange is recovered",
         %{video: video, path: path, original: original, backup: backup} do
      assert {:error, {:publication_committed, :published_target_unverified}} =
               fail_target_open_after_exchange(path, fn -> manual(video, 1_000) end)

      assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")

      assert {:ok, %{sync: %{status: "aligned"}}} = recover(video)
      assert %{status: "aligned"} = Manifest.sync(Manifest.read(video), "en")
      assert File.read!(backup) == original
      assert workspaces(path) == []
      assert {:ok, :corrected, _} = manual(video, 2_000)
    end

    # #1322: the rollback fails at its first step, its check of the sidecar before its own
    # exchange, so the sidecar still holds the corrected bytes.
    test "a staged name that fails to open, then a rollback whose check of the sidecar fails, keeps the pending record",
         %{video: video, path: path, original: original, backup: backup} do
      target_failure = %{operation: :open_bound, source_contains: path, reason: :eio}

      assert {:error,
              {:publication_committed,
               {:displaced_rollback_failed, :concurrent_change, :displaced_kept}}} =
               fail_staged_open_after_exchange(fn -> manual(video, 1_000) end, [target_failure])

      assert_unacknowledged_correction(video, path, original, backup)
      assert workspaces(path) == []
    end

    # #1322: the rollback read the displaced inode at the staged name, but its own exchange failed
    # with no effect, so the sidecar still holds the corrected bytes.
    test "a staged name that fails to open, then a rollback whose exchange fails, keeps the pending record",
         %{video: video, path: path, original: original, backup: backup} do
      exchange_failure = %{operation: :exchange, source_contains: @staged, reason: :eio}

      assert {:error, {:publication_committed, @rollback_kept}} =
               fail_staged_open_after_exchange(fn -> manual(video, 1_000) end, [exchange_failure])

      assert_unacknowledged_correction(video, path, original, backup)
      assert workspaces(path) == []
    end

    # #1322: a warning the correction's exchange committed goes in front of the failed rollback.
    test "a post-effect exchange failure, then a staged name that fails to open twice, keeps the pending record",
         %{video: video, path: path, original: original, backup: backup} do
      fail_once(%{
        operation: :exchange,
        source_contains: @staged,
        phase: :post_effect,
        reason: :eio
      })

      use_barrier(%{operation: :exchange, phase: :before, contains: @staged})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      fail_in_order([staged_open_failure(), staged_open_failure()])
      send(pid, {ref, :continue})

      assert {:error,
              {:publication_committed, {{:effect_committed, "exchange", :eio}, @rollback_kept}}} =
               DiskTask.await(task)

      assert_unacknowledged_correction(video, path, original, backup)
      assert workspaces(path) == []
    end

    # #1322: the rollback read another writer's file at the staged name, so its failed exchange
    # keeps the result a failed rollback, whatever the sidecar holds.
    test "a sidecar atomically replaced just before the exchange, then a failed rollback exchange, restores the previous record",
         %{video: video, path: path, original: original, backup: backup} do
      external = String.replace(original, "One", "Atomic replacement")
      replacement = path <> ".replacement"
      File.write!(replacement, external)

      use_barrier(%{operation: :exchange, phase: :before, contains: @staged})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.rename!(replacement, path)
      use_barrier(%{operation: :exchange, contains: @staged})
      send(pid, {ref, :continue})
      assert_receive {:filesystem_barrier, ^pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      fail_once(%{operation: :exchange, source_contains: @staged, reason: :eio})
      send(pid, {ref, :continue})

      assert {:error, @rollback_failed} = DiskTask.await(task)
      assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
      assert [staged] = workspace_staged_files(path)
      assert File.read!(staged) == external
    end

    # #1322: the rollback opened the staged name and read another writer's file there, and only
    # the close after that read failed, so the result stays a failed rollback.
    test "a sidecar atomically replaced just before the exchange, then a staged name that fails to close after the rollback reads it, restores the previous record",
         %{video: video, path: path, original: original, backup: backup} do
      external = String.replace(original, "One", "Atomic replacement")
      replacement = path <> ".replacement"
      File.write!(replacement, external)
      close_failure = %{operation: :close_bound, source_contains: @staged, reason: :eio}

      use_barrier(%{operation: :exchange, phase: :before, contains: @staged})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.rename!(replacement, path)
      use_barrier(%{operation: :exchange, contains: @staged})
      send(pid, {ref, :continue})
      assert_receive {:filesystem_barrier, ^pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      # The exchange's check of the staged name closes first, then the rollback's identity read.
      fail_in_order([close_failure, close_failure])
      send(pid, {ref, :continue})

      assert {:error,
              {:exchange_rollback_failed, {:error, :concurrent_change},
               {:descriptor_close_failed, :eio}}} = DiskTask.await(task)

      assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
      assert [staged] = workspace_staged_files(path)
      assert File.read!(staged) == external
    end

    # #1322: the rollback's own exchange ran before its check of the sidecar failed, so the
    # sidecar holds the first correction's bytes, which the previous record names.
    test "a rollback whose exchange ran before its check of the sidecar failed restores the previous record",
         %{video: video, path: path} do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      previous = File.read!(path)
      previous_record = Manifest.sync(Manifest.read(video), "en")

      use_barrier(%{operation: :exchange, contains: @staged})
      task = Task.async(fn -> manual(video, 2_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      fail_once(staged_open_failure())
      use_barrier(%{operation: :exchange, contains: @staged})
      send(pid, {ref, :continue})
      assert_receive {:filesystem_barrier, ^pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      fail_once(%{operation: :open_bound, source_contains: path, reason: :eio})
      send(pid, {ref, :continue})

      assert {:error,
              {:exchange_rollback_failed, {:error, :concurrent_change}, :concurrent_change}} =
               DiskTask.await(task)

      assert File.read!(path) == previous
      assert Manifest.sync(Manifest.read(video), "en") == previous_record
      assert {:ok, _} = recover(video)
    end

    # #1190: a sidecar that holds other bytes before the exchange is left alone with nothing
    # exchanged, and nothing reads it to settle a result, even when it holds the corrected bytes.
    test "a sidecar edited to the corrected bytes before the exchange restores the previous record",
         %{video: video, path: path, original: original} do
      {:ok, corrected} = Timing.retime(original, ".srt", 1_000, 1.0)
      use_barrier(%{operation: :create_bound, contains: @staged})
      task = Task.async(fn -> manual(video, 1_000) end)

      assert_receive {:filesystem_barrier, pid, ref, :create_bound, _staged},
                     DiskTask.timeout_ms()

      File.write!(path, corrected)

      # Stays armed: a read of the sidecar from here on would clear it.
      Application.put_env(:cinder, :filesystem_failure, %{
        operation: :read,
        source_contains: path,
        reason: :read_forbidden,
        once: true
      })

      send(pid, {ref, :continue})

      assert {:error, :concurrent_change} = DiskTask.await(task)
      assert %{reason: :read_forbidden} = Application.get_env(:cinder, :filesystem_failure)
      Application.delete_env(:cinder, :filesystem_failure)
      assert File.read!(path) == corrected
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a post-effect staged discard failure leaves the pending record for recovery", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      fail_once(%{
        operation: :discard_bound,
        source_contains: Path.basename(path),
        phase: :post_effect,
        reason: :eio
      })

      assert {:error, {:publication_committed, _reason}} = manual(video, 1_000)
      assert_unacknowledged_correction(video, path, original, backup)
    end

    test "a failed final record rolls back the bytes and the original it created", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()

      fail_once(%{
        operation: :write_exclusive,
        source_contains: ".cinder-subtitle-manifest-",
        reason: :eio
      })

      send(pid, {ref, :continue})
      assert {:error, {:manifest, :eio}} = DiskTask.await(task)
      assert File.read!(path) == original
      assert File.read!(backup) == ""
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a rollback never overwrites a newer concurrent sidecar", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      external = String.replace(original, "One", "Concurrent edit")
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()

      fail_in_order([
        %{
          operation: :write_exclusive,
          source_contains: ".cinder-subtitle-manifest-",
          reason: :eio,
          callback: fn -> File.write!(path, external) end
        }
      ])

      send(pid, {ref, :continue})

      assert {:error, {:manifest_and_rollback_failed, :eio, :concurrent_change}} =
               DiskTask.await(task)

      assert File.read!(path) == external
      assert File.read!(backup) == original
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end

    test "a failed final record of a second correction restores the first", %{
      video: video,
      path: path
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      previous = File.read!(path)
      previous_record = Manifest.sync(Manifest.read(video), "en")
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 2_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()

      fail_once(%{
        operation: :write_exclusive,
        source_contains: ".cinder-subtitle-manifest-",
        reason: :eio
      })

      send(pid, {ref, :continue})
      assert {:error, {:manifest, :eio}} = DiskTask.await(task)
      assert File.read!(path) == previous
      assert Manifest.sync(Manifest.read(video), "en") == previous_record
    end

    test "a failed rollback keeps the immutable original", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()

      fail_in_order([
        %{
          operation: :write_exclusive,
          source_contains: ".cinder-subtitle-manifest-",
          reason: :eio
        },
        %{operation: :exchange, source_contains: ".cinder-subtitle-sync-write-", reason: :eacces}
      ])

      send(pid, {ref, :continue})
      assert {:error, {:manifest_and_rollback_failed, :eio, :eacces}} = DiskTask.await(task)
      refute File.read!(path) == original
      assert File.read!(backup) == original
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end

    test "a failed rollback after the video changed reports both failures", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :exchange, _staged}, DiskTask.timeout_ms()
      File.write!(video, @changed_video)

      fail_once(%{
        operation: :exchange,
        source_contains: ".cinder-subtitle-sync-write-",
        reason: :eacces
      })

      send(pid, {ref, :continue})

      assert {:error, {:correction_and_rollback_failed, :video_changed, :eacces}} =
               DiskTask.await(task)

      refute File.read!(path) == original
      assert File.read!(backup) == original
      assert %{status: "applying"} = Manifest.sync(Manifest.read(video), "en")
    end

    test "staged bytes never follow a pre-created symlink", %{video: video, tmp_dir: tmp} do
      outside = Path.join(tmp, "outside.srt")
      File.write!(outside, "outside")

      use_barrier(%{
        operation: :create_bound,
        phase: :before,
        contains: ".cinder-subtitle-sync-write-"
      })

      task = Task.async(fn -> manual(video, 1_000) end)
      assert_receive {:filesystem_barrier, pid, ref, :create_bound, staged}, DiskTask.timeout_ms()
      File.ln_s!(outside, staged)
      send(pid, {ref, :continue})

      assert {:error, _reason} = DiskTask.await(task)
      assert File.read!(outside) == "outside"
    end

    test "an ambiguous workspace mkdir never grants cleanup ownership", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      helper = Path.join(tmp, "unknown-mkdir.py")
      real_helper = Path.join(File.cwd!(), "priv/rooted_fs.py")

      File.write!(
        helper,
        """
        import os
        import sys

        if sys.argv[1] not in ("mkdir", "mkdir_near"):
            os.execv(sys.executable, [sys.executable, #{inspect(real_helper)}] + sys.argv[1:])

        directory = os.path.join(sys.argv[2], sys.argv[3])
        os.mkdir(directory, 0o700)
        with open(os.path.join(directory, ".cinder-subtitle-sync-write-staged"), "wb") as output:
            output.write(b"attacker-owned")
        sys.stdout.write("malformed helper response\\n")
        """
      )

      Application.put_env(:cinder, :rooted_filesystem_helper, helper)

      assert {:error, {:effect_committed, "mkdir_near", _reason}} = manual(video, 1_000)

      assert [staged] = workspace_staged_files(path)
      assert File.read!(staged) == "attacker-owned"
      assert File.read!(path) == original
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    # Its five operations start about 165 rooted Python helpers through Disk. On a loaded CI
    # runner that passed ExUnit's 60 s default, with no single Disk call near its bound (#1276).
    @tag timeout: 300_000
    test "identical correct and reset cycles never collide with a retired workspace", %{
      video: video,
      path: path,
      original: original
    } do
      for _cycle <- 1..2 do
        assert {:ok, :corrected, _} = manual(video, 1_000)
        assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
        assert :ok = reset(video)
        assert File.read!(path) == original
      end

      assert Manifest.sync(Manifest.read(video), "en") == nil
      assert {:ok, :corrected, _} = manual(video, 2_000)
      assert File.read!(path) =~ "00:00:03,000"
    end

    test "a multiply-linked staged tombstone is refused instead of written through", %{
      video: video,
      path: path,
      original: original
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      assert :ok = reset(video)
      assert File.read!(path) == original

      # Every workspace tombstone left so far gets a second link, standing in for a
      # same-filesystem file outside the library that an attacker planted at the deterministic
      # path before Cinder's own exclusive mkdir ran.
      outside_links =
        path
        |> workspace_staged_files()
        |> Enum.with_index()
        |> Enum.map(fn {staged, index} ->
          outside = Path.join(Path.dirname(path), "outside-link-#{index}")
          File.ln!(staged, outside)
          outside
        end)

      refute outside_links == []

      assert {:ok, :corrected, _} = manual(video, 1_000)
      assert {:error, :pending_workspace_mismatch} = reset(video)
      assert File.read!(path) =~ "00:00:02,000 --> 00:00:03,000"
      for outside <- outside_links, do: assert(File.read!(outside) == "")
    end
  end

  # Issues #344 and #350: a mergerfs library whose logical backup path spans backing branches.
  describe "publish/4 on a mergerfs library" do
    test "reconciles duplicate tombstones recorded with a legacy identity", %{
      video: video,
      tmp_dir: tmp
    } do
      legacy_identity = [38, 0, 123_456]

      %{path: path, backup: backup, duplicate: duplicate, original: original} =
        duplicate_tombstones!(video, tmp, legacy_identity: legacy_identity)

      assert %{identity: ^legacy_identity} =
               Manifest.backup_tombstone(Manifest.read(video), "en")

      assert {:ok, :corrected, _} = manual(video, 2_000)
      assert File.read!(backup) == original
      refute File.exists?(duplicate)
      refute File.read!(path) == original
      assert_tombstone_rebound(video, backup)
    end

    # Issue #884: the correction returns the helper's refusal of a pool-subdirectory bind as is.
    test "a bind of a mergerfs pool subdirectory fails the correction with the layout", %{
      video: video,
      tmp_dir: tmp
    } do
      %{path: path, backup: backup, duplicate: duplicate} =
        duplicate_tombstones!(video, tmp, mount_root: "/media")

      current = File.read!(path)

      assert {:error, {:mergerfs_subdirectory_bind, "/media"}} = manual(video, 2_000)
      assert File.read!(duplicate) == ""
      assert File.read!(backup) == ""
      assert File.read!(path) == current
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "duplicate containers without a recorded tombstone stay fail-closed", %{
      video: video,
      tmp_dir: tmp
    } do
      %{path: path, backup: backup, duplicate: duplicate} = duplicate_tombstones!(video, tmp)
      drop_recorded_tombstone!(video)
      current = File.read!(path)

      # Without a recorded tombstone nothing proves the duplicates are ours, so the original
      # post-effect EEXIST surfaces unchanged instead of a new atom.
      assert {:error, {:effect_committed, "hold", %{"reason" => "EEXIST"}}} = manual(video, 2_000)
      assert File.exists?(duplicate)
      assert File.read!(backup) == ""
      assert File.read!(path) == current
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end
  end
end
