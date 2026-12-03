defmodule Cinder.Acquisition.IndexerSource.Native.TestRunner do
  @moduledoc """
  Runs the per-indexer Test (`Cinder.Acquisition.IndexerSource.Native.test_indexer/1`) outside
  the page that asks for it (#1660, #1625 point 11), so closing the tab does not cancel it. The
  indexers table in `/settings` and `/setup` (#1663) starts it from its Test button and from a
  save in its Add and Edit dialogs (#1661), and `Cinder.Indexers.ProwlarrImport.commit/3` (#1673)
  starts it for each enabled indexer it created, through `start/1`. The dialog save asks through
  `start_or_queue/1` instead (#1807), which queues one Test while a Test of that indexer runs.

  This process holds the pending mark: each Test runs in a child of
  `Cinder.Acquisition.IndexerSource.Native.TestRunner.TaskSupervisor`, unlinked and monitored,
  under the search processes' heap cap (`Native.max_heap_size/0`, #1678),
  and the mark of its indexer stays until the task answers or exits, a raise or a kill included.
  `start/1` while the mark is held starts nothing. `start_or_queue/1` while it is held marks one
  queued Test for that indexer, at most one, which starts with no options once the running Test
  answers or exits. Should this process itself die, its marks and its queue go with it. Its
  restart ends every task its supervisor still holds, so no Test runs without a mark, then
  broadcasts `:reset`; an ended task sends no finish.

  Each start and each end is broadcast on `topic/0` of `Cinder.PubSub`:

  - `{#{inspect(__MODULE__)}, :started, id}`;
  - `{#{inspect(__MODULE__)}, :finished, id, result}`, sent once the mark has cleared, where
    `result` is `Native.test_indexer/1`'s answer, or `{:error, :crashed}` for a task that exited.
    When a Test of that indexer was queued, the runner starts it and broadcasts its `:started`
    right after this finish, in the same step, so `running/0` asked on the finish holds the id;
  - `{#{inspect(__MODULE__)}, :reset}` when the runner starts, holding no mark.

  `Native.test_indexer/1` drops the answer of a Test whose indexer was edited
  (`config_version`) or deleted while it ran; the finish is still broadcast.
  """
  use GenServer

  alias Cinder.Acquisition.IndexerSource.Native

  @topic "native_indexer_tests"

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Starts the Test of the configured indexer `id`, with `opts` as `Native.test_indexer/2` takes
  them (a captcha answer, #1681): `:ok`, or `{:error, :running}` when a Test of that indexer
  still runs, which starts nothing.
  """
  @spec start(pos_integer(), keyword()) :: :ok | {:error, :running}
  def start(id, opts \\ []) when is_integer(id) and is_list(opts),
    do: GenServer.call(__MODULE__, {:start, id, opts})

  @doc """
  Starts the Test of the configured indexer `id` as `start/1` does and answers `:ok`. While a
  Test of that indexer runs, it answers `:queued` and marks one Test to start once that Test
  ends; a mark already there stays the one.
  """
  @spec start_or_queue(pos_integer()) :: :ok | :queued
  def start_or_queue(id) when is_integer(id),
    do: GenServer.call(__MODULE__, {:start_or_queue, id})

  @doc "The ids of the configured indexers whose Test runs now."
  @spec running() :: MapSet.t(pos_integer())
  def running, do: GenServer.call(__MODULE__, :running)

  @doc "The `Cinder.PubSub` topic of the start and finish messages."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Subscribes the calling process to `topic/0`."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Cinder.PubSub, @topic)

  @impl true
  def init(_opts) do
    for pid <- Task.Supervisor.children(__MODULE__.TaskSupervisor),
        do: Task.Supervisor.terminate_child(__MODULE__.TaskSupervisor, pid)

    broadcast({__MODULE__, :reset})
    {:ok, %{tasks: %{}, queued: MapSet.new()}}
  end

  # `tasks` maps each running task's monitor ref to its indexer id; `queued` holds the ids of
  # the running Tests that have one more Test to start once they end.
  @impl true
  def handle_call({:start, id, opts}, _from, state) do
    if running?(state, id),
      do: {:reply, {:error, :running}, state},
      else: {:reply, :ok, run(state, id, opts)}
  end

  def handle_call({:start_or_queue, id}, _from, state) do
    if running?(state, id),
      do: {:reply, :queued, %{state | queued: MapSet.put(state.queued, id)}},
      else: {:reply, :ok, run(state, id, [])}
  end

  def handle_call(:running, _from, state),
    do: {:reply, MapSet.new(Map.values(state.tasks)), state}

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.tasks, ref),
      do: {:noreply, finish(state, ref, {:error, :crashed})}

  def handle_info(_message, state), do: {:noreply, state}

  defp running?(state, id), do: id in Map.values(state.tasks)

  defp run(state, id, opts) do
    task = Task.Supervisor.async_nolink(__MODULE__.TaskSupervisor, fn -> test(id, opts) end)
    broadcast({__MODULE__, :started, id})
    %{state | tasks: Map.put(state.tasks, task.ref, id)}
  end

  # The Test parses its answer in this task, a Cardigann JSON or XML page included (#1678), so it
  # runs under the search processes' heap cap: a kill reads as `{:error, :crashed}`.
  defp test(id, opts) do
    Process.flag(:max_heap_size, Native.max_heap_size())
    Native.test_indexer(id, opts)
  end

  # The mark clears before the finish goes out, so a subscriber that asks `running/0` on the
  # finish no longer finds the id, unless a Test of it was queued: that one starts before this
  # step ends, so the subscriber finds the id again, now the queued Test's mark.
  defp finish(state, ref, result) do
    {id, tasks} = Map.pop!(state.tasks, ref)
    broadcast({__MODULE__, :finished, id, result})
    state = %{state | tasks: tasks}

    if id in state.queued,
      do: run(%{state | queued: MapSet.delete(state.queued, id)}, id, []),
      else: state
  end

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Cinder.PubSub, @topic, message)
end
