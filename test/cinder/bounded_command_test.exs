defmodule Cinder.BoundedCommandTest do
  # `run/4`'s own options, driven through stub executables in a tmp dir. The callers'
  # hung-binary tests (`MediaInfo.FfprobeTest`, `AudioProbe.FfprobeTest`, `BookArchive.RarTest`,
  # `DiskBoundedTest`, `EngineWorkspaceBoundedTest`) each prove their own call passes its timeout
  # through; this file proves what `run/4` does with it.
  use ExUnit.Case, async: true

  alias Cinder.BoundedCommand
  alias Cinder.Test.OsProcess

  @moduletag :tmp_dir

  describe "run/4 with :env" do
    test "the variables reach the child process", %{tmp_dir: tmp} do
      bin = stub!(tmp, ~S|printf '%s' "$CINDER_BOUNDED_TEST"|)
      value = "from-env-#{System.unique_integer([:positive])}"

      # A call meant to finish, so its deadline is 10 s: a loaded runner missed a 1 s one (run
      # 5592, #1462). A child that misses the pair prints nothing, or the value it inherits from
      # the test's own environment, and neither is this call's value, so the result pattern
      # fails a wrong env.
      assert BoundedCommand.run(bin, [], 10_000, env: [{"CINDER_BOUNDED_TEST", value}]) ==
               {:ok, value, 0}
    end

    test "a non-string value raises before the command is ever spawned", %{tmp_dir: tmp} do
      marker = Path.join(tmp, "spawned")
      bin = stub!(tmp, "touch #{marker}")

      assert_raise FunctionClauseError, fn ->
        BoundedCommand.run(bin, [], 1_000, env: [{"CINDER_BOUNDED_TEST", nil}])
      end

      refute File.exists?(marker)
    end
  end

  describe "run/4 with :check" do
    test "a check that halts kills the OS process and returns its reason", %{tmp_dir: tmp} do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)
      check = fn -> if File.exists?(pidfile), do: {:halt, :too_big}, else: :ok end

      t0 = System.monotonic_time(:millisecond)

      assert BoundedCommand.run(bin, [], 10_000, check: {20, check}) ==
               {:error, {:halted, :too_big}}

      # The window times the stub's start and pid write, one check interval, the kill's `/bin/sh`
      # fork and the reap of up to 200 ms. A loaded runner took 6425 ms (run 676, #1091), so the
      # ceiling is 9 s. The result pattern proves the check ended the call. Only this ceiling
      # fails a halt path that leaves the stub running until the call's 10 s timeout, which caps
      # the ceiling, or until the stub's own 30 s exit: `dead?/1` passes whichever ended the stub.
      assert System.monotonic_time(:millisecond) - t0 < 9_000
      assert OsProcess.dead?(read_pid!(pidfile))

      # The caller owns the port, and a poller GenServer has no catch-all `handle_info/2`.
      refute_receive {_port, {:data, _data}}, 200
      refute_receive {_port, {:exit_status, _status}}, 50
    end

    # #506: a check that only ran when `receive` sat idle would never run against a process that
    # writes without pause. The deadline is far off, so only the check can end this call.
    test "continuous output cannot starve the check", %{tmp_dir: tmp} do
      bin = stub!(tmp, "while :; do printf spam; done")

      calls = :counters.new(1, [])

      # `run/4` calls the check in this process, so the check sends its timestamps to the test.
      check = fn ->
        entered_at = System.monotonic_time(:millisecond)
        :counters.add(calls, 1, 1)

        case :counters.get(calls, 1) do
          1 ->
            send(self(), {:first_check_entered, entered_at})
            :ok

          2 ->
            :ok

          3 ->
            send(self(), {:third_check_returns, System.monotonic_time(:millisecond)})
            {:halt, :third_check}
        end
      end

      assert BoundedCommand.run(bin, [], 10_000, check: {50, check}) ==
               {:error, {:halted, :third_check}}

      assert_received {:first_check_entered, first_entered_at}
      assert_received {:third_check_returns, third_returned_at}

      # The window runs from the first statement of the check's first call to the return of its
      # third: three check calls and the two 50 ms intervals between them. It leaves out
      # `find_executable/1` and `Port.open/2` before it, and the kill's `/bin/sh` fork, the reap
      # and the drain after it. Timed from before the call to its return, a loaded runner took
      # 12863 ms with the result pattern passing (run 1005, #1260). The loop starts no check at
      # or after the call's 10 s timeout, so more than 2.8 s fell before the port opened, in the
      # third check's own run or after the halt. Which of them is not known, and the window
      # counts only the third check's run.
      #
      # The result pattern alone fails the #506 regression, a check that never runs, since the
      # call then times out. Only this ceiling fails a second or third check that comes late, so
      # that the third starts 9 s or more after the first starts but before the call's 10 s
      # timeout. That timeout caps the ceiling: a third check due after it fails the result
      # pattern. A late first check with the other two on time fails only the result pattern,
      # once it pushes the third check past that timeout.
      assert third_returned_at - first_entered_at < 9_000
    end

    test "a check interval longer than the timeout does not extend the deadline", %{
      tmp_dir: tmp
    } do
      bin = stub!(tmp, "exec sleep 30")
      check = fn -> {:halt, :checked_past_the_deadline} end

      t0 = System.monotonic_time(:millisecond)
      assert BoundedCommand.run(bin, [], 200, check: {10_000, check}) == {:error, {:timeout, ""}}

      # The window times the stub's start, the 200 ms deadline, the kill's `/bin/sh` fork and the
      # reap of up to 200 ms. A loaded runner took 5336 ms (run 900, #1216), so the ceiling is
      # 9 s. Only this ceiling fails a deadline that the check interval extends: the loop tests
      # the deadline before a due check, so such a call still returns this timeout, but no sooner
      # than the 10 s check interval after the port opens, which caps the ceiling.
      assert System.monotonic_time(:millisecond) - t0 < 9_000
    end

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

    test "a check returning anything but :ok or {:halt, reason} kills the OS process", %{
      tmp_dir: tmp
    } do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)
      check = fn -> if File.exists?(pidfile), do: :halt, else: :ok end

      assert_raise CaseClauseError, fn ->
        BoundedCommand.run(bin, [], 10_000, check: {20, check})
      end

      assert OsProcess.dead?(read_pid!(pidfile))
    end
  end

  # #876: a halt or a timeout kills the command's whole process group, not only its pid. The
  # child records its own pid, then sleeps 10 s, longer than the 1 s deadline, the 200 ms reap
  # wait, `OsProcess.await_record/1`'s 1 s wait and `OsProcess.dead?/1`'s 1 s poll together, so
  # it can only be dead there if the kill reached it.
  describe "run/4 with a one-arity :check" do
    test "the check gets the OS pid of the command", %{tmp_dir: tmp} do
      pidfile = Path.join(tmp, "stub.pid")
      bin = hanging_stub!(tmp, pidfile)

      check = fn os_pid ->
        if File.exists?(pidfile), do: {:halt, {os_pid, read_pid!(pidfile)}}, else: :ok
      end

      assert {:error, {:halted, {os_pid, os_pid}}} =
               BoundedCommand.run(bin, [], 10_000, check: {20, check})

      assert is_integer(os_pid)
      assert OsProcess.dead?(os_pid)
    end
  end

  describe "run/4 with :input" do
    # The port never closes the command's stdin, so the stub reads the exact length.
    test "the command reads all of it on stdin", %{tmp_dir: tmp} do
      input = :crypto.strong_rand_bytes(1_000_000)
      bin = stub!(tmp, "exec head -c 1000000")

      assert BoundedCommand.run(bin, [], 10_000, input: input) == {:ok, input, 0}
    end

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

    test "a command that closes stdin unread ends the call, and its process is killed", %{
      tmp_dir: tmp
    } do
      pidfile = Path.join(tmp, "stub.pid")
      bin = stub!(tmp, "#{write_pid("$$", pidfile)}\nexec 0<&-\nexec sleep 30")
      input = :binary.copy("x", 1_000_000)

      {result, trap_after, mailbox} =
        in_process(fn ->
          result = BoundedCommand.run(bin, [], 10_000, input: input)
          {result, Process.info(self(), :trap_exit), Process.info(self(), :messages)}
        end)

      assert result == {:error, {:port_exit, :epipe}}
      assert trap_after == {:trap_exit, false}
      assert mailbox == {:messages, []}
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
    test "output of exactly the cap passes, one byte more kills the command", %{tmp_dir: tmp} do
      bin = stub!(tmp, "printf 0123456789")

      assert BoundedCommand.run(bin, [], 10_000, max_output_bytes: 10) == {:ok, "0123456789", 0}

      assert BoundedCommand.run(bin, [], 10_000, max_output_bytes: 9) ==
               {:error, :output_too_large}
    end

    test "the cap counts the output of every chunk together", %{tmp_dir: tmp} do
      bin = stub!(tmp, "printf 012345\nsleep 0.3\nprintf 678901\nexec sleep 30")

      assert BoundedCommand.run(bin, [], 10_000, max_output_bytes: 10) ==
               {:error, :output_too_large}
    end

    test "a command still running past the cap is killed", %{tmp_dir: tmp} do
      pidfile = Path.join(tmp, "stub.pid")
      bin = stub!(tmp, "#{write_pid("$$", pidfile)}\nprintf 0123456789\nexec sleep 30")
      started = System.monotonic_time(:millisecond)

      assert BoundedCommand.run(bin, [], 20_000, max_output_bytes: 5) ==
               {:error, :output_too_large}

      assert System.monotonic_time(:millisecond) - started < 10_000
      assert OsProcess.dead?(read_pid!(pidfile))
    end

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
    test "on a check halt", %{tmp_dir: tmp} do
      child_pidfile = Path.join(tmp, "child.pid")
      bin = forking_stub!(tmp, child_pidfile)
      check = fn -> if File.exists?(child_pidfile), do: {:halt, :too_big}, else: :ok end

      assert BoundedCommand.run(bin, [], 10_000, check: {20, check}) ==
               {:error, {:halted, :too_big}}

      assert OsProcess.dead?(read_pid!(child_pidfile))
    end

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
    test "kills a running process" do
      port =
        Port.open({:spawn_executable, System.find_executable("sleep")}, [
          :exit_status,
          args: ["30"]
        ])

      {:os_pid, os_pid} = Port.info(port, :os_pid)

      assert BoundedCommand.kill_os_process(os_pid) == :ok
      assert_receive {^port, {:exit_status, _status}}, 5_000
    end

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
