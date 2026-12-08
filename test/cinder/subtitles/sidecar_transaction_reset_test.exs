defmodule Cinder.Subtitles.SidecarTransactionResetTest do
  # Drives the sidecar replacement transaction directly, on real temp directories through the
  # `Cinder.Library.Filesystem` seam: no engine, no media probe. Crashes are a killed process at a
  # `Cinder.Test.BarrierFilesystem` barrier, or a pending record written by hand. This module
  # covers `restore_original/2`, `reconcile/2`, `remove/3` and the `AtomicFile` writes;
  # `Cinder.Test.SidecarTransactionCase` holds the setup and helpers it shares with its sibling
  # modules (#1474). The fence on which modules write the manifest's transaction fields is
  # `test/code_health/manifest_writers_test.exs` (#1481).
  use Cinder.DataCase, async: false
  use Cinder.Test.SidecarTransactionCase

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1]
  import ExUnit.CaptureLog

  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Subtitles.{Manifest, SidecarTransaction}
  alias Cinder.Test.DiskTask

  describe "restore_original/2" do
    test "a reset killed after its exchange is finished by the next reset", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      staged = kill_at_barrier(fn -> reset(video) end, :exchange)
      workspace = Path.dirname(staged)
      assert File.read!(path) == original
      assert File.dir?(workspace)

      assert :ok = reset(video)
      assert File.read!(path) == original
      assert File.dir?(workspace)
      assert_fresh_tombstone(staged)
      assert File.read!(backup) == ""
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a reset killed after retiring the original is finished by reconcile", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      use_barrier(%{operation: :discard_bound, contains: backup})
      ^backup = kill_at_barrier(fn -> reset(video) end, :discard_bound)
      assert File.read!(path) == original
      assert File.read!(backup) == ""
      assert Manifest.sync(Manifest.read(video), "en") != nil
      assert reset_journal(video) != nil

      assert :ok = SidecarTransaction.reconcile(video, moviehash!(video))
      assert File.read!(path) == original
      assert File.read!(backup) == ""
      assert reset_journal(video) == nil
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a reset journal for another video is not replayed", %{video: video} do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)
      assert :ok = Manifest.begin_reset_cleanup(video, "en", record)
      File.write!(video, @changed_video)

      assert {:error, :reset_video_changed} =
               SidecarTransaction.reconcile(video, moviehash!(video))

      assert {:error, :reset_video_changed} = reset(video)
    end

    # A reset killed at its exchange leaves the staged file. Once the sidecar holds other bytes,
    # the next reset refuses and leaves the sidecar and the staged file as they are.
    test "a reset refused over an edited sidecar leaves the killed reset's bytes", %{
      video: video,
      path: path
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      corrected = File.read!(path)
      use_barrier(%{operation: :exchange, contains: ".cinder-subtitle-sync-write-"})
      staged = kill_at_barrier(fn -> reset(video) end, :exchange)
      File.write!(path, "edited")

      assert {:error, _reason} = reset(video)
      assert File.read!(path) == "edited"
      assert File.read!(staged) == corrected
    end

    test "never claims a matching reserved file after an unchanged record", %{
      video: video,
      path: path,
      original: original,
      backup: backup
    } do
      record = record(moviehash!(video), original, original, %{method: "audio", offset_ms: 0})

      assert {:ok, :aligned, _} =
               SidecarTransaction.publish(sidecar(video), original, original, record)

      File.write!(backup, original)

      assert {:error, :unexpected_backup} = reset(video)
      assert {:error, :unexpected_backup} = manual(video, 1_000)
      assert File.read!(path) == original
      assert File.read!(backup) == original
      assert Manifest.sync(Manifest.read(video), "en") == record
    end

    test "retires a proven duplicate original of an unchanged record", %{
      video: video,
      path: path,
      original: original
    } do
      backup = owned_backup!(video, path, original)
      record = record(moviehash!(video), original, original, %{method: "audio", offset_ms: 0})
      assert :ok = Manifest.put_sync(video, "en", record)

      assert :ok = reset(video)
      assert File.read!(path) == original
      assert File.read!(backup) == ""
      assert Manifest.sync(Manifest.read(video), "en") == nil
    end

    test "a newer external edit is refused", %{video: video, path: path, original: original} do
      assert {:ok, :corrected, %{sync: record}} = manual(video, 1_000)
      external = String.replace(original, "One", "External edit")
      File.write!(path, external)

      assert {:error, :externally_modified} = reset(video)
      assert File.read!(path) == external
      assert SidecarTransaction.stranded_backup?(path)
      assert Manifest.sync(Manifest.read(video), "en") == record
    end
  end

  # Issue #795: `reconcile/2` sweeps the workspace tombstones earlier corrections and resets left
  # in the video's folder, once they are an hour old and no record there names them.
  describe "reconcile/2 retiring workspaces" do
    test "retires an old workspace with no entry", %{video: video, path: path} do
      workspace = plant_workspace!(path, %{})
      age!(workspace)

      assert :ok = reconcile(video)
      refute File.exists?(workspace)
    end

    test "leaves workspaces holding bytes nothing in the folder holds, another name or another entry",
         %{video: video, path: path, original: original, tmp_dir: tmp} do
      # The same size as the sidecar, other bytes.
      same_size = plant_workspace!(path, %{@staged => shifted(original)})
      other_size = plant_workspace!(path, %{@staged => "bytes nothing holds"})
      two_links = plant_workspace!(path, %{@staged => ""})
      File.ln!(Path.join(two_links, @staged), Path.join(tmp, "outside"))
      # #1187: another name drops no rule but the link count. The same size as the sidecar, so
      # the sweep reads and compares the bytes.
      same_size_two_links = plant_workspace!(path, %{@staged => shifted(original)})
      File.ln!(Path.join(same_size_two_links, @staged), Path.join(tmp, "outside-same-size"))
      extra_entry = plant_workspace!(path, %{@staged => "", "other" => ""})
      accounted_extra_entry = plant_workspace!(path, %{@staged => original, "other" => ""})
      not_an_id = Path.join(Path.dirname(path), ".cinder-subtitle-sync-cas-short")
      File.mkdir!(not_an_id)

      kept = [
        same_size,
        other_size,
        two_links,
        same_size_two_links,
        extra_entry,
        accounted_extra_entry,
        not_an_id
      ]

      Enum.each(kept, &age!/1)

      assert :ok = reconcile(video)
      for workspace <- kept, do: assert(File.dir?(workspace))
      assert File.read!(Path.join(same_size, @staged)) == shifted(original)
      assert File.read!(Path.join(other_size, @staged)) == "bytes nothing holds"
      assert File.read!(Path.join(extra_entry, @staged)) == ""
      assert File.read!(Path.join(accounted_extra_entry, @staged)) == original
      assert File.read!(Path.join(same_size_two_links, @staged)) == shifted(original)
      assert File.stat!(Path.join(tmp, "outside")).links == 2
      assert File.stat!(Path.join(tmp, "outside-same-size")).links == 2
    end

    test "a sweep never opens a staged file whose size no candidate has", %{
      video: video,
      path: path
    } do
      workspace = plant_workspace!(path, %{@staged => "no candidate has this size"})
      age!(workspace)

      # Stays armed: any open of that staged file fails.
      Application.put_env(:cinder, :filesystem, Cinder.Test.BarrierFilesystem)

      Application.put_env(:cinder, :filesystem_failure, %{
        operation: :open_bound,
        source_contains: Path.join(Path.basename(workspace), @staged),
        reason: :open_forbidden
      })

      {result, log} = with_log(fn -> reconcile(video) end)
      assert :ok = result
      refute log =~ "subtitle workspace kept"
      assert %{operation: :open_bound} = Application.get_env(:cinder, :filesystem_failure)
      assert File.read!(Path.join(workspace, @staged)) == "no candidate has this size"
    end

    # #1149: a manifest in the folder that cannot be read in full may name any of its workspaces.
    test "removes nothing in a folder with a manifest it cannot read, and says so once", %{
      video: video,
      path: path
    } do
      {other, named} = other_video_pending_workspace!(video, path)
      unnamed = plant_workspace!(path, %{@staged => ""})
      accounted = plant_workspace!(path, %{@staged => File.read!(path)})
      Enum.each([named, unnamed, accounted], &age!/1)

      fail_once(%{
        operation: :read,
        source_contains: Path.basename(Manifest.path(other)),
        reason: :eacces
      })

      {result, log} = with_log(fn -> reconcile(video) end)
      assert :ok = result
      for workspace <- [named, unnamed, accounted], do: assert(File.dir?(workspace))

      assert [line] = warning_lines(log)
      assert line =~ "subtitle workspaces not swept in #{Path.dirname(path)}: "
      assert line =~ inspect({Manifest.path(other), :eacces})
    end

    # #1187: the fail-closed rule holds for a staged file with another name too.
    for {name, breakage} <- [
          {"it cannot read", :unreadable},
          {"it cannot decode", :malformed},
          {"holding an invalid sync record", :invalid_sync},
          {"holding an invalid reset journal", :invalid_reset_journal},
          {"holding an invalid replacement journal", :invalid_replacement_journal},
          {"holding a record and no file", :without_file}
        ] do
      test "leaves accounted bytes with another name in a folder with a manifest #{name}", %{
        video: video,
        path: path,
        tmp_dir: tmp
      } do
        {other, named} = other_video_pending_workspace!(video, path)
        accounted = plant_workspace!(path, %{@staged => File.read!(path)})
        File.ln!(Path.join(accounted, @staged), Path.join(tmp, "outside"))
        Enum.each([named, accounted], &age!/1)
        break_manifest!(other, unquote(breakage))

        {result, log} = with_log(fn -> reconcile(video) end)
        assert :ok = result
        assert File.ls!(accounted) == [@staged]
        assert File.stat!(Path.join(tmp, "outside")).links == 2
        assert [line] = warning_lines(log)
        assert line =~ "subtitle workspaces not swept in #{Path.dirname(path)}: "
      end
    end

    test "removes nothing in a folder with malformed manifests, and says so once", %{
      video: video,
      path: path
    } do
      {other, named} = other_video_pending_workspace!(video, path)
      third = Path.join(Path.dirname(video), "Third.mkv")
      File.write!(Manifest.path(other), "{not json")
      File.write!(Manifest.path(third), "[]")
      unnamed = plant_workspace!(path, %{@staged => ""})
      Enum.each([named, unnamed], &age!/1)

      {result, log} = with_log(fn -> reconcile(video) end)
      assert :ok = result
      for workspace <- [named, unnamed], do: assert(File.dir?(workspace))

      assert [line] = warning_lines(log)
      assert line =~ "subtitle workspaces not swept in #{Path.dirname(path)}: "
      assert line =~ ":malformed"
    end

    for {name, track_change} <- [
          {"an invalid sync record", :invalid_sync},
          {"an invalid reset journal", :invalid_reset_journal},
          {"an invalid replacement journal", :invalid_replacement_journal},
          {"a record and no file", :without_file}
        ] do
      test "removes nothing in a folder whose manifest holds #{name}", %{
        video: video,
        path: path
      } do
        {other, named} = other_video_pending_workspace!(video, path)
        edit_manifest_track!(other, "en", unquote(track_change))
        unnamed = plant_workspace!(path, %{@staged => ""})
        Enum.each([named, unnamed], &age!/1)

        {result, log} = with_log(fn -> reconcile(video) end)
        assert :ok = result
        for workspace <- [named, unnamed], do: assert(File.dir?(workspace))
        assert [line] = warning_lines(log)
        assert line =~ "subtitle workspaces not swept in #{Path.dirname(path)}: "
        assert line =~ inspect(Manifest.path(other))
      end
    end

    test "a sweep never renames the fresh tombstone over a staged name that changed", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      {workspace, download} = plant_interrupted_disposal!(path, tmp, original)
      age!(workspace)
      use_barrier(%{operation: :open_bound, phase: :before, contains: @staged, once: false})

      log =
        capture_log(fn ->
          task = Task.async(fn -> reconcile(video) end)
          # The first open holds the staged file, the second checks its name before the rename.
          assert_receive {:filesystem_barrier, pid, ref, :open_bound, _staged},
                         DiskTask.timeout_ms()

          send(pid, {ref, :continue})

          assert_receive {:filesystem_barrier, ^pid, ref, :open_bound, staged},
                         DiskTask.timeout_ms()

          newer = Path.join(tmp, "newer")
          File.write!(newer, "newer")
          File.rename!(newer, staged)
          Application.delete_env(:cinder, :filesystem_barrier)
          send(pid, {ref, :continue})
          assert :ok = DiskTask.await(task)
        end)

      assert File.read!(Path.join(workspace, @staged)) == "newer"
      assert_fresh_tombstone(Path.join(workspace, @tombstone))
      assert File.read!(download) == original
      assert log =~ "subtitle workspace kept at #{workspace}: :concurrent_change"
    end

    test "leaves an interrupted disposal whose entries do not match", %{
      video: video,
      path: path,
      original: original,
      tmp_dir: tmp
    } do
      {tombstone_bytes, _} =
        plant_interrupted_disposal!(path, tmp, original, %{@tombstone => "bytes"})

      {tombstone_two_links, _} = plant_interrupted_disposal!(path, tmp, original)

      File.ln!(
        Path.join(tombstone_two_links, @tombstone),
        Path.join(tmp, "tombstone-elsewhere")
      )

      {third_entry, _} = plant_interrupted_disposal!(path, tmp, original, %{"other" => ""})
      single_link = plant_workspace!(path, %{@staged => original, @tombstone => ""})
      kept = [tombstone_bytes, tombstone_two_links, third_entry, single_link]
      Enum.each(kept, &age!/1)

      assert :ok = reconcile(video)

      for workspace <- kept do
        assert File.read!(Path.join(workspace, @staged)) == original
        assert File.exists?(Path.join(workspace, @tombstone))
      end

      for {workspace, links} <- [
            {tombstone_bytes, 2},
            {tombstone_two_links, 2},
            {third_entry, 2},
            {single_link, 1}
          ],
          do: assert(File.stat!(Path.join(workspace, @staged)).links == links)

      assert File.read!(Path.join(tombstone_bytes, @tombstone)) == "bytes"
      assert File.stat!(Path.join(tmp, "tombstone-elsewhere")).links == 2
      assert File.exists?(Path.join(third_entry, "other"))
    end

    test "a reset and a correction go on after a sweep killed in their reversal's workspace", %{
      video: video,
      path: path,
      original: original
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      assert :ok = reset(video)
      assert [reversal] = workspaces(path)
      age!(reversal)
      use_barrier(%{operation: :rm, contains: @staged})
      kill_at_barrier(fn -> reconcile(video) end, :rm)
      assert File.ls!(reversal) == []
      Application.put_env(:cinder, :filesystem, Disk)

      # The same correction names that reversal again, so the sweep keeps its empty directory.
      assert {:ok, :corrected, _} = manual(video, 1_000)
      age!(reversal)
      assert :ok = reconcile(video)
      assert File.ls!(reversal) == []

      assert :ok = reset(video)
      assert File.read!(path) == original
      assert [^reversal] = workspaces(path)
      assert_fresh_tombstone(Path.join(reversal, @staged))
      assert {:ok, :corrected, _} = manual(video, 2_000)
      assert File.read!(path) =~ "00:00:03,000"
    end

    # #1187: the limit and the failure log hold for accounted bytes with another name too.
    test "stops after its limit, and logs and keeps a removal that fails, for accounted bytes with another name",
         %{path: path, tmp_dir: tmp} do
      bytes = File.read!(path)

      planted =
        for index <- 1..3 do
          workspace = plant_workspace!(path, %{@staged => bytes})
          File.ln!(Path.join(workspace, @staged), Path.join(tmp, "outside-#{index}"))
          age!(workspace)
          workspace
        end

      directory = Path.dirname(path)
      records = fn _names -> {:ok, [], [path]} end
      assert 2 = SidecarTransaction.Workspace.sweep(directory, records, limit: 2)
      assert [left] = workspaces(path)
      assert left in planted
      fail_once(%{operation: :rm, source_contains: @staged, reason: :eio})

      {removed, log} =
        with_log(fn -> SidecarTransaction.Workspace.sweep(directory, records, limit: 2) end)

      assert removed == 0
      assert File.ls!(left) == [@staged]
      assert log =~ "subtitle workspace kept at #{left}: :eio"
      assert 1 = SidecarTransaction.Workspace.sweep(directory, records, limit: 2)
      assert workspaces(path) == []

      for index <- 1..3 do
        assert File.read!(Path.join(tmp, "outside-#{index}")) == bytes
        assert File.stat!(Path.join(tmp, "outside-#{index}")).links == 1
      end
    end
  end

  describe "AtomicFile.write/3" do
    # #1284: `write/3`'s callers keep a journal or record naming the reversal workspace while they
    # report the error, and their next pass settles by the bytes.
    test "a target and staged name that fail to open right after the exchange report a concurrent change",
         %{path: path, original: original} do
      corrected = shifted(original)

      assert {:error, :concurrent_change} =
               fail_names_open_after_exchange(path, fn ->
                 SidecarTransaction.AtomicFile.write(path, corrected, original)
               end)

      assert File.read!(path) == corrected
    end

    # #1322: `write/3` keeps the failed rollback as its result, as it does after #1284.
    test "a staged name that fails to open twice right after the exchange reports a failed rollback",
         %{path: path, original: original} do
      corrected = shifted(original)

      assert {:error, @rollback_failed} =
               fail_staged_open_after_exchange(
                 fn -> SidecarTransaction.AtomicFile.write(path, corrected, original) end,
                 [staged_open_failure()]
               )

      assert File.read!(path) == corrected
    end
  end

  describe "AtomicFile.write/4" do
    # #1284: a workspace with no staged name, such as a crash between its mkdir and its create
    # leaves, is replaced with a fresh one before the write goes on.
    test "a write into an entryless workspace whose two names fail to open right after the exchange reports the bytes published",
         %{path: path, original: original} do
      corrected = shifted(original)
      id = operation_id()
      plant_workspace!(path, %{}, id)

      assert {:error, {:publication_committed, @names_unverified}} =
               fail_names_open_after_exchange(path, fn ->
                 SidecarTransaction.AtomicFile.write(path, corrected, original, id)
               end)

      assert File.read!(path) == corrected
      assert [staged] = workspace_staged_files(path)
      assert File.read!(staged) == original
    end
  end

  describe "remove/3" do
    test "removes nothing for a track of another origin or none", %{
      video: video,
      path: path,
      original: original
    } do
      entry = Manifest.read(video).tracks["en"]

      assert {:error, {:origin, "opensubtitles_hash"}} =
               SidecarTransaction.remove(sidecar(video), original, "embedded")

      assert {:error, :unknown_track} =
               SidecarTransaction.remove(%{sidecar(video) | language: "fr"}, original, "embedded")

      assert File.read!(path) == original
      assert Manifest.read(video).tracks["en"] == entry
    end

    test "removes nothing when the sidecar changed", %{video: video, path: path} do
      content = "1\n00:00:01,000 --> 00:00:02,000\nEmbedded\n\n"
      assert :ok = replace_as(video, content, "embedded")
      entry = Manifest.read(video).tracks["en"]
      File.write!(path, "1\n00:00:01,000 --> 00:00:02,000\nEdited\n\n")

      assert {:error, :concurrent_change} =
               SidecarTransaction.remove(sidecar(video), content, "embedded")

      assert File.read!(path) == "1\n00:00:01,000 --> 00:00:02,000\nEdited\n\n"
      assert Manifest.read(video).tracks["en"] == entry
    end

    # An embedded sidecar that replaced a corrected one carries the backup tombstone forward. Its
    # track stays once the sidecar is gone, so the next sidecar in the language carries the
    # tombstone again and its own correction reactivates the container.
    test "keeps a backup tombstone a later correction reactivates", %{
      video: video,
      path: path,
      backup: backup
    } do
      assert {:ok, :corrected, _} = manual(video, 1_000)
      content = "1\n00:00:01,000 --> 00:00:02,000\nEmbedded\n\n"
      assert :ok = replace_as(video, content, "embedded")
      assert File.read!(backup) == ""
      assert %{backup_tombstone: tombstone} = entry = Manifest.read(video).tracks["en"]

      assert :ok = SidecarTransaction.remove(sidecar(video), content, "embedded")
      refute File.exists?(path)
      assert Manifest.read(video).tracks["en"] == entry

      replacement = "1\n00:00:10,000 --> 00:00:11,000\nReplacement\n\n"
      assert :ok = replace(video, replacement)
      assert %{backup_tombstone: ^tombstone} = Manifest.read(video).tracks["en"]
      assert {:ok, :corrected, _} = manual(video, 500)
      assert File.read!(backup) == replacement
    end
  end
end
