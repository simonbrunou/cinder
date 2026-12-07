defmodule Cinder.Library.BoundedWalkTest do
  # Each test starts its own guard and task supervisor, so a walk a test leaves stuck never
  # refuses another test's.
  use ExUnit.Case, async: true

  import Cinder.BoundedWalkHelpers

  alias Cinder.Library.BoundedWalk

  # A stuck walk logs a warning; a raising one, its task's crash.
  @moduletag :capture_log

  # A walk meant to stick runs under @stuck_deadline. Every other walk gets @deadline, far above
  # what a loaded CI runner takes to start, run and crash a task: a 200 ms one missed it, and on a
  # dev host at load 60 a 10 s one did too (#1512).
  @stuck_deadline 300
  @deadline 30_000
  # Every wait on an answer from the guard, a call, `:sys.get_state/2` or a message the answer lets
  # through, has @wait: on that host the guard missed 5 s (#1512). The tests of a 100 ms
  # `:call_timeout_ms` time it out on purpose.
  @wait 20_000

  setup do
    tasks = start_supervised!(Task.Supervisor)
    %{guard: start_guard(tasks), tasks: tasks}
  end

  test "a walk that never returns ends with {:error, :timeout} at the deadline", %{guard: guard} do
    {elapsed, result} = :timer.tc(fn -> stuck(guard, "/downloads") end, :millisecond)

    assert result == {:error, :timeout}
    assert elapsed >= @stuck_deadline
    assert elapsed < @stuck_deadline + 2_000
    assert_receive {:walking, _pid}, @wait
  end

  describe ":call_timeout_ms (#1512)" do
    test "bounds the walk's task's report that it started: a guard that does not answer it in " <>
           "time exits the caller",
         %{guard: guard} do
      test = self()
      relay = start_caller(fn -> relay(guard, test) end)

      assert {:timeout, {GenServer, :call, [^relay, {:started, "/downloads", ^test, _task}, 100]}} =
               held_start_exit(relay)

      refute_received :spy_walked
    end
  end

  describe "a walk whose caller exits before the walk returns (#1168)" do
    test "is not counted, nor warned about, when its task already exited without returning", %{
      guard: guard
    } do
      walk = stuck_walk()
      caller = start_caller(fn -> run(guard, "/downloads", walk) end)
      assert_receive {:walking, hung}, @wait

      # The guard sees the caller's exit first, with the walk's task already dead.
      :sys.suspend(guard)
      kill(caller)
      kill(hung)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :sys.resume(guard)
          :sys.get_state(guard, @wait)
        end)

      refute log =~ "its caller exited"
      assert {:ok, []} = run(guard, "/downloads", spy_walk())
      assert_received :spy_walked
    end

    test "is not warned about when its caller reported it stuck before its task reached the " <>
           "guard, and that caller then exits",
         %{guard: guard} do
      test = self()
      walk = stuck_walk()
      relay = start_caller(fn -> relay(guard, test) end)

      caller =
        start_caller(fn ->
          send(
            test,
            {:result,
             BoundedWalk.run("/downloads", walk,
               server: relay,
               timeout_ms: 10,
               call_timeout_ms: @wait
             )}
          )

          receive do
            :exit -> :ok
          end
        end)

      ref = Process.monitor(caller)
      assert_receive {:result, {:error, :timeout}}, @wait
      # A task that reaches the relay after `:let_go` would stay held (#1512).
      assert_receive {:held, :started}, @wait
      send(relay, :let_go)
      assert_receive {:walking, _hung}, @wait

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(caller, :exit)
          assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, @wait
          :sys.get_state(guard, @wait)
        end)

      refute log =~ "its caller exited"
      assert {:error, :timeout} = run(guard, "/downloads", spy_walk())
      refute_received :spy_walked
    end

    test "leaves nothing counted when its caller got the result and exits normally", %{
      guard: guard
    } do
      test = self()

      for _round <- 1..100 do
        caller =
          start_caller(fn ->
            send(test, {:result, run(guard, "/downloads", fn -> {:ok, []} end)})
          end)

        # The caller may be gone before the monitor starts: `:noproc` then.
        ref = Process.monitor(caller)
        assert_receive {:result, {:ok, []}}, @wait
        assert_receive {:DOWN, ^ref, :process, ^caller, _reason}, @wait

        assert {:ok, []} = run(guard, "/downloads", spy_walk())
        assert_received :spy_walked
      end
    end
  end

  describe "stuck_roots/1 (#948)" do
    test "reads no stuck walk, with a warning, from a guard that is not running", %{
      guard: guard
    } do
      assert {:error, :timeout} = stuck(guard, "/downloads")
      assert_receive {:walking, _walk}, @wait
      stop_supervised!(BoundedWalk)

      for server <- [guard, :no_such_bounded_walk_guard] do
        {answer, log} =
          ExUnit.CaptureLog.with_log(fn -> stuck_roots(server) end)

        assert answer == %{roots: [], cap_reached?: false}
        assert log =~ "could not read the stuck directory walks"
      end
    end

    test "reads no stuck walk, with a warning, from a guard that does not answer in time, and " <>
           "its late answer never reaches the caller",
         %{guard: guard} do
      assert {:error, :timeout} = stuck(guard, "/downloads")
      assert_receive {:walking, _walk}, @wait
      :sys.suspend(guard)

      {answer, log} =
        ExUnit.CaptureLog.with_log(fn ->
          BoundedWalk.stuck_roots(server: guard, timeout_ms: 100)
        end)

      assert answer == %{roots: [], cap_reached?: false}
      assert log =~ "could not read the stuck directory walks"
      # The check that `:timeout_ms` reached the call: the 1 s default ends with the same answer
      # and the same warning, apart from this number.
      assert log =~ ~r/\{:timeout, \{GenServer, :call, \[#PID<[\d.]+>, :stuck_roots, 100\]\}\}/

      :sys.resume(guard)
      _ = :sys.get_state(guard, @wait)
      refute_receive _late_answer, 100
    end
  end

  defp start_guard(tasks),
    do: start_supervised!({BoundedWalk, name: nil, task_supervisor: tasks})

  defp run(guard, root, fun),
    do: BoundedWalk.run(root, fun, server: guard, timeout_ms: @deadline, call_timeout_ms: @wait)

  defp stuck(guard, root) do
    BoundedWalk.run(root, stuck_walk(),
      server: guard,
      timeout_ms: @stuck_deadline,
      call_timeout_ms: @wait
    )
  end

  defp stuck_roots(guard), do: BoundedWalk.stuck_roots(server: guard, timeout_ms: @wait)

  # Stands in for `guard` and passes each call on to it, which replies to the caller directly,
  # except each call whose request is tagged `hold`, such as a walk task's `{:started, ...}`: those
  # wait until the relay is sent `:let_go`, and the relay tells `test` it holds one with
  # `{:held, hold}`.
  defp relay(guard, test, hold \\ :started), do: relay(guard, test, hold, [])

  defp relay(guard, test, hold, held) do
    receive do
      {:"$gen_call", _from, request} = call when elem(request, 0) == hold ->
        send(test, {:held, hold})
        relay(guard, test, hold, [call | held])

      :let_go ->
        Enum.each(held, &send(guard, &1))
        relay(guard, test, hold, [])

      call ->
        send(guard, call)
        relay(guard, test, hold, held)
    end
  end

  # The exit reason of a walk run with a 100 ms `:call_timeout_ms` through `relay`, which holds its
  # task's `{:started, ...}`. Its admission has the same 100 ms, which a loaded host can miss before
  # the walk starts: the run then goes again, until @wait has passed (#1512).
  defp held_start_exit(relay),
    do: held_start_exit(relay, System.monotonic_time(:millisecond) + @wait)

  defp held_start_exit(relay, until) do
    reason =
      catch_exit(
        BoundedWalk.run("/downloads", spy_walk(),
          server: relay,
          timeout_ms: @deadline,
          call_timeout_ms: 100
        )
      )

    case reason do
      {:timeout, {GenServer, :call, [_relay, {:admit, _root}, _timeout]}} ->
        if System.monotonic_time(:millisecond) < until,
          do: held_start_exit(relay, until),
          else: reason

      reason ->
        reason
    end
  end

  # Unlinked from the test, so killing it leaves the test running.
  defp start_caller(fun), do: start_supervised!({Task, fun}, id: make_ref())

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, @wait
  end

  defp stuck_walk do
    test = self()
    fn -> hang_walk(test) end
  end

  # A healthy walk that reports it ran.
  defp spy_walk do
    test = self()

    fn ->
      send(test, :spy_walked)
      {:ok, []}
    end
  end
end
