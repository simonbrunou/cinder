defmodule Cinder.BoundedCommandTest do
  # `run/4`'s own options, driven through stub executables in a tmp dir. The callers'
  # hung-binary tests (`AudioProbe.FfprobeTest`, `BookArchive.RarTest`, `DiskBoundedTest`,
  # `EngineWorkspaceBoundedTest`) each prove their own call passes its timeout
  # through; this file proves what `run/4` does with it.
  use ExUnit.Case, async: true

  alias Cinder.BoundedCommand
  alias Cinder.Test.OsProcess

  @moduletag :tmp_dir

  describe "run/4 with :check" do
    test "a check that raises kills the OS process before the exception propagates", %{
      tmp_dir: tmp
    } do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)
      check = fn -> if File.exists?(pidfile), do: raise("check failed"), else: :ok end

      assert_raise RuntimeError, "check failed", fn ->
        BoundedCommand.run(bin, [], 10_000, check: {20, check})
      end

      assert OsProcess.dead?(read_pid!(pidfile))
      refute_receive {_port, {:data, _data}}, 200
      refute_receive {_port, {:exit_status, _status}}, 50
    end

    test "a malformed check raises before the command is ever spawned", %{tmp_dir: tmp} do
      marker = Path.join(tmp, "spawned")
      bin = stub!(tmp, "touch #{marker}\nexec sleep 30")
      check = fn -> :ok end

      for bad <- [{check, 20}, {0, check}, {2.5, check}, {20, fn _os_pid, _more -> :ok end}] do
        assert_raise ArgumentError, fn -> BoundedCommand.run(bin, [], 10_000, check: bad) end
      end

      refute File.exists?(marker)
    end
  end

  describe "run/4 with :input" do
    test "a command that never reads still ends at the deadline", %{tmp_dir: tmp} do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)
      started = System.monotonic_time(:millisecond)

      assert BoundedCommand.run(bin, [], 1_000, input: :binary.copy("x", 1_000_000)) ==
               {:error, {:timeout, ""}}

      # The window times the stub's start, the 1 s deadline and the kill. A deadline that fires
      # late still returns this result until the stub's 30 s `sleep` ends: one 8 s late passed
      # in 9.3 s. This ceiling fails one about 19 s late or more (19.5 s late took 20709 ms).
      # One past the `sleep` fails the result match instead, with `{:port_exit, :epipe}`. A
      # loaded host took 7977 ms (#1995) against the earlier 5 s ceiling. Per ci.md "Wall-clock
      # tests", the ceiling sits well under the competing end, the stub's own 30 s `sleep`.
      assert System.monotonic_time(:millisecond) - started < 20_000
      assert OsProcess.dead?(read_pid!(pidfile))
    end

    test "a caller that traps exits keeps trapping and gets no message from the port", %{
      tmp_dir: tmp
    } do
      bin = stub!(tmp, "exec head -c 3")

      {result, trap_after, mailbox} =
        in_process(fn ->
          Process.flag(:trap_exit, true)
          result = BoundedCommand.run(bin, [], 10_000, input: "abc")
          {result, Process.info(self(), :trap_exit), Process.info(self(), :messages)}
        end)

      assert result == {:ok, "abc", 0}
      assert trap_after == {:trap_exit, true}
      assert mailbox == {:messages, []}
    end

    # The tasks that end with :boom log their crash.
    @tag :capture_log
    test "an exit signal from another linked process kills the command and exits the caller", %{
      tmp_dir: tmp
    } do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)

      caller =
        start_caller!(fn ->
          {:ok, _linked} =
            Task.start_link(fn ->
              OsProcess.await_record(pidfile)
              exit(:boom)
            end)

          BoundedCommand.run(bin, [], 20_000, input: "abc")
        end)

      ref = Process.monitor(caller)
      assert_receive {:DOWN, ^ref, :process, ^caller, :boom}, 15_000
      assert OsProcess.dead?(read_pid!(pidfile))
    end

    # The check waits until the linked process is down, so its exit signal is queued before the
    # call returns and only the flag's restore reads it.
    @tag :capture_log
    test "an exit signal that comes in as the call ends exits the caller once it returns", %{
      tmp_dir: tmp
    } do
      bin = hanging_stub!(tmp, Path.join(tmp, "stub.pid"))
      test_pid = self()

      check = fn ->
        {:ok, linked} = Task.start_link(fn -> exit(:boom) end)
        ref = Process.monitor(linked)
        assert_receive {:DOWN, ^ref, :process, ^linked, :boom}, 5_000
        {:halt, :done}
      end

      caller =
        start_caller!(fn ->
          result = BoundedCommand.run(bin, [], 20_000, input: "abc", check: {10, check})
          send(test_pid, {:returned, result})
        end)

      ref = Process.monitor(caller)
      assert_receive {:DOWN, ^ref, :process, ^caller, :boom}, 15_000
      refute_received {:returned, _result}
    end

    test "a non-binary input raises before the command is ever spawned", %{tmp_dir: tmp} do
      marker = Path.join(tmp, "spawned")
      bin = stub!(tmp, "touch #{marker}")

      for bad <- [~c"abc", 1, ["a"]] do
        assert_raise ArgumentError, fn -> BoundedCommand.run(bin, [], 10_000, input: bad) end
      end

      refute File.exists?(marker)
    end
  end

  describe "run/4 with :max_output_bytes" do
    test "a cap that is not a positive integer raises before the command is ever spawned", %{
      tmp_dir: tmp
    } do
      marker = Path.join(tmp, "spawned")
      bin = stub!(tmp, "touch #{marker}")

      for bad <- [0, -1, 2.5, "10"] do
        assert_raise ArgumentError, fn ->
          BoundedCommand.run(bin, [], 10_000, max_output_bytes: bad)
        end
      end

      refute File.exists?(marker)
    end
  end

  describe "run/4 kills what the command forked" do
    test "on the deadline", %{tmp_dir: tmp} do
      child_pidfile = Path.join(tmp, "child.pid")
      bin = forking_stub!(tmp, child_pidfile)

      assert BoundedCommand.run(bin, [], 1_000) == {:error, {:timeout, ""}}

      # A loaded runner can reach the 1 s deadline before the stub forks (#1462): no child exists
      # then, and a missing record passes. A child the kill missed records its pid once it starts,
      # and when that record appears within `OsProcess.await_record/1`'s wait,
      # `OsProcess.dead?/1` fails on the live child.
      case OsProcess.await_record(child_pidfile) do
        {:ok, pid} -> assert OsProcess.dead?(pid |> String.trim() |> String.to_integer())
        :none -> :ok
      end
    end
  end

  # #976: the guard keeps `kill -KILL -1`, every process this user may signal, from ever running.
  # No test passes 1 or a negative pid, since a broken guard would then kill the test host. A pid
  # of 0 takes the same refusal, and if the guard let it through, its kill would reach only the
  # shell running it, which leads a process group of its own.
  describe "kill_os_process/1" do
    test "runs no kill for anything but an integer above 1" do
      assert BoundedCommand.kill_os_process(0) == :ignored
      assert BoundedCommand.kill_os_process(nil) == :ignored
    end
  end

  # Forks a child that writes its own pid and `exec`s into a 10 s sleep under it, then `exec`s
  # into a long sleep itself. A non-interactive shell has no job control, so the child stays in
  # the stub's process group.
  defp forking_stub!(tmp, child_pidfile) do
    stub!(tmp, "sh -c '#{write_pid("$$", child_pidfile)}; exec sleep 10' &\nexec sleep 30")
  end

  # Writes its pid, then `exec`s into a long sleep under that same pid.
  defp hanging_stub!(tmp, pidfile) do
    stub!(tmp, "#{write_pid("$$", pidfile)}\nexec sleep 30")
  end

  # Through a rename, so a reader never sees a half-written file.
  defp write_pid(pid_var, pidfile),
    do: "echo #{pid_var} > #{pidfile}.tmp && mv #{pidfile}.tmp #{pidfile}"

  defp stub!(tmp, script) do
    path = Path.join(tmp, "stub-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\n#{script}\n")
    File.chmod!(path, 0o755)
    path
  end

  # Starts `fun` under the test supervisor in a process that traps no exits and may end with any
  # reason, and returns its pid.
  defp start_caller!(fun),
    do: start_supervised!({Task, fun}, id: make_ref(), restart: :temporary)

  # Runs `fun` in a process of its own that traps no exits, and returns what it returns.
  defp in_process(fun) do
    task = Task.async(fun)
    Task.await(task, 30_000)
  end

  # Every caller's check only fires once the pid file exists, so it is there to read.
  defp read_pid!(pidfile), do: pidfile |> File.read!() |> String.trim() |> String.to_integer()
end
