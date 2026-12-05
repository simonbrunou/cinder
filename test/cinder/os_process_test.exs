defmodule Cinder.Test.OsProcessTest do
  # `await_record/1` is how the kill tests of `Cinder.BoundedCommandTest`, `Cinder.DiskTest`,
  # `Cinder.Library.MediaInfo.FfprobeTest` and `Cinder.Subtitles.Sync.FfsubsyncTest` tell a stub
  # that left no record from one that recorded (#1401). In the `await_record/1` tests no
  # subprocess writes a record: a test writes the file itself, or writes no record. The
  # `assert_deadline_kill/4` tests (#1845) run the stubs it writes, and some start a shell that
  # holds a stub's path as an argument (#2050).
  use ExUnit.Case, async: true

  alias Cinder.Test.OsProcess

  @moduletag :tmp_dir

  # The upper bound of the two `:none` tests, which time a 1 s wait. Under load that wait took up
  # to 5217 ms on the CI runner and 5721 ms on a dev host against a 5 s bound (#1456), so the
  # bound sits under ExUnit's default 60 s test timeout instead of at a guess at runner lag
  # (docs/agents/ci.md "Wall-clock tests"). Both tests fail a measured wait of 30 s or more.
  @wait_bound_ms 30_000

  test "await_record/1 returns a record written during the wait", %{tmp_dir: tmp} do
    path = Path.join(tmp, "stub.pid")
    write_later(path, "4242\n", 200)

    assert OsProcess.await_record(path) == {:ok, "4242\n"}
  end

  test "await_record/1 reads an empty file as no record until the stub writes it", %{
    tmp_dir: tmp
  } do
    path = Path.join(tmp, "stub.pid")
    File.write!(path, "")
    write_later(path, "4242\n", 200)

    assert OsProcess.await_record(path) == {:ok, "4242\n"}
  end

  test "await_record/1 returns :none after 1 s when no file appears", %{tmp_dir: tmp} do
    {elapsed, result} = timed(fn -> OsProcess.await_record(Path.join(tmp, "stub.pid")) end)

    assert result == :none
    assert elapsed >= 1_000
    assert elapsed < @wait_bound_ms
  end

  test "await_record/1 returns :none after 1 s when the file stays empty", %{tmp_dir: tmp} do
    path = Path.join(tmp, "stub.pid")
    File.write!(path, "")

    {elapsed, result} = timed(fn -> OsProcess.await_record(path) end)

    assert result == :none
    assert elapsed >= 1_000
    assert elapsed < @wait_bound_ms
  end

  # The attempts below stand in for a Cardigann call: each runs the stub it gets as the parser
  # worker would, and kills it as a deadline would, or does neither, as a deadline that fired
  # before the worker started. Some also start a shell that holds a stub's path as an argument,
  # as each process of the worker does until the stub `exec`s its sleep. The deadlines are only
  # numbers here, so no attempt waits one out.
  describe "assert_deadline_kill/4" do
    test "a stub that records and is killed ends the run, and no later deadline runs", %{
      tmp_dir: tmp
    } do
      pid =
        OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], fn deadline_ms, stub ->
          send(self(), {:attempt, deadline_ms, run_and_kill(stub)})
        end)

      assert_received {:attempt, 1_500, ^pid}
      refute_received {:attempt, _, _}
    end

    test "a stub that never records runs the next deadline, whose stub's kill is checked", %{
      tmp_dir: tmp
    } do
      attempt = fn
        1_500, _stub -> send(self(), {:attempt, 1_500, nil})
        10_000, stub -> send(self(), {:attempt, 10_000, run_and_kill(stub)})
      end

      pid = OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)

      assert_received {:attempt, 1_500, nil}
      assert_received {:attempt, 10_000, ^pid}
    end

    test "a stub left running when its attempt returns fails the run", %{tmp_dir: tmp} do
      assert_raise ExUnit.AssertionError, ~r/attempt 1's stub \(pid \d+\) still runs/, fn ->
        OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], fn _deadline_ms, stub ->
          stub |> start_stub() |> await_long_record(stub)
        end)
      end
    end

    test "a stub that records only after its attempt's wait and still runs fails a later kill",
         %{tmp_dir: tmp} do
      # The first stub starts during the second attempt, so the first attempt's wait has
      # already ended on :none.
      attempt = fn
        1_500, stub ->
          send(self(), {:first_stub, stub})

        10_000, stub ->
          assert_received {:first_stub, first}
          first |> start_stub() |> await_long_record(first)
          run_and_kill(stub)
      end

      assert_raise ExUnit.AssertionError, ~r/attempt 1's stub \(pid \d+\) still runs/, fn ->
        OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)
      end
    end

    test "a stub that records only after its attempt's wait and is killed passes, and the run " <>
           "returns the pid of the attempt whose wait read its record",
         %{tmp_dir: tmp} do
      attempt = fn
        1_500, stub ->
          send(self(), {:first_stub, stub})

        10_000, stub ->
          assert_received {:first_stub, first}
          send(self(), {:late, run_and_kill(first)})
          send(self(), {:recorder, run_and_kill(stub)})
      end

      pid = OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)

      assert_received {:late, late}
      assert_received {:recorder, ^pid}
      assert late != pid
    end

    test "a stub that records only after its attempt's wait and still runs fails a run with " <>
           "no other record",
         %{tmp_dir: tmp} do
      attempt = fn
        1_500, stub ->
          send(self(), {:first_stub, stub})

        10_000, _stub ->
          assert_received {:first_stub, first}
          first |> start_stub() |> await_long_record(first)
      end

      assert_raise ExUnit.AssertionError, ~r/attempt 1's stub \(pid \d+\) still runs/, fn ->
        OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)
      end
    end

    test "a run where no stub records fails with every deadline, after one attempt each", %{
      tmp_dir: tmp
    } do
      message =
        "no attempt's stub recorded its pid within its wait, under deadlines of " <>
          "1500 ms, 3000 ms, 10000 ms"

      error =
        assert_raise ExUnit.AssertionError, fn ->
          OsProcess.assert_deadline_kill(tmp, [1_500, 3_000, 10_000], fn deadline_ms, _stub ->
            send(self(), {:attempt, deadline_ms})
          end)
        end

      assert error.message == message

      assert_received {:attempt, 1_500}
      assert_received {:attempt, 3_000}
      assert_received {:attempt, 10_000}
      refute_received {:attempt, _}
    end

    test "the last deadline must be at least 10 s", %{tmp_dir: tmp} do
      for deadlines <- [[], [1_500, 9_999]] do
        assert_raise ArgumentError, fn ->
          OsProcess.assert_deadline_kill(tmp, deadlines, fn _, _ -> flunk("attempt ran") end)
        end
      end
    end

    test "each stub records its pid next to itself, then sleeps at least 30 s past the " <>
           "deadlines' sum, in whole seconds",
         %{tmp_dir: tmp} do
      OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], fn _deadline_ms, stub ->
        send(self(), {:stub, stub, File.read!(stub)})
        run_and_kill(stub)
      end)

      assert_received {:stub, _stub, body}

      assert body ==
               ~s|#!/bin/sh\necho $$ > "$0.pid.tmp" && mv "$0.pid.tmp" "$0.pid"\nexec sleep 42\n|
    end

    test "with :elapsed_slack_ms, an attempt past its deadline plus the slack fails the run", %{
      tmp_dir: tmp
    } do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          OsProcess.assert_deadline_kill(
            tmp,
            [100, 10_000],
            fn _deadline_ms, stub ->
              Process.sleep(500)
              run_and_kill(stub)
            end,
            elapsed_slack_ms: 200
          )
        end

      assert error.message =~
               ~r/\Aattempt 1 returned after \d+ ms, past 300 ms \(its 100 ms deadline plus 200 ms\)\z/
    end

    test "with :elapsed_slack_ms, each attempt's bound is its own deadline plus the slack", %{
      tmp_dir: tmp
    } do
      attempt = fn
        100, _stub ->
          :ok

        10_000, stub ->
          Process.sleep(500)
          run_and_kill(stub)
      end

      assert is_integer(
               OsProcess.assert_deadline_kill(tmp, [100, 10_000], attempt, elapsed_slack_ms: 200)
             )
    end

    test "without :elapsed_slack_ms, an attempt's time is not bounded", %{tmp_dir: tmp} do
      pid =
        OsProcess.assert_deadline_kill(tmp, [100, 10_000], fn _deadline_ms, stub ->
          Process.sleep(500)
          run_and_kill(stub)
        end)

      assert is_integer(pid)
    end

    # Attempt 1's holder never runs its stub, so no pidfile ever names it (#2050).
    test "a live process that holds an earlier attempt's stub path as an argument fails the " <>
           "run, though that stub never recorded",
         %{tmp_dir: tmp} do
      attempt = fn
        1_500, stub -> send(self(), {:holder, start_holder("sleep 60; true", stub)})
        10_000, stub -> run_and_kill(stub)
      end

      error =
        assert_raise ExUnit.AssertionError, fn ->
          OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)
        end

      assert_received {:holder, holder}

      assert error.message ==
               "attempt 1's stub (pid #{holder}) still runs after its call returned: its " <>
                 "command line holds the stub's path"
    end

    # The holder starts right before the run's last attempt returns, so the scan finds it alive
    # unless a loaded host runs the scan after the holder's 0.3 s sleep ends. A scan that misses
    # it still passes the run, but no longer tests the poll. A holder whose exit a loaded host
    # delays past `dead?/1`'s poll of at least 1 s fails the run, as the test above shows for a
    # holder that stays alive. Its shell runs `true` after the sleep, so it keeps its arguments
    # instead of `exec`ing the sleep.
    test "a holder of a stub path that exits 0.3 s after the last attempt returns passes the run",
         %{tmp_dir: tmp} do
      attempt = fn
        1_500, stub ->
          send(self(), {:first_stub, stub})

        10_000, stub ->
          assert_received {:first_stub, first}
          pid = run_and_kill(stub)
          start_holder("sleep 0.3; true", first)
          send(self(), {:recorder, pid})
      end

      pid = OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], attempt)

      assert_received {:recorder, ^pid}
    end

    test "a live process that holds a path that only starts with a stub's path passes the run",
         %{tmp_dir: tmp} do
      pid =
        OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], fn _deadline_ms, stub ->
          prefixed = [stub <> ".pid.tmp", Path.join(tmp, "erl-10")]
          send(self(), {:holders, Enum.map(prefixed, &{start_holder("sleep 60; true", &1), &1})})
          run_and_kill(stub)
        end)

      assert is_integer(pid)
      assert_received {:holders, holders}
      # Each holder outlived the check, so the scan read its command line.
      for {holder, path} <- holders, do: assert(holds?(holder, path))
    end
  end

  describe "stub_holders/2" do
    test "lists each process whose command line holds a stub path as one whole argument", %{
      tmp_dir: tmp
    } do
      [one, two] = for n <- 1..2, do: Path.join(tmp, "erl-#{n}")
      proc = Path.join(tmp, "proc")

      write_cmdline(proc, "100", ["/bin/sh", "-c", "sleep 60; true", one])
      write_cmdline(proc, "200", ["/bin/sh", two])
      write_cmdline(proc, "300", [one <> ".pid.tmp", Path.join(tmp, "erl-10"), "x" <> one])
      write_cmdline(proc, "400", ["/bin/sh -c #{one}"])
      # A zombie's command line is empty.
      write_cmdline(proc, "500", [])
      # The /proc/self link names the reading process, not a pid.
      write_cmdline(proc, "self", [one])
      write_cmdline(proc, "600x", [one])

      assert [{one, 1}, {two, 2}] |> OsProcess.stub_holders(proc) |> Enum.sort() ==
               [{1, 100}, {2, 200}]
    end

    test "skips a process that is gone by the time its command line is read", %{tmp_dir: tmp} do
      proc = Path.join(tmp, "proc")
      stub = Path.join(tmp, "erl-1")
      File.mkdir_p!(Path.join(proc, "100"))
      write_cmdline(proc, "200", [stub])

      assert OsProcess.stub_holders([{stub, 1}], proc) == [{1, 200}]
    end

    # `File.read/1` opens and reads in one call, so no test can land a reap between the two. The
    # reader answers as a read of a reaped process's open `cmdline` does.
    test "skips a process reaped while its command line is read", %{tmp_dir: tmp} do
      proc = Path.join(tmp, "proc")
      stub = Path.join(tmp, "erl-1")
      for pid <- ["100", "200"], do: write_cmdline(proc, pid, [stub])
      reaped = Path.join([proc, "100", "cmdline"])

      read = fn
        ^reaped -> {:error, :esrch}
        path -> File.read(path)
      end

      assert OsProcess.stub_holders([{stub, 1}], proc, read) == [{1, 200}]
    end

    test "fails when the proc root cannot be listed", %{tmp_dir: tmp} do
      proc = Path.join(tmp, "proc")

      error =
        assert_raise ExUnit.AssertionError, fn -> OsProcess.stub_holders([{"erl-1", 1}], proc) end

      assert error.message == "OsProcess.assert_deadline_kill/4 cannot list #{proc}: enoent"
    end
  end

  defp write_cmdline(proc, entry, args) do
    dir = Path.join(proc, entry)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "cmdline"), Enum.map(args, &[&1, 0]))
  end

  # Starts `sh -c <script> <path>` through a port, so `path` is the shell's `$0`, and returns
  # its OS pid once `/proc/<pid>/cmdline` holds `path`: until the port's process `exec`s the
  # shell, its command line is its parent's.
  defp start_holder(script, path) do
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", script, path]])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(os_pid)], stderr_to_stdout: true) end)

    await_holds(os_pid, path, 500)
    os_pid
  end

  # Up to 500 reads, 20 ms apart: at least 10 s, since a loaded host can start the shell late.
  defp await_holds(os_pid, path, 0), do: flunk("pid #{os_pid} never held #{path} as an argument")

  defp await_holds(os_pid, path, reads) do
    unless holds?(os_pid, path) do
      Process.sleep(20)
      await_holds(os_pid, path, reads - 1)
    end
  end

  defp holds?(os_pid, path) do
    case File.read("/proc/#{os_pid}/cmdline") do
      {:ok, cmdline} -> path in String.split(cmdline, <<0>>)
      {:error, _} -> false
    end
  end

  # Starts the stub as the parser worker would and returns its OS pid. The stub `exec`s its
  # sleep, so this pid is the one it records.
  defp start_stub(stub) do
    port = Port.open({:spawn_executable, stub}, [:binary])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(os_pid)], stderr_to_stdout: true) end)
    os_pid
  end

  # Waits up to 10 s for the stub's record, since a loaded host can start it past the 1 s of
  # one `await_record/1`.
  defp await_long_record(os_pid, stub) do
    pidfile = stub <> ".pid"

    assert Enum.any?(1..10, fn _ -> OsProcess.await_record(pidfile) != :none end),
           "the stub never recorded its pid in #{pidfile}"

    os_pid
  end

  defp run_and_kill(stub) do
    os_pid = stub |> start_stub() |> await_long_record(stub)
    {_, 0} = System.cmd("kill", ["-9", to_string(os_pid)])
    os_pid
  end

  defp write_later(path, contents, ms) do
    start_supervised!(
      {Task,
       fn ->
         Process.sleep(ms)
         File.write!(path, contents)
       end}
    )
  end

  defp timed(fun) do
    t0 = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - t0, result}
  end
end
