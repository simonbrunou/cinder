defmodule Cinder.Acquisition.IndexerSource.Native.LeaseTest do
  # The per-indexer slot lease of `Cinder.Acquisition.IndexerSource.Native` (#1655), on a private
  # instance whose clock the test moves and whose config the test hands it, so the spacing rules
  # read their literal values without waiting them out (testing.md, the limit bullet). A
  # holder is a process that runs `Lease.run/4` and waits for the test's `:finish`, so the test
  # decides when each request ends.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Cinder.Acquisition.IndexerSource.Native.Lease
  alias Cinder.Acquisition.IndexerSource.Native.Lease.Carry

  setup do
    %{clock: start_supervised!({Agent, fn -> 0 end})}
  end

  defp start_lease(clock, config) do
    start_supervised!(
      {Lease, name: nil, clock: fn -> Agent.get(clock, & &1) end, config: fn -> config end}
    )
  end

  defp set_clock(clock, ms), do: Agent.update(clock, fn _ms -> ms end)

  # Makes the lease look again at every indexer, as its timer would once the clock has moved.
  defp check(lease) do
    send(lease, :check)
    :sys.get_state(lease)
  end

  defp far_deadline, do: System.monotonic_time(:millisecond) + 60_000

  # The process that holds `key`'s slot once the lease has looked at it again. A grant is sent
  # inside the lease process, so this answers it before the holder's own message can arrive.
  defp holder_pid(lease, key) do
    case check(lease).indexers do
      %{^key => %{holder: {pid, _ref, _monitor, _delay}}} -> pid
      _free -> nil
    end
  end

  # Waits until the lease holds `pid`'s request, as its holder or a waiter.
  defp await_seen(lease, pid, rounds \\ 200) do
    entries = Map.values(:sys.get_state(lease).indexers)

    seen? =
      Enum.any?(entries, fn entry ->
        waiters = :queue.to_list(entry.interactive) ++ :queue.to_list(entry.background)
        Enum.any?([entry.holder | waiters], &match?({^pid, _ref, _monitor, _delay}, &1))
      end)

    cond do
      seen? -> :ok
      rounds > 0 -> Process.sleep(5) && await_seen(lease, pid, rounds - 1)
      true -> flunk("the lease never saw #{inspect(pid)}'s request")
    end
  end

  # A process that asks `lease` for the slot of `key` and, once granted, tells the test
  # `{:running, tag}` and holds the slot until the test sends it `:finish`. The test then gets
  # `{:done, tag, answer}` with `Lease.run/4`'s answer. `await: false` skips the wait for the
  # lease to hold the request, for one the lease answers at once.
  defp holder(lease, key, tag, opts \\ []) do
    test_pid = self()
    {await?, opts} = Keyword.pop(opts, :await, true)
    opts = Keyword.put_new(opts, :deadline_at, far_deadline())

    pid =
      start_supervised!(
        {Task,
         fn ->
           answer =
             Lease.run(lease, key, opts, fn ->
               send(test_pid, {:running, tag})

               receive do
                 :finish -> tag
               end
             end)

           send(test_pid, {:done, tag, answer})
         end},
        id: make_ref()
      )

    # The request reaches the lease before the test goes on, so queue order is the test's order.
    if await?, do: await_seen(lease, pid)
    pid
  end

  defp finish(pid, tag) do
    send(pid, :finish)
    assert_receive {:done, ^tag, {:ran, ^tag}}
  end

  describe "spacing" do
    test "with no spacing set, the next request starts 2 s after the previous one ended", %{
      clock: clock
    } do
      lease = start_lease(clock, [])
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      _second = holder(lease, 1, :second)

      set_clock(clock, 10_000)
      finish(first, :first)

      set_clock(clock, 11_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 12_000)
      check(lease)
      assert_receive {:running, :second}
    end
  end

  describe "one request at a time" do
    test "two indexers never wait for each other", %{clock: clock} do
      lease = start_lease(clock, [])
      _first = holder(lease, 1, :first)
      _other = holder(lease, 2, :other)

      assert_receive {:running, :first}
      assert_receive {:running, :other}
    end
  end

  describe "a process that dies" do
    test "a waiter killed in the queue leaves it", %{clock: clock} do
      lease = start_lease(clock, spacing_ms: 0)
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      gone = holder(lease, 1, :gone)
      _third = holder(lease, 1, :third)

      Process.exit(gone, :kill)
      finish(first, :first)

      assert_receive {:running, :third}
      refute_received {:running, :gone}
    end
  end

  describe "the deadline" do
    test "a request still queued at the deadline never runs and reads as skipped by it", %{
      clock: clock
    } do
      lease = start_lease(clock, spacing_ms: 0)
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      deadline_at = System.monotonic_time(:millisecond) + 100
      _late = holder(lease, 1, :late, deadline_at: deadline_at)

      assert_receive {:done, :late, {:not_run, {:skipped, :deadline}}}, 2_000
      assert System.monotonic_time(:millisecond) >= deadline_at

      _next = holder(lease, 1, :next)
      finish(first, :first)

      assert_receive {:running, :next}
      refute_received {:running, :late}
    end

    test "a grant that reaches the waiter only after its deadline runs nothing", %{clock: clock} do
      lease = start_lease(clock, spacing_ms: 0)
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      deadline_at = System.monotonic_time(:millisecond) + 200
      late = holder(lease, 1, :late, deadline_at: deadline_at)

      # The waiter sleeps through its deadline with the grant already in its mailbox.
      :erlang.suspend_process(late)
      finish(first, :first)
      assert {:messages, [{Lease, _ref, :granted}]} = Process.info(late, :messages)
      Process.sleep(300)
      :erlang.resume_process(late)

      assert_receive {:done, :late, {:not_run, {:skipped, :deadline}}}
      refute_received {:running, :late}

      # The slot it was granted is free again.
      _next = holder(lease, 1, :next)
      assert_receive {:running, :next}
    end

    test "a deadline already past sends nothing, even with the slot free", %{clock: clock} do
      lease = start_lease(clock, [])
      past = System.monotonic_time(:millisecond) - 1
      _late = holder(lease, 1, :late, deadline_at: past, await: false)

      assert_receive {:done, :late, {:not_run, {:skipped, :deadline}}}
      refute_received {:running, :late}

      # The slot was never taken: the next request starts at once.
      _next = holder(lease, 1, :next)
      assert_receive {:running, :next}
    end
  end

  describe "the gate after the grant" do
    test "a gate that says no runs nothing, answers its outcome and keeps the spacing as it was",
         %{clock: clock} do
      lease = start_lease(clock, [])
      until = ~U[2026-11-26 12:01:00Z]
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      _gated = holder(lease, 1, :gated, gate: fn -> {:skipped, {:backoff, until}} end)
      finish(first, :first)

      set_clock(clock, 2_000)
      check(lease)
      assert_receive {:done, :gated, {:not_run, {:skipped, {:backoff, ^until}}}}
      refute_received {:running, :gated}

      # Nothing was sent, so the next request may start at once: the spacing still counts from
      # the first request's end.
      _next = holder(lease, 1, :next)
      assert_receive {:running, :next}
    end
  end

  describe "a lease that is not there" do
    test "answers never started and runs nothing" do
      lease = start_supervised!({Lease, name: nil})
      stop_supervised!(Lease)
      test_pid = self()

      assert {:not_run, {:skipped, :deadline}} =
               Lease.run(lease, 1, [deadline_at: far_deadline()], fn ->
                 send(test_pid, :ran)
               end)

      refute_received :ran
    end

    test "a lease that dies with a waiter queued answers that waiter never started", %{
      clock: clock
    } do
      lease = start_lease(clock, spacing_ms: 0)
      _first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      _waiter = holder(lease, 1, :waiter)

      stop_supervised!(Lease)

      assert_receive {:done, :waiter, {:not_run, {:skipped, :deadline}}}
      refute_received {:running, :waiter}
    end
  end

  # A named lease the test supervisor restarts, so a kill hands its carried state to the next
  # process (#1771). Each test gets its own name: the module is async.
  defp lease_name, do: :"#{inspect(__MODULE__)}.#{System.unique_integer([:positive])}"

  defp start_named_lease(clock, config, name \\ lease_name()) do
    on_exit(fn -> :ets.delete(Carry.table(), name) end)

    start_supervised!(
      {Lease, name: name, clock: fn -> Agent.get(clock, & &1) end, config: fn -> config end}
    )

    name
  end

  defp restart(lease) do
    old = GenServer.whereis(lease)
    monitor = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^old, :killed}
    await_restart(lease, old)
  end

  defp await_restart(lease, old, rounds \\ 200) do
    case GenServer.whereis(lease) do
      pid when is_pid(pid) and pid != old -> pid
      _not_yet when rounds > 0 -> Process.sleep(5) && await_restart(lease, old, rounds - 1)
      _never -> flunk("#{inspect(lease)} never restarted")
    end
  end

  # A process that runs one request like `holder/4`, then stays alive: on `:again` it asks once
  # more for the same indexer, tells the test `{:running, {tag, :again}}` once granted and holds
  # that slot until the next `:finish`.
  defp lingering_holder(lease, key, tag) do
    test_pid = self()
    run = &Lease.run(lease, key, [deadline_at: far_deadline()], &1)

    pid =
      start_supervised!(
        {Task,
         fn ->
           answer =
             run.(fn ->
               send(test_pid, {:running, tag})

               receive do
                 :finish -> tag
               end
             end)

           send(test_pid, {:done, tag, answer})

           receive do
             :again ->
               run.(fn ->
                 send(test_pid, {:running, {tag, :again}})

                 receive do
                   :finish -> tag
                 end
               end)
           end

           receive do
             :never -> :ok
           end
         end},
        id: make_ref()
      )

    await_seen(lease, pid)
    pid
  end

  # Waits until `pid` no longer holds `key`'s slot: the lease reads a holder's death from its own
  # monitor, which no message of the test orders.
  defp await_freed(lease, key, pid, rounds \\ 200) do
    cond do
      holder_pid(lease, key) != pid -> :ok
      rounds > 0 -> Process.sleep(5) && await_freed(lease, key, pid, rounds - 1)
      true -> flunk("#{inspect(pid)} still holds #{inspect(key)}")
    end
  end

  # Waits until a call sits in the mailbox of the suspended process `pid`.
  defp await_queued_call(pid, rounds \\ 200) do
    case Process.info(pid, :messages) do
      {:messages, [_call | _rest]} -> :ok
      _empty when rounds > 0 -> Process.sleep(5) && await_queued_call(pid, rounds - 1)
      _never -> flunk("no call reached #{inspect(pid)}")
    end
  end

  describe "a lease that restarts" do
    test "a request the old process granted keeps its slot, and the next one waits for its end and the spacing",
         %{clock: clock} do
      lease = start_named_lease(clock, spacing_ms: 5_000)
      first = lingering_holder(lease, 1, :first)
      assert_receive {:running, :first}

      restart(lease)
      _second = holder(lease, 1, :second)
      assert holder_pid(lease, 1) == first

      # The release reaches the new process: the first holder stays alive after it.
      set_clock(clock, 1_000)
      finish(first, :first)
      set_clock(clock, 5_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 6_000)
      check(lease)
      assert_receive {:running, :second}
    end

    test "a request that ended before the restart keeps its spacing", %{clock: clock} do
      lease = start_named_lease(clock, spacing_ms: 60_000)
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}
      finish(first, :first)

      restart(lease)
      _second = holder(lease, 1, :second)
      set_clock(clock, 59_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 60_000)
      check(lease)
      assert_receive {:running, :second}
    end

    test "a holder that releases after the restart and asks again gets the slot after the spacing",
         %{clock: clock} do
      lease = start_named_lease(clock, spacing_ms: 5_000)
      first = lingering_holder(lease, 1, :first)
      assert_receive {:running, :first}

      restart(lease)
      finish(first, :first)
      send(first, :again)
      await_seen(lease, first)
      set_clock(clock, 4_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 5_000)
      check(lease)
      assert_receive {:running, {:first, :again}}
    end

    test "a holder of the old process that dies frees the slot, with the spacing from its death",
         %{clock: clock} do
      lease = start_named_lease(clock, spacing_ms: 5_000)
      first = holder(lease, 1, :first)
      assert_receive {:running, :first}

      restart(lease)
      _second = holder(lease, 1, :second)
      set_clock(clock, 1_000)
      Process.exit(first, :kill)
      await_freed(lease, 1, first)
      set_clock(clock, 5_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 6_000)
      check(lease)
      assert_receive {:running, :second}
    end

    test "a release the old process dies with goes again to the process that carried the slot",
         %{clock: clock} do
      lease = start_named_lease(clock, spacing_ms: 5_000)
      first = lingering_holder(lease, 1, :first)
      assert_receive {:running, :first}

      old = GenServer.whereis(lease)
      :erlang.suspend_process(old)
      send(first, :finish)
      await_queued_call(old)
      restart(lease)
      assert_receive {:done, :first, {:ran, :first}}, 2_000

      _second = holder(lease, 1, :second)
      set_clock(clock, 4_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 5_000)
      check(lease)
      assert_receive {:running, :second}
    end

    test "a waiter the old process carried as the holder before its grant went out frees the slot unused",
         %{clock: clock} do
      name = lease_name()
      on_exit(fn -> :ets.delete(Carry.table(), name) end)
      config = fn -> [spacing_ms: 5_000] end
      spec = {Lease, name: name, clock: fn -> Agent.get(clock, & &1) end, config: config}
      old = start_supervised!(Supervisor.child_spec(spec, id: :old, restart: :temporary))

      first = holder(name, 1, :first)
      assert_receive {:running, :first}
      waiter = lingering_holder(name, 1, :waiter)
      finish(first, :first)

      # The old process granted the waiter, carried it and died before the grant went out.
      %{^waiter => ref} =
        :sys.get_state(old).indexers[1].background
        |> :queue.to_list()
        |> Map.new(fn {pid, ref, _monitor, _delay} -> {pid, ref} end)

      :erlang.suspend_process(waiter)
      stop_supervised!(:old)
      :ets.insert(Carry.table(), {name, %{1 => {{waiter, ref, 0}, nil}}})
      start_supervised!(Supervisor.child_spec(spec, id: :new))
      assert holder_pid(name, 1) == waiter
      :erlang.resume_process(waiter)

      assert_receive {:done, :waiter, {:not_run, {:skipped, :deadline}}}
      _next = holder(name, 1, :next)
      assert_receive {:running, :next}
    end

    test "a holder whose release the restart lost frees its slot, as used, when it asks again",
         %{clock: clock} do
      name = lease_name()
      test_pid = self()

      asker =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :ask ->
                 answer = Lease.run(name, 1, [deadline_at: far_deadline()], fn -> :asked end)
                 send(test_pid, {:done, :asker, answer})
             end
           end},
          id: make_ref()
        )

      # What a release sent while no lease was registered leaves: the slot carried as held.
      :ets.insert(Carry.table(), {name, %{1 => {{asker, make_ref(), 0}, nil}}})
      lease = start_named_lease(clock, [spacing_ms: 5_000], name)
      assert holder_pid(lease, 1) == asker

      send(asker, :ask)
      await_freed(lease, 1, asker)
      set_clock(clock, 4_999)
      assert holder_pid(lease, 1) == nil

      set_clock(clock, 5_000)
      check(lease)
      assert_receive {:done, :asker, {:ran, :asked}}
    end

    # Its own supervisor, since the test supervisor allows any number of restarts: three crashes
    # in 5 s end this one, as they would end `Cinder.Supervisor`.
    test "a lease that crashes freeing a carried holder restarts once, without that holder", %{
      clock: clock
    } do
      name = lease_name()
      on_exit(fn -> :ets.delete(Carry.table(), name) end)
      config = fn -> raise "the spacing cannot be read" end
      spec = {Lease, name: name, clock: fn -> Agent.get(clock, & &1) end, config: config}

      supervisor =
        start_supervised!(%{
          id: :supervisor,
          start: {Supervisor, :start_link, [[spec], [strategy: :one_for_one]]},
          type: :supervisor
        })

      first = holder(name, 1, :first)
      assert_receive {:running, :first}
      old = GenServer.whereis(name)
      set_clock(clock, 1_000)
      Process.exit(first, :kill)
      await_restart(name, old)

      # The default spacing still counts from the holder's death.
      _next = holder(name, 1, :next)
      set_clock(clock, 2_999)
      assert holder_pid(name, 1) == nil

      set_clock(clock, 3_000)
      check(name)
      assert_receive {:running, :next}
      assert Process.alive?(supervisor)
    end

    test "a release to a named lease that stays down ends after its retries", %{clock: clock} do
      name = lease_name()
      on_exit(fn -> :ets.delete(Carry.table(), name) end)
      spec = {Lease, name: name, clock: fn -> Agent.get(clock, & &1) end, config: fn -> [] end}
      start_supervised!(Supervisor.child_spec(spec, id: :lease, restart: :temporary))
      first = holder(name, 1, :first)
      assert_receive {:running, :first}

      # The ten retries sleep 100 ms in all, and a release with no cap never ends.
      stop_supervised!(:lease)
      send(first, :finish)
      assert_receive {:done, :first, {:ran, :first}}, 10_000
    end

    test "a carried row the new process cannot read leaves it empty, with one warning", %{
      clock: clock
    } do
      name = lease_name()
      :ets.insert(Carry.table(), {name, %{1 => :not_an_entry}})

      {lease, log} = with_log(fn -> start_named_lease(clock, [spacing_ms: 5_000], name) end)

      assert [_one] = Regex.scan(~r/cannot read its carried state/, log)
      assert log =~ inspect(name)
      assert :sys.get_state(lease).indexers == %{}
      _next = holder(lease, 1, :next)
      assert_receive {:running, :next}
    end
  end
end
