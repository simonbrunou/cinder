defmodule Cinder.Download.PollerSkeletonTest do
  use ExUnit.Case, async: true

  import Cinder.PollerHelpers
  import ExUnit.CaptureLog

  alias Cinder.Download.{PollerProgress, PollerSkeleton}

  defmodule TestPoller do
    @default_interval :timer.hours(1)
    use Cinder.Download.PollerSkeleton, log_prefix: "test poller", stateful: false

    defp do_poll, do: :ok

    # Reproduces #139's clause error at runtime. The offending term is routed through the process
    # dictionary (typed `term()`) so the compiler can't statically flag the mismatch.
    def isolate_raise do
      Process.put(:bad_arg, :not_a_binary)
      isolate("unit 1", fn -> String.trim(Process.get(:bad_arg)) end)
    end

    def isolate_throw, do: isolate("unit 2", fn -> throw(:bail) end)
  end

  # Issue #139: a bare Exception.message left an intermittent clause error undiagnosable —
  # the log must carry the stacktrace so the failing call site self-identifies.
  test "isolate/2 logs the stacktrace on a raise" do
    log = capture_log(fn -> TestPoller.isolate_raise() end)

    assert log =~ "test poller skipped unit 1"
    assert log =~ "no function clause matching in String.trim/1"
    assert log =~ "poller_skeleton_test.exs"
  end

  test "isolate/2 logs the stacktrace on a throw" do
    log = capture_log(fn -> TestPoller.isolate_throw() end)

    assert log =~ "test poller skipped unit 2"
    assert log =~ ":bail"
    assert log =~ "poller_skeleton_test.exs"
  end

  # A `stateful: true` poller with the search backoff (`Cinder.Download.Poller`, `TvPoller`) —
  # models the do_poll/1 shape the real pollers use: a preamble wrapped in isolate/2, then
  # further work.
  defmodule StatefulPreambleTestPoller do
    @default_interval :timer.hours(1)
    @search_retry_after 60
    use Cinder.Download.PollerSkeleton, log_prefix: "stateful test poller"

    # Exposes the private do_poll/1 for a synchronous, in-process call (mirrors
    # TestPoller.isolate_raise/0 above) — no GenServer needed to exercise the preamble wrap.
    def run_tick(state), do: do_poll(state)

    defp do_poll(_state) do
      isolate("preamble", fn -> raise "preamble boom" end)
      Process.put(:tick_continued, true)
      :ok
    end
  end

  test "a preamble raise does not prevent the rest of the tick from running" do
    Process.delete(:tick_continued)

    log =
      capture_log(fn ->
        assert :ok = StatefulPreambleTestPoller.run_tick(%{search_retry_after: 60})
      end)

    assert log =~ "stateful test poller skipped preamble"
    assert log =~ "preamble boom"
    assert Process.get(:tick_continued) == true
  end

  test "a stateful poller stamps :persistent_term with its last successful tick" do
    :persistent_term.erase({StatefulPreambleTestPoller, :last_run})
    :persistent_term.erase({StatefulPreambleTestPoller, :started_at})
    PollerProgress.reset(StatefulPreambleTestPoller)

    on_exit(fn ->
      :persistent_term.erase({StatefulPreambleTestPoller, :last_run})
      :persistent_term.erase({StatefulPreambleTestPoller, :started_at})
      PollerProgress.reset(StatefulPreambleTestPoller)
    end)

    refute StatefulPreambleTestPoller.status().last_run_at
    refute StatefulPreambleTestPoller.status().started_at

    pid = start_supervised!({StatefulPreambleTestPoller, interval: :timer.hours(1)})

    # init/1 stamps started_at (the /healthz first-tick guard reads it) before any tick completes.
    assert %DateTime{} = StatefulPreambleTestPoller.status().started_at

    capture_log(fn -> assert :ok = StatefulPreambleTestPoller.poll(pid) end)

    assert %DateTime{} = last_run_at = StatefulPreambleTestPoller.status().last_run_at
    assert DateTime.diff(DateTime.utc_now(), last_run_at) < 5
  end

  # Runs the steps the test puts in its state: `{:unit, label, fun}` through isolate/2, and
  # `{:bare, fun}` outside any unit, as the real pollers' list queries run between units.
  defmodule SteppedTestPoller do
    @default_interval :timer.hours(1)
    @search_retry_after 60
    use Cinder.Download.PollerSkeleton, log_prefix: "stepped test poller"

    # Read at compile time, after the skeleton injected its functions.
    @search_due_defined Module.defines?(__MODULE__, {:search_due?, 2}, :defp)
    def search_due_defined?, do: @search_due_defined

    # A unit nested in another, called from a step that runs in the poller's process.
    def nested(label, fun), do: isolate(label, fun)

    defp do_poll(state) do
      Enum.each(Map.get(state, :steps, []), &run_step/1)
      :ok
    end

    defp run_step({:unit, label, fun}), do: isolate(label, fun)
    defp run_step({:bare, fun}), do: fun.()
  end

  @tag :capture_log
  test "each unit's start and finish stamps progress, nested and raising units included" do
    PollerProgress.reset(SteppedTestPoller)

    on_exit(fn ->
      :persistent_term.erase({SteppedTestPoller, :last_run})
      :persistent_term.erase({SteppedTestPoller, :started_at})
      PollerProgress.reset(SteppedTestPoller)
    end)

    pid = start_supervised!({SteppedTestPoller, interval: :timer.hours(1)})
    test = self()

    hold = fn tag ->
      send(test, {:held, tag})

      receive do
        :go -> :ok
      end
    end

    steps = [
      {:unit, "first", fn -> hold.(:in_first) end},
      {:bare, fn -> hold.(:after_first) end},
      {:unit, "raising",
       fn ->
         hold.(:in_raising)
         raise "Database busy"
       end},
      {:bare, fn -> hold.(:after_raising) end},
      {:unit, "outer",
       fn ->
         hold.(:before_inner)
         SteppedTestPoller.nested("inner", fn -> hold.(:in_inner) end)
         hold.(:after_inner)
       end}
    ]

    :sys.replace_state(pid, &Map.put(&1, :steps, steps))
    send(pid, :poll)

    # At each hold the stamp is newer than the old one the test left at the hold before, so a
    # unit's start or finish stamped it in between: the step names which one.
    old = PollerProgress.now_ms() - :timer.minutes(11)

    for tag <-
          [:in_first, :after_first, :in_raising, :after_raising] ++
            [:before_inner, :in_inner, :after_inner] do
      assert_receive {:held, ^tag}, 5_000
      assert %{tick_in_flight?: true, last_progress_at: at} = SteppedTestPoller.status()
      assert at > old, "no progress stamped before #{tag}"

      PollerProgress.mark(SteppedTestPoller, old)
      assert SteppedTestPoller.status().last_progress_at == old
      send(pid, :go)
    end

    poll_until(fn -> not SteppedTestPoller.status().tick_in_flight? end, timeout: 10_000)
    assert %{last_progress_at: nil, last_run_at: %DateTime{}} = SteppedTestPoller.status()
  end

  test "a (re)started stateful poller clears the in-flight state a killed process left" do
    on_exit(fn ->
      :persistent_term.erase({SteppedTestPoller, :last_run})
      :persistent_term.erase({SteppedTestPoller, :started_at})
      PollerProgress.reset(SteppedTestPoller)
    end)

    PollerProgress.tick_started(SteppedTestPoller)
    assert SteppedTestPoller.status().tick_in_flight?

    start_supervised!({SteppedTestPoller, interval: :timer.hours(1)})

    assert %{tick_in_flight?: false, last_progress_at: nil} = SteppedTestPoller.status()
  end

  # #845: a stateful poller with no search pass, as `Cinder.Download.BookPoller` is. It declares
  # no `@search_retry_after`, so the skeleton must not read one.
  defmodule NoBackoffTestPoller do
    @default_interval :timer.hours(1)
    use Cinder.Download.PollerSkeleton,
      log_prefix: "no backoff test poller",
      search_backoff: false

    @search_due_defined Module.defines?(__MODULE__, {:search_due?, 2}, :defp)
    def search_due_defined?, do: @search_due_defined

    defp do_poll(_state), do: :ok
  end

  describe "search backoff" do
    setup do
      on_exit(fn ->
        for poller <- [SteppedTestPoller, NoBackoffTestPoller] do
          :persistent_term.erase({poller, :last_run})
          :persistent_term.erase({poller, :started_at})
          PollerProgress.reset(poller)
        end
      end)
    end

    test "a stateful poller gets search_due?/2 and takes search_retry_after from its start option or attribute" do
      assert SteppedTestPoller.search_due_defined?()

      default = start_supervised!({SteppedTestPoller, interval: :timer.hours(1)}, id: :default)
      assert :sys.get_state(default) == %{interval: :timer.hours(1), search_retry_after: 60}

      given =
        start_supervised!(
          {SteppedTestPoller, interval: :timer.hours(1), search_retry_after: 0, name: nil},
          id: :given
        )

      assert :sys.get_state(given) == %{interval: :timer.hours(1), search_retry_after: 0}
    end

    test "search_backoff: false leaves out search_due?/2 and the state key, and ignores the start option" do
      refute NoBackoffTestPoller.search_due_defined?()

      pid = start_supervised!({NoBackoffTestPoller, interval: 5_000, search_retry_after: 0})
      assert :sys.get_state(pid) == %{interval: 5_000}
      assert :ok = NoBackoffTestPoller.poll(pid)
    end
  end

  defmodule FirstIntervalTestPoller do
    @default_interval :timer.hours(1)
    use Cinder.Download.PollerSkeleton,
      log_prefix: "first interval poller",
      stateful: false,
      first_interval: 50

    defp do_poll do
      if watcher = Process.whereis(:first_interval_poller_watcher),
        do: send(watcher, :first_interval_polled)

      :ok
    end
  end

  # #2115 moved the boot path of a worker with no pass log; such a worker still runs its first
  # pass after its `first_interval:`, not after its interval.
  test "a worker with no pass log runs its first pass after its first_interval" do
    Process.register(self(), :first_interval_poller_watcher)
    start_supervised!(FirstIntervalTestPoller)
    assert_receive :first_interval_polled, 2_000
  end

  test "poll/1 emits [:cinder, :poller, :tick] with the poller module and a duration" do
    start_supervised!({TestPoller, interval: :timer.hours(1)})

    {result, events} =
      Cinder.TelemetryHelpers.capture([:cinder, :poller, :tick], fn -> TestPoller.poll() end)

    assert result == :ok
    assert [{%{duration: duration}, %{poller: TestPoller}}] = events
    assert is_integer(duration) and duration >= 0
  end

  describe "search_hold_end/3" do
    @now ~U[2026-12-05 12:00:00.000000Z]

    defp backing_off(offset_us),
      do: {:indexers_backing_off, DateTime.add(@now, offset_us, :microsecond)}

    test "a retry_at after now ends the hold, however soon or late, whatever no_indexers_hold is" do
      for offset_us <- [1, 10_000_000, 3_600_000_000], hold <- [0, 17, 60] do
        retry_at = DateTime.add(@now, offset_us, :microsecond)

        assert PollerSkeleton.search_hold_end(backing_off(offset_us), @now, hold) == retry_at
      end
    end

    test "a retry_at at or before now holds 60 s from now, whatever no_indexers_hold is" do
      for offset_us <- [0, -1, -30_000_000, -3_600_000_000], hold <- [0, 17, 60] do
        assert PollerSkeleton.search_hold_end(backing_off(offset_us), @now, hold) ==
                 ~U[2026-12-05 12:01:00.000000Z]
      end
    end

    test "no indexer enabled holds no_indexers_hold seconds from now, 0 included" do
      assert PollerSkeleton.search_hold_end(:no_indexers, @now, 17) ==
               ~U[2026-12-05 12:00:17.000000Z]

      assert PollerSkeleton.search_hold_end(:no_indexers, @now, 0) == @now
    end

    test "any other answer gets no hold" do
      for reason <- [
            :timeout,
            {:no_indexer_answered, :report},
            {:indexers_backing_off, :not_a_datetime}
          ] do
        assert PollerSkeleton.search_hold_end(reason, @now, 60) == nil
      end
    end
  end

  # #2115: the subtitle sweep's first pass after a start, with its 12 h interval and 5 min floor.
  describe "first_delay/4" do
    @at ~U[2026-12-05 12:00:00Z]
    @interval 43_200_000
    @floor 300_000

    defp pass(started_s, finished_s) do
      %{
        started_at: started_s && DateTime.add(@at, started_s, :second),
        finished_at: finished_s && DateTime.add(@at, finished_s, :second)
      }
    end

    test "no stored pass arms the floor" do
      assert PollerSkeleton.first_delay(nil, @at, @interval, @floor) == 300_000
    end

    test "a pass that finished more than an interval ago arms the floor" do
      pass = pass(-(13 * 3600 + 600), -13 * 3600)
      assert PollerSkeleton.first_delay(pass, @at, @interval, @floor) == 300_000
    end

    test "a pass due sooner than the floor arms the floor" do
      pass = pass(-(11 * 3600 + 58 * 60 + 600), -(11 * 3600 + 58 * 60))
      assert PollerSkeleton.first_delay(pass, @at, @interval, @floor) == 300_000
    end

    test "a pass that finished 1 h ago arms the rest of the interval, 11 h" do
      pass = pass(-(3600 + 600), -3600)
      assert PollerSkeleton.first_delay(pass, @at, @interval, @floor) == 39_600_000
    end

    test "a pass cut short 30 min ago, after one that finished 20 h ago, runs 1 h after its start" do
      pass = pass(-1800, -20 * 3600)
      assert PollerSkeleton.first_delay(pass, @at, @interval, @floor) == 1_800_000
    end

    test "a first pass cut short 20 min ago, with no finish stored, runs 1 h after its start" do
      assert PollerSkeleton.first_delay(pass(-1200, nil), @at, @interval, @floor) == 2_400_000
    end

    test "a finish stored 2 h in the future arms one interval, not 14 h" do
      pass = pass(-600, 2 * 3600)
      assert PollerSkeleton.first_delay(pass, @at, @interval, @floor) == 43_200_000
    end

    test "an interval shorter than the floor caps the delay" do
      assert PollerSkeleton.first_delay(nil, @at, 60_000, @floor) == 60_000
    end
  end

  test "pass_log: needs the stateless flavour and a first_interval:" do
    for opts <- [
          "stateful: false, pass_log: Cinder.Subtitles.SweepRun",
          "first_interval: 1, pass_log: Cinder.Subtitles.SweepRun"
        ] do
      source = """
      defmodule Cinder.Download.PollerSkeletonTest.BadPassLog do
        @default_interval 1_000
        use Cinder.Download.PollerSkeleton, log_prefix: "bad", #{opts}
      end
      """

      assert_raise ArgumentError, "pass_log: needs stateful: false and a first_interval:", fn ->
        Code.compile_string(source)
      end
    end
  end
end
