defmodule Cinder.DiskTest do
  # async: false — the tests mutate global Application env (:disk_df_bin, :disk_probe_timeout,
  # :disk_stats_stub and :import_roots), same reasoning as CinderWeb.SettingsLiveTest.
  use ExUnit.Case, async: false

  import Cinder.PollerHelpers, only: [poll_until: 2]

  alias Cinder.CallTrace
  alias Cinder.ConfigCase
  alias Cinder.Disk
  alias Cinder.Test.OsProcess

  describe "stats/1" do
    @tag :tmp_dir
    test "treats a relative path beginning with a dash as a df operand", %{tmp_dir: tmp} do
      File.cd!(tmp, fn ->
        File.mkdir!("-library")

        assert {:ok, %{free_bytes: free, total_bytes: total}} = Disk.stats("-library")
        assert free >= 0
        assert total > 0
      end)
    end

    test "returns {:error, :enoent} for a path that isn't a directory" do
      path = "/nonexistent/cinder-disk-test-#{System.unique_integer([:positive])}"
      refute File.dir?(path)

      assert {:error, :enoent} = Disk.stats(path)
    end

    @tag :tmp_dir
    test "returns a timeout error when the df probe stops responding", %{tmp_dir: tmp} do
      pid_file = Path.join(tmp, "hanging-df.pid")
      on_exit(fn -> kill_recorded_pids(pid_file) end)

      ConfigCase.put_env(
        disk_df_bin: write_pid_recording_stub(tmp, "hanging-df"),
        disk_probe_timeout: 100
      )

      assert Disk.stats(tmp) == {:error, :timeout}
      assert_dead_if_recorded(pid_file)
    end

    @tag :tmp_dir
    test "rejects concurrent probes instead of queueing deadlines", %{tmp_dir: tmp} do
      pid_file = Path.join(tmp, "busy-df.pid")
      on_exit(fn -> kill_recorded_pids(pid_file) end)

      # The first probe must still be running when the second arrives, so it gets a deadline
      # with headroom for a loaded runner before its stub records: a shorter one can kill the
      # stub before it writes its pid (#1489). The test then ends that probe by killing its stub.
      ConfigCase.put_env(
        disk_df_bin: write_pid_recording_stub(tmp, "busy-df"),
        disk_probe_timeout: 10_000
      )

      first_probe = Task.async(fn -> Disk.stats(tmp) end)
      poll_until(fn -> match?({:ok, <<_, _::binary>>}, File.read(pid_file)) end, timeout: 10_000)

      assert_refused_at_once(tmp, {:error, :probe_busy})

      kill_recorded_pids(pid_file)
      assert Task.await(first_probe) == {:error, {:df_exit, 137}}
    end

    @tag :tmp_dir
    test "rejects new probes while a timed-out process is still draining", %{tmp_dir: tmp} do
      hanging_df = Path.join(tmp, "unkillable-df")
      pid_file = Path.join(tmp, "unkillable-df.pids")
      invocation_file = Path.join(tmp, "unkillable-df.invocations")

      File.write!(
        hanging_df,
        "#!/bin/sh\nprintf '%s\\n' \"$$\" >> \"$0.pids\"\nprintf x >> \"$0.invocations\"\nexec sleep 10\n"
      )

      File.chmod!(hanging_df, 0o755)
      on_exit(fn -> kill_recorded_pids(pid_file) end)

      ConfigCase.put_env(
        disk_df_bin: hanging_df,
        disk_probe_timeout: 100,
        disk_probe_killer: fn _pid -> :ok end
      )

      assert Disk.stats(tmp) == {:error, :timeout}
      assert_refused_at_once(tmp, {:error, :probe_draining})

      # The killer above leaves the stub alive, so it records once it starts, within this 10 s
      # poll. The pid line comes first, so `kill_recorded_pids/1` below finds it.
      poll_until(fn -> match?({:ok, <<_, _::binary>>}, File.read(invocation_file)) end,
        timeout: 10_000
      )

      assert File.read!(invocation_file) == "x"

      kill_recorded_pids(pid_file)
      # The recovery deletes the planted `df` and killer, so `Cinder.Disk.CommandProbe` falls back
      # to the real `df` and its default killer. The probe is meant to finish, so it keeps the 10 s
      # deadline `assert_refused_at_once/2` set, headroom for a loaded runner
      # (docs/agents/testing.md).
      Application.delete_env(:cinder, :disk_df_bin)
      Application.delete_env(:cinder, :disk_probe_killer)

      poll_until(fn -> match?({:ok, _stats}, Disk.stats(tmp)) end, timeout: 10_000)
    end

    @tag :tmp_dir
    test "returns probe_unavailable when the owner misses the caller deadline", %{tmp_dir: tmp} do
      pid_file = Path.join(tmp, "held-df.pid")
      on_exit(fn -> kill_recorded_pids(pid_file) end)

      # The probe owner runs the killer at the probe timeout while the stub still lives, and the
      # killer holds the owner until the test releases it, after `Disk.stats/1` returns, or for
      # 30 s, so the owner sends no reply within the caller's 300 ms deadline. The `on_exit`
      # release and the 30 s `after` free an owner that a failed test left held; the ref keeps a
      # late release from reaching another run's killer.
      owner = Process.whereis(Cinder.Disk.CommandProbe)
      release = make_ref()
      on_exit(fn -> send(owner, {:release, release}) end)

      ConfigCase.put_env(
        disk_df_bin: write_pid_recording_stub(tmp, "held-df"),
        disk_probe_timeout: 100,
        disk_probe_call_headroom: 200,
        disk_probe_killer: fn pid ->
          receive do
            {:release, ^release} -> Cinder.BoundedCommand.kill_os_process(pid)
          after
            30_000 -> Cinder.BoundedCommand.kill_os_process(pid)
          end
        end
      )

      # The caller's deadline is the 100 ms probe timeout plus the 200 ms headroom set above.
      assert {:error,
              {:probe_unavailable,
               {:timeout, {GenServer, :call, [Cinder.Disk.CommandProbe, {:run, ^tmp, 100}, 300]}}}} =
               Disk.stats(tmp)

      send(owner, {:release, release})
      # The recovery deletes the planted `df` and killer, so `Cinder.Disk.CommandProbe` falls back
      # to the real `df` and its default killer. It also unsets the headroom, so the trace pins the
      # default 1,000 ms headroom the app runs with, on top of the 10 s probe timeout set here.
      # That 11 s deadline is headroom for a loaded runner too.
      Application.delete_env(:cinder, :disk_df_bin)
      Application.delete_env(:cinder, :disk_probe_killer)
      Application.delete_env(:cinder, :disk_probe_call_headroom)
      ConfigCase.put_env(:disk_probe_timeout, 10_000)

      {_result, calls} =
        CallTrace.calls({GenServer, :call, 3}, fn ->
          poll_until(fn -> match?({:ok, _stats}, Disk.stats(tmp)) end, timeout: 10_000)
        end)

      deadlines =
        for %{args: [Cinder.Disk.CommandProbe, {:run, ^tmp, 10_000}, deadline]} <- calls,
            do: deadline

      assert deadlines != []
      assert Enum.uniq(deadlines) == [11_000]
    end
  end

  # The guards read free space through the :disk_prober seam (Cinder.Test.StubDisk in test), driven
  # per-case by :disk_stats_stub — so these never probe a real disk.
  describe "grab_space_available?/2" do
    setup :restore_disk_env

    @eight_gb 8_000_000_000

    test "true for an unknown release size (nothing to guard)" do
      Application.put_env(:cinder, :disk_stats_stub, {:ok, %{free_bytes: 0, total_bytes: 100}})
      assert Disk.grab_space_available?(nil, 0)
      assert Disk.grab_space_available?(0, 0)
    end

    test "still fails open with a reserve: unknown size, no root, an unreadable root" do
      huge = 1_000_000_000_000_000

      ConfigCase.put_env(:import_roots, ["/downloads"])
      ConfigCase.put_env(:disk_stats_stub, {:ok, %{free_bytes: 0, total_bytes: 100}})
      assert Disk.grab_space_available?(nil, huge)

      ConfigCase.put_env(:disk_stats_stub, {:error, :df_failed})
      assert Disk.grab_space_available?(@eight_gb, huge)

      ConfigCase.put_env(:import_roots, [])
      ConfigCase.put_env(:disk_stats_stub, {:ok, %{free_bytes: 0, total_bytes: 100}})
      assert Disk.grab_space_available?(@eight_gb, huge)
    end
  end

  describe "import_space_available?/1" do
    setup :restore_disk_env

    test "true when the root's free space can't be read (fails open)" do
      Application.put_env(:cinder, :movies_library_path, "/library")
      Application.put_env(:cinder, :disk_stats_stub, {:error, :enoent})
      assert Disk.import_space_available?(:movies)
    end
  end

  defp restore_disk_env(_context) do
    saved =
      Map.new(
        [
          :import_roots,
          :movies_library_path,
          :movies_anime_library_path,
          :tv_library_path,
          :tv_anime_library_path,
          :disk_stats_stub
        ],
        &{&1, Application.get_env(:cinder, &1)}
      )

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> Application.delete_env(:cinder, k)
        {k, v} -> Application.put_env(:cinder, k, v)
      end)
    end)

    :ok
  end

  defp write_fake_df(tmp, name, body) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  # A fake `df` that writes its pid to `<name>.pid` beside itself first, then hangs. It names that
  # file through `$0`, so an apostrophe in the test's `tmp_dir` cannot break the script
  # (docs/agents/testing.md "Deadlines and subprocesses").
  defp write_pid_recording_stub(tmp, name),
    do: write_fake_df(tmp, name, "printf '%s' \"$$\" > \"$0.pid\"\nexec sleep 10")

  # A refusal the probe owner answers from its state, run under a 10 s deadline so a slow
  # runner cannot turn it into a timeout, with an elapsed bound well under that deadline, not a
  # guess at runner lag (docs/agents/testing.md, docs/agents/ci.md "Wall-clock tests").
  defp assert_refused_at_once(tmp, refusal) do
    ConfigCase.put_env(:disk_probe_timeout, 10_000)
    started = System.monotonic_time(:millisecond)

    assert Disk.stats(tmp) == refusal
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  defp kill_recorded_pids(pid_file) do
    if File.exists?(pid_file) do
      pid_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.each(fn pid ->
        System.cmd("/bin/sh", ["-c", ~S(kill -KILL "$1" 2>/dev/null || true), "kill", pid])
      end)
    end
  end

  # A loaded runner can start the fake `df` or shell past the probe's deadline, so the kill can
  # land before the stub writes its pid file (#1489), and a missing record passes. A stub the
  # timeout left alive writes it once it starts. When that record appears within
  # `OsProcess.await_record/1`'s wait, `OsProcess.dead?/1` fails on the live process.
  defp assert_dead_if_recorded(pid_file) do
    case OsProcess.await_record(pid_file) do
      {:ok, pid} -> assert OsProcess.dead?(pid |> String.trim() |> String.to_integer())
      :none -> :ok
    end
  end
end
