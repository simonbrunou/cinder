defmodule Cinder.Test.HeldPool do
  @moduledoc """
  A second `Cinder.Repo` whose only connection another process holds (#1760).

  `start!/0` starts the repo on a new database file, with one connection and short queue limits
  on `DBConnection.ConnectionPool`, and a process that checks that connection out and keeps it.
  A process that then calls `Cinder.Repo.put_dynamic_repo/1` with the returned name queues each
  checkout behind that one, and the pool drops it once it has waited past its queue limits.
  A raising Ecto call, such as `Repo.one/2`, then raises
  `DBConnection.ConnectionError` with reason `:queue_timeout`, as prod's pool raises it for a
  checkout that queued past its limits. No query runs on that database file, so it needs no
  migration.

  `put_dynamic_repo/1` sets the repo for the calling process only, so each process that should
  meet the drop calls it itself, and switches back to `Cinder.Repo` before its next sandbox call.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  alias Cinder.MigrationRepoHelpers

  # The suite's 30 s queue limits (`config/test.exs`) would hold each queued call that long.
  @queue_limits [queue_target: 50, queue_interval: 100]

  @doc """
  Starts the held pool under the test supervisor and answers the name to pass to
  `Cinder.Repo.put_dynamic_repo/1`. The pool stops, and its database file goes, with the test.
  """
  @spec start!() :: atom()
  def start! do
    unique = System.unique_integer([:positive])
    name = :"cinder_held_pool_#{unique}"
    # The OS pid keeps the folder apart from those of the other `mix test` partitions, whose
    # VMs can hand out the same `unique`; `mkdir!` fails on a folder that exists.
    dir = Path.join(System.tmp_dir!(), "cinder_held_pool_#{System.pid()}_#{unique}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    :ok =
      MigrationRepoHelpers.start_repo!(
        Cinder.Repo,
        [
          name: name,
          pool: DBConnection.ConnectionPool,
          database: Path.join(dir, "held.db")
        ] ++ @queue_limits
      )

    hold(name)
    name
  end

  @doc """
  A clock for `config :cinder, Cinder.Acquisition.IndexerSource.Native` that answers `now`. When
  the process that reads it has a `:hold_repo` message in its mailbox, the read first takes that
  message and switches the process to `held`, so a test can switch the one process it sends
  `:hold_repo` to at that process's next clock read.
  """
  @spec switching_clock(atom(), DateTime.t()) :: (-> DateTime.t())
  def switching_clock(held, now) do
    fn ->
      receive do
        :hold_repo -> Cinder.Repo.put_dynamic_repo(held)
      after
        0 -> :ok
      end

      now
    end
  end

  # A process that checks the pool's one connection out and keeps it until the test ends.
  defp hold(name) do
    test = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           Cinder.Repo.put_dynamic_repo(name)

           Cinder.Repo.checkout(fn ->
             send(test, {:held_pool, self()})

             receive do
               :release -> :ok
             end
           end)
         end},
        id: {__MODULE__, name}
      )

    receive do
      {:held_pool, ^holder} -> :ok
    after
      5_000 -> raise "#{inspect(name)} did not hand its connection to the holder"
    end
  end
end
