defmodule Cinder.Test.WorkerPorts do
  @moduledoc """
  Counts the `Cinder.Indexers.ParserWorker` workers a test's calls start, for the login check's
  tests (#1769) in `Cinder.Download.Client.DownloadCheckLoginWorkerTest` and
  `Cinder.Acquisition.Indexer.CardigannGrabTest`. Each worker runs in a port on `env`
  (`ParserWorker.command_args/1`), and a port trace reports the port as it opens, before the
  worker's deadline can kill it. A worker killed before its stub `erl` ran still counts, where a
  file the stub writes would be missing.

  The trace reports every new port of the node to the test process, so a module that uses it is
  not async.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Reports each port opened from now on to the calling test process, until the test ends."
  @spec trace!() :: :ok
  def trace! do
    :erlang.trace(:new_ports, true, [:ports, {:tracer, self()}])
    on_exit(fn -> :erlang.trace(:new_ports, false, [:ports]) end)
    :ok
  end

  @doc "How many ports on `env` opened since `trace!/0` or the last call, without waiting."
  @spec started() :: non_neg_integer()
  def started, do: started(0)

  defp started(count) do
    receive do
      {:trace, _port, :open, _pid, command} ->
        started(if Path.basename(to_string(command)) == "env", do: count + 1, else: count)
    after
      0 -> count
    end
  end
end
