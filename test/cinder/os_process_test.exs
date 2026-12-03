defmodule Cinder.Test.OsProcessTest do
  # `await_record/1` is how the kill tests of `Cinder.BoundedCommandTest`, `Cinder.DiskTest`,
  # `Cinder.Library.MediaInfo.FfprobeTest` and `Cinder.Subtitles.Sync.FfsubsyncTest` tell a stub
  # that left no record from one that recorded (#1401). In the `await_record/1` tests no
  # subprocess writes a record: a test writes the file itself, or writes no record. The
  # `assert_deadline_kill/4` tests (#1845) run the stubs it writes.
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
  # before the worker started. The deadlines are only numbers here, so no attempt waits one out.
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
