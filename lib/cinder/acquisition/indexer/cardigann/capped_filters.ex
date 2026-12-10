defmodule Cinder.Acquisition.Indexer.Cardigann.CappedFilters do
  @moduledoc """
  A grab's filter chains (#1878): `Cinder.Acquisition.Indexer.Cardigann.Filters.apply/5`, run
  in a process of its own under the search processes' heap cap
  (`Cinder.Acquisition.IndexerSource.Native.max_heap_size/0`) when the chain holds a
  `jsonjoinarray` step. `Cinder.Acquisition.Indexer.Cardigann.Grab` runs its `infohash` and
  `download.selectors` chains here, and the selector chains of the login a grab runs
  (`Cinder.Acquisition.Indexer.Cardigann.Login`).

  A grab runs in its caller's process, which has no heap cap: a LiveView, `UpgradeHunter`, a
  poller. `jsonjoinarray` decodes its input into terms
  (`Cinder.Acquisition.Indexer.Cardigann.JsonPath.decode/1`). On the 2 MiB bodies of
  `JsonPath`'s "Memory", the largest details page a grab reads (`Fetch.max_bytes/0`), that
  decode peaked at 15.1 to 81.2 MiB of heap and binaries. It runs in the capped process, so
  the caller never holds the decoded tree.

  - A chain with no `jsonjoinarray` step runs in the caller, as before.
  - A chain the cap kills answers `{:error, :filter_output_cap}`, the answer of a
    `jsonjoinarray` past the chain's byte budget, and the caller lives on.
  - A raise, a throw or an exit inside the chain reaches the caller as the same raise, throw or
    exit, with its stacktrace. The process catches it and sends it back, and the caller raises
    it again, so the caller's own handling sees what it saw before, and the capped process
    logs no crash report of its own.
  - The process ends with its caller: a watcher under the same supervisor monitors both and
    kills it once the caller is gone.

  A search, the per-indexer Test and the captcha load run in a process under the same cap
  already and call `Filters.apply/5` directly: the cap kills the whole search there, as before.
  """

  alias Cinder.Acquisition.Indexer.Cardigann.Filters
  alias Cinder.Acquisition.IndexerSource.Native

  @doc """
  `Filters.apply/5` on the same arguments, in a capped process when `filters` holds a
  `jsonjoinarray` step; see the moduledoc.
  """
  @spec apply(String.t(), [Filters.filter()], map(), DateTime.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def apply(input, filters, variables, now, opts \\ []) do
    chain = fn -> Filters.apply(input, filters, variables, now, opts) end
    if decodes_json?(filters), do: capped(chain), else: chain.()
  end

  defp capped(chain) do
    case run(chain) do
      {:ok, answer} -> answer
      :killed -> {:error, :filter_output_cap}
    end
  end

  defp decodes_json?(filters) when is_list(filters),
    do: Enum.any?(filters, &match?(%{name: "jsonjoinarray"}, &1))

  defp decodes_json?(_filters), do: false

  @doc """
  Runs `fun` in a process under `Native.max_heap_size/0`, and answers `{:ok, value}` with what
  it returned, or `:killed` when the process was killed, the cap's kill among them. A raise, a
  throw or an exit in `fun` is raised, thrown or exited again in the caller.
  """
  @spec run((-> term())) :: {:ok, term()} | :killed
  def run(fun) when is_function(fun, 0) do
    caller = self()

    task =
      Task.Supervisor.async_nolink(Native.TaskSupervisor, fn ->
        Process.flag(:max_heap_size, Native.max_heap_size())
        watch(caller)

        try do
          {:returned, fun.()}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    case Task.yield(task, :infinity) do
      {:ok, {:returned, value}} -> {:ok, value}
      {:ok, {:raised, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
      {:exit, :killed} -> :killed
      {:exit, reason} -> exit(reason)
    end
  end

  # The capped process ends with the process that called `run/1`, as
  # `Cinder.HTTPPolicy`'s request task does: a watcher monitors both, kills the capped process
  # once the caller is gone, and ends with the capped process.
  defp watch(caller) do
    capped = self()

    {:ok, _watcher} =
      Task.Supervisor.start_child(Native.TaskSupervisor, fn ->
        caller_ref = Process.monitor(caller)
        capped_ref = Process.monitor(capped)

        receive do
          {:DOWN, ^caller_ref, :process, _pid, _reason} -> Process.exit(capped, :kill)
          {:DOWN, ^capped_ref, :process, _pid, _reason} -> :ok
        end
      end)

    :ok
  end
end
