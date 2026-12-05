defmodule Cinder.Test.OsProcess do
  @moduledoc """
  Tells whether an OS process a test spawned has stopped running code, for the tests that prove
  a kill reached a process the command forked (`Cinder.BoundedCommandTest`, `Cinder.DiskTest`,
  `Cinder.MutationCheckScriptTest`, `Cinder.Subtitles.Sync.FfsubsyncTest`). `await_record/1` waits for the pid a stub records,
  its own or its child's, for the tests whose bound can kill that stub before it writes it
  (`Cinder.BoundedCommandTest`, `Cinder.DiskTest`, `Cinder.Library.MediaInfo.FfprobeTest`,
  `Cinder.Subtitles.Sync.FfsubsyncTest`). `assert_deadline_kill/4` runs a call again under a
  longer deadline while its stub leaves no record, for the deadline tests of
  `Cinder.Acquisition.Indexer.CardigannSearchTest` and
  `Cinder.Acquisition.Indexer.CardigannGrabTest`.

  A forked child whose parent died is reparented, and the CI job container's PID 1 may never
  reap it. A zombie still answers `kill -0`, so `dead?/1` reads the process state from `/proc`
  instead.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @attempts 50
  @poll_ms 20
  @last_deadline_ms 10_000
  @stub_margin_ms 30_000

  @doc """
  Polls `/proc/<pid>/stat` for up to 1 s, since a `SIGKILL` is not instantaneous from here. Gone,
  zombie (`Z`) or dead (`X`) all count as dead. A process reaped mid-read answers `:esrch`. The
  command name in parentheses may hold spaces, so the state is the first field after the last
  `)`. Flunks on a host without `/proc`, where every pid would read as gone.
  """
  @spec dead?(pos_integer()) :: boolean()
  def dead?(pid), do: dead?(pid, @attempts)

  @doc """
  Reads `path` up to 50 times, 20 ms apart, for the record a stub writes (a pid, its arguments):
  `{:ok, contents}` once the file holds something, `:none` when it never does. With no record
  the wait lasts at least 1 s. An empty file counts as none: the
  shell creates the file before it writes it, and a stub killed in between leaves it empty
  (#1043).

  On a loaded runner a short bound can kill the command before its stub starts, so the stub
  never records (docs/agents/testing.md). A stub the bound left alive records once it
  starts, so a caller that checks the kill on `{:ok, _}` and passes on `:none` still fails a
  missing kill when the stub starts within the wait.
  """
  @spec await_record(Path.t()) :: {:ok, String.t()} | :none
  def await_record(path), do: await_record(path, @attempts)

  @doc """
  Runs a call whose deadline must kill the stub worker it starts, once per deadline in
  `deadlines`, until a stub records its pid, and returns that pid once it reads dead. For the
  deadline tests of `Cinder.Acquisition.Indexer.CardigannSearchTest` and
  `Cinder.Acquisition.Indexer.CardigannGrabTest` (#1845).

  Each attempt gets a stub of its own in `dir` that records its pid in `<stub>.pid`, then
  sleeps at least 30 s past the sum of the deadlines, rounded up to whole seconds. A stub the
  deadline left alive therefore still runs when the run checks it, as long as the run, its 1 s
  waits included, ends within 30 s past that sum: only `elapsed_slack_ms:` bounds an attempt's
  time. `attempt` gets the attempt's deadline and the stub's path; it
  sets both, runs the call and asserts its cut answer. With `elapsed_slack_ms: ms`, an attempt
  that returns at or after its own deadline plus `ms` fails the run.

  A call that fixes its deadline at its start can reach its worker past that deadline: it then
  starts no worker, or the deadline kills the stub before it records, and `await_record/1`
  answers `:none`. The next attempt then runs under the next deadline. The last deadline must
  be at least 10 s, docs/agents/testing.md's headroom for a loaded host. Once an attempt's wait
  reads a record, or the last attempt's wait ends on `:none`, the run looks for every attempt's
  stub twice, and each pid it finds must read dead through `dead?/1`. First it scans
  `/proc/*/cmdline` for processes that hold a stub's path as one whole argument: the parser
  worker's `env`, its limits shell and the stub's own shell each do, until the stub `exec`s its
  sleep. A host without `/proc` fails the run there. Then it reads every pidfile that exists by
  then, one a stub wrote after its own wait included. Neither sees a worker forked but not yet
  running `env`, whose command line is still its parent's, nor a worker started after the
  check. When no attempt's wait read a record, the run fails with a message that names each
  deadline.
  """
  @spec assert_deadline_kill(Path.t(), [pos_integer()], (pos_integer(), Path.t() -> any()), [
          {:elapsed_slack_ms, pos_integer()}
        ]) :: pos_integer()
  def assert_deadline_kill(dir, deadlines, attempt, opts \\ []) do
    last = List.last(deadlines)

    unless is_integer(last) and last >= @last_deadline_ms,
      do: raise(ArgumentError, "the last deadline must be at least 10 s: #{inspect(deadlines)}")

    sleep_s = div(Enum.sum(deadlines) + @stub_margin_ms + 999, 1_000)
    slack = Keyword.get(opts, :elapsed_slack_ms)

    {outcome, stubs} =
      deadlines
      |> Enum.with_index(1)
      |> Enum.reduce_while({:none, []}, fn {deadline_ms, n}, {:none, stubs} ->
        stub = write_stub!(dir, n, sleep_s)
        run_attempt(attempt, n, deadline_ms, stub, slack)
        stubs = [stub | stubs]

        case await_record(stub <> ".pid") do
          {:ok, _} -> {:halt, {:recorded, stubs}}
          :none -> {:cont, {:none, stubs}}
        end
      end)

    stubs = stubs |> Enum.reverse() |> Enum.with_index(1)

    # The scan comes before the pidfile reads. A stub that records and `exec`s its sleep between
    # the two still has its pidfile read. In the other order the pidfile would be absent at the
    # read and the path gone from the stub's command line by the scan.
    for {n, pid} <- stub_holders(stubs),
        not dead?(pid),
        do:
          flunk(
            "attempt #{n}'s stub (pid #{pid}) still runs after its call returned: its " <>
              "command line holds the stub's path"
          )

    recorded = Enum.flat_map(stubs, &record/1)

    for {n, pid} <- recorded,
        not dead?(pid),
        do: flunk("attempt #{n}'s stub (pid #{pid}) still runs after its call returned")

    # On :recorded the last stub is the one whose wait read its record.
    case outcome do
      :recorded ->
        {_n, pid} = List.last(recorded)
        pid

      :none ->
        flunk(
          "no attempt's stub recorded its pid within its wait, under deadlines of " <>
            Enum.map_join(deadlines, ", ", &"#{&1} ms")
        )
    end
  end

  @doc false
  # Lists `{n, pid}` for each process under `proc` whose command line holds the stub of attempt
  # `n` as one whole argument, reading each command line with `read`. Only this function's own
  # tests pass a `proc` other than `/proc` or a `read` other than `File.read/1`.
  @spec stub_holders(
          [{Path.t(), pos_integer()}],
          Path.t(),
          (Path.t() -> {:ok, binary()} | {:error, File.posix()})
        ) :: [{pos_integer(), pos_integer()}]
  def stub_holders(stubs, proc \\ "/proc", read \\ &File.read/1) do
    attempts = Map.new(stubs)

    entries =
      case File.ls(proc) do
        {:ok, entries} ->
          entries

        {:error, reason} ->
          flunk("OsProcess.assert_deadline_kill/4 cannot list #{proc}: #{reason}")
      end

    for entry <- entries,
        {pid, ""} <- [Integer.parse(entry)],
        arg <- cmdline(read, Path.join([proc, entry, "cmdline"])),
        {:ok, n} <- [Map.fetch(attempts, arg)],
        do: {n, pid}
  end

  # The arguments are NUL-terminated. A process gone since the listing answers `:enoent`, or
  # `:esrch` once reaped mid-read.
  defp cmdline(read, path) do
    case read.(path) do
      {:ok, contents} -> String.split(contents, <<0>>, trim: true)
      {:error, reason} when reason in [:enoent, :esrch] -> []
    end
  end

  defp run_attempt(attempt, n, deadline_ms, stub, slack) do
    started = System.monotonic_time(:millisecond)
    attempt.(deadline_ms, stub)
    elapsed = System.monotonic_time(:millisecond) - started

    if slack && elapsed >= deadline_ms + slack,
      do:
        flunk(
          "attempt #{n} returned after #{elapsed} ms, past #{deadline_ms + slack} ms " <>
            "(its #{deadline_ms} ms deadline plus #{slack} ms)"
        )
  end

  # `$0` is the path the stub was started by, so no path is quoted into the script: an ExUnit
  # `tmp_dir` holds the test's name, quotes included.
  defp write_stub!(dir, n, sleep_s) do
    stub = Path.join(dir, "erl-#{n}")

    File.write!(
      stub,
      ~s|#!/bin/sh\necho $$ > "$0.pid.tmp" && mv "$0.pid.tmp" "$0.pid"\nexec sleep #{sleep_s}\n|
    )

    File.chmod!(stub, 0o755)
    stub
  end

  # The stub writes its record whole, through `mv`, so a pidfile that exists holds a pid.
  defp record({stub, n}) do
    case File.read(stub <> ".pid") do
      {:ok, contents} -> [{n, contents |> String.trim() |> String.to_integer()}]
      {:error, :enoent} -> []
    end
  end

  defp await_record(_path, 0), do: :none

  defp await_record(path, attempts) do
    case File.read(path) do
      {:ok, contents} when contents != "" ->
        {:ok, contents}

      missing when missing in [{:ok, ""}, {:error, :enoent}] ->
        Process.sleep(@poll_ms)
        await_record(path, attempts - 1)
    end
  end

  defp dead?(_pid, 0), do: false

  defp dead?(pid, attempts) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        state =
          stat |> String.split(")") |> List.last() |> String.trim_leading() |> String.first()

        if state in ["Z", "X"] do
          true
        else
          Process.sleep(@poll_ms)
          dead?(pid, attempts - 1)
        end

      {:error, reason} when reason in [:enoent, :esrch] ->
        File.dir?("/proc/self") or flunk("OsProcess.dead?/1 reads /proc, which this host lacks")
    end
  end
end
