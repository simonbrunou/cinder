defmodule Cinder.Acquisition.IndexerSource.Native.TestRunnerTest do
  # The runner of the per-indexer Test (#1660, #1625 point 11). Each Test runs the real
  # `Native.test_indexer/1` with the Newznab type pointed at `IndexerAdapterMock`, whose stub
  # blocks until the test answers (`Cinder.TestRunnerHelpers`), so the stored outcome is the one
  # `IndexerStatus.record_test/3` wrote.
  #
  # Not async: the runner, its supervisor and the adapter map are app-wide, its tasks reach the
  # database through the shared sandbox, and the Mox stub is global for them.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures, only: [indexer!: 2]
  import Cinder.TestRunnerHelpers

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerState, TestRunner}
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]

  setup {Mox, :set_mox_global}

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    block_tests()
    stop_tests_on_exit()
    :ok = TestRunner.subscribe()
    :ok
  end

  defp last_test(id), do: Enum.find(IndexerState.list(@now), &(&1.id == id)).last_test

  test "a second start while the Test runs starts nothing" do
    indexer = indexer!(:newznab, "nzb.example")

    assert TestRunner.start(indexer.id) == :ok
    assert_receive {:test_started, task_pid, _id}

    assert TestRunner.start(indexer.id) == {:error, :running}
    assert [^task_pid] = Task.Supervisor.children(TestRunner.TaskSupervisor)

    answer(task_pid, :test_success)
    assert_receive {TestRunner, :finished, _id, {:ok, _last_test}}
    refute_received {:test_started, _pid, _id}
  end

  describe "the mark clears and a new Test can start" do
    test "after a Test that raises, which stores nothing" do
      ExUnit.CaptureLog.capture_log(fn -> assert_clears(:raise, {:error, :crashed}) end)
    end
  end

  # Runs one Test that answers `answer`, checks its finish carries `result` and that the mark has
  # cleared by then, and that a second Test of the same indexer then starts.
  defp assert_clears(answer, result) do
    indexer = indexer!(:newznab, "nzb.example")
    id = indexer.id

    assert TestRunner.start(id) == :ok
    assert_receive {:test_started, task_pid, ^id}
    answer(task_pid, answer)

    assert_receive {TestRunner, :finished, ^id, ^result}
    assert TestRunner.running() == MapSet.new()

    if answer == :raise, do: assert(last_test(id) == nil)

    assert TestRunner.start(id) == :ok
    assert_receive {:test_started, second_pid, ^id}
    answer(second_pid, :test_success)
    assert_receive {TestRunner, :finished, ^id, {:ok, _}}
  end

  # #1807: the dialog save asks through `start_or_queue/1`.
  describe "start_or_queue/1" do
    # The next start or finish of `id` the runner broadcast, in the order they arrived.
    defp next_event(id) do
      receive do
        {TestRunner, :started, ^id} -> :started
        {TestRunner, :finished, ^id, result} -> {:finished, result}
      after
        1_000 -> flunk("no start or finish of indexer #{id}")
      end
    end

    # Starts a Test of a new indexer and queues one behind it: the indexer's id and the running
    # Test's task.
    defp start_and_queue do
      indexer = indexer!(:newznab, "nzb.example")
      id = indexer.id
      assert TestRunner.start(id) == :ok
      assert next_event(id) == :started
      assert_receive {:test_started, task_pid, ^id}
      assert TestRunner.start_or_queue(id) == :queued
      {indexer, task_pid}
    end

    test "start/1 while a Test runs answers {:error, :running} and queues nothing" do
      indexer = indexer!(:newznab, "nzb.example")
      id = indexer.id
      assert TestRunner.start(id) == :ok
      assert_receive {:test_started, task_pid, ^id}

      assert TestRunner.start(id) == {:error, :running}

      answer(task_pid, :test_success)
      assert_receive {TestRunner, :finished, ^id, {:ok, _}}
      assert TestRunner.running() == MapSet.new()
    end

    test "start/1 while a Test is queued answers {:error, :running} and queues nothing more" do
      {indexer, task_pid} = start_and_queue()
      id = indexer.id
      assert TestRunner.start(id) == {:error, :running}

      answer(task_pid, :test_success)
      assert {:finished, {:ok, _}} = next_event(id)
      assert next_event(id) == :started
      assert_receive {:test_started, queued_pid, ^id}
      assert TestRunner.start(id) == {:error, :running}

      answer(queued_pid, :test_success)
      assert {:finished, {:ok, _}} = next_event(id)
      assert TestRunner.running() == MapSet.new()
    end
  end
end
