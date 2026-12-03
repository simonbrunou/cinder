defmodule Cinder.TestPartitions.HostLock do
  @moduledoc """
  The host-wide lock a partitioned `mix test` holds while its partitions run, so full suites
  from several checkouts on one host run one at a time (#1986). A run that cannot take the
  lock, or stops waiting for it, runs beside the holder.

  The lock is a `flock(2)` lock on a file, taken through util-linux `flock -n`, which a port of
  the run starts. That `flock` runs `sh`, which writes the run's working directory, its
  checkout, into the lock file, prints `locked`, then reads one line of its stdin, the port's
  pipe, and empties the file before it exits. `release/1` writes that line and waits for the
  exit status, so the lock is free when `release/1` returns. When the run's VM dies, SIGKILL
  included, its end of the pipe closes, `sh` reads end of file, empties the file and exits, and
  the kernel frees the lock with `flock`'s exit. Only the process that holds the lock writes the
  file.

  The default path is `~/.cache/cinder/mix-test.lock`, one per user, whatever the checkout,
  build folder or `TMPDIR`. Mix itself does not start without a home directory. A waiter names
  the checkout the file holds when it first finds the lock held. Between a new holder's lock and
  its write, the file holds no checkout, or the checkout of a holder whose `sh` was killed. A
  write that cannot open the file leaves it as it was; one that fails after the open, on a full
  disk for one, leaves it empty.

  A `flock` that never answers, as on a hung file system, holds the run with it: the wait bound
  counts only tries that answer.
  """

  @wait_ms 60 * 60 * 1_000
  @poll_ms 1_000

  # `$0` is the lock file and `$1` the checkout. `flock` holds the lock while this runs.
  @holder ~S(printf %s "$1" > "$0"; echo locked; read -r _; : > "$0")

  @enforce_keys [:path, :wait_ms, :poll_ms, :flock]
  defstruct [:path, :wait_ms, :poll_ms, :flock]

  @typedoc "The lock's settings, from `settings/1`."
  @type t :: %__MODULE__{
          path: Path.t(),
          wait_ms: non_neg_integer(),
          poll_ms: pos_integer(),
          flock: Path.t() | nil
        }

  @typedoc "What `acquire/1` took: the port of the `flock` process that holds the lock, or nothing."
  @type held :: port() | :unlocked

  @doc """
  The lock's settings for `opts`, with these defaults:

    * `:path` - `~/.cache/cinder/mix-test.lock`.
    * `:wait_ms` - 60 minutes. A waiting run sleeps no further than that time after its first
      try, and when the try then still finds the lock held, it starts without it.
    * `:poll_ms` - how long a waiting run sleeps between two tries: 1 s.
    * `:flock` - the `flock` executable, the one on `PATH`.
  """
  @spec settings(keyword()) :: t()
  def settings(opts) do
    %__MODULE__{
      path:
        Keyword.get_lazy(opts, :path, fn ->
          Path.join([System.user_home!(), ".cache", "cinder", "mix-test.lock"])
        end),
      wait_ms: Keyword.get(opts, :wait_ms, @wait_ms),
      poll_ms: Keyword.get(opts, :poll_ms, @poll_ms),
      flock: Keyword.get_lazy(opts, :flock, fn -> System.find_executable("flock") end)
    }
  end

  @doc """
  Runs `fun` while holding the lock `opts` describe (`settings/1`) and returns what it returns.
  It releases the lock after `fun` returns or raises.
  """
  @spec with_lock(keyword(), (-> result)) :: result when result: term()
  def with_lock(opts, fun) do
    held = acquire(opts)

    try do
      fun.()
    after
      release(held)
    end
  end

  @doc """
  Takes the lock, waiting while another process holds it, and prints one line saying how it
  ended:

    * the run took the lock;
    * the run waited `:wait_ms` and goes on without it;
    * the run goes on without it, since it cannot create the lock file's folder, finds no
      `flock`, cannot start it, or `flock` exits other than on a held lock (it cannot open or
      create the file, for one). The line gives the reason and `flock`'s output.

  A run that finds the lock held first prints one line naming the holder's checkout, when the
  lock file names one, then tries again every `:poll_ms`. The calling process owns the port, so
  only it can `release/1` what this returns.
  """
  @spec acquire(keyword()) :: held()
  def acquire(opts) do
    lock = settings(opts)
    deadline = System.monotonic_time(:millisecond) + lock.wait_ms

    case prepare(lock) do
      :ok -> wait(lock, deadline, false)
      {:error, reason} -> cannot(lock, reason)
    end
  end

  @doc """
  Frees what `acquire/1` took, from the process that called it: it ends the `flock` process,
  whose `sh` empties the lock file first, and returns once that process has exited, with no
  message of the port left in the mailbox.
  """
  @spec release(held()) :: :ok
  def release(:unlocked), do: :ok

  def release(port) do
    try do
      Port.command(port, "\n")
    rescue
      # The port already closed: its exit status is in the mailbox.
      ArgumentError -> :ok
    end

    await_exit(port)
  end

  # `sh` reads one line and exits, so the exit status follows the newline release/1 wrote.
  defp await_exit(port) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {^port, {:data, _}} -> await_exit(port)
    end
  end

  defp prepare(%__MODULE__{flock: nil}), do: {:error, "no flock on PATH"}

  # `flock` creates the file itself, and says so when it cannot open or create it.
  defp prepare(lock) do
    case File.mkdir_p(Path.dirname(lock.path)) do
      :ok -> :ok
      {:error, reason} -> {:error, to_string(:file.format_error(reason))}
    end
  end

  defp wait(lock, deadline, waited?) do
    case try_lock(lock) do
      {:ok, port} ->
        info("mix test: took the host-wide lock #{lock.path}")
        port

      :busy ->
        if not waited?, do: info(waiting_line(lock.path))
        left = deadline - System.monotonic_time(:millisecond)

        if left <= 0 do
          info(
            "mix test: stopped waiting for the host-wide lock #{lock.path} after " <>
              "#{lock.wait_ms} ms; starting the partitions without it"
          )

          :unlocked
        else
          Process.sleep(min(lock.poll_ms, left))
          wait(lock, deadline, true)
        end

      {:error, reason} ->
        cannot(lock, reason)
    end
  end

  # `flock -n` exits 75 (`-E`) at once when another process holds the lock. Once it took the
  # lock, its `sh` prints `locked` and holds it until `release/1` or this VM's death.
  defp try_lock(lock) do
    port =
      Port.open({:spawn_executable, lock.flock}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        line: 1024,
        args: ["-n", "-E", "75", lock.path, "sh", "-c", @holder, lock.path, File.cwd!()]
      ])

    await_lock(port, [])
  rescue
    error in ErlangError -> {:error, "cannot start #{lock.flock}: #{inspect(error.original)}"}
  end

  defp await_lock(port, lines) do
    receive do
      {^port, {:data, {:eol, "locked"}}} ->
        {:ok, port}

      {^port, {:data, {_, line}}} ->
        await_lock(port, [line | lines])

      {^port, {:exit_status, 75}} ->
        :busy

      {^port, {:exit_status, status}} ->
        output = lines |> Enum.reverse() |> Enum.join(" ")
        {:error, String.trim("flock exited #{status} #{output}")}
    end
  end

  defp waiting_line(path) do
    case File.read(path) do
      {:ok, checkout} when checkout != "" ->
        "mix test: waiting for the full run of #{checkout}, which holds the host-wide lock #{path}"

      _ ->
        "mix test: waiting for another full run, which holds the host-wide lock #{path}"
    end
  end

  defp cannot(lock, reason) do
    info("mix test: cannot take the host-wide lock #{lock.path} (#{reason}); running without it")
    :unlocked
  end

  defp info(line), do: Mix.shell().info(line)
end
