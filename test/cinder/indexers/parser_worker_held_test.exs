defmodule Cinder.Indexers.ParserWorkerHeldTest do
  # The bounds of a held worker (`ParserWorker.open/3`, #1903) across its rounds. Each stub in
  # place of `erl` records its pid, reads each framed input the holder writes and answers it
  # from a file, then runs what the test gives it. `:parser_worker_erl` is global, so the module
  # is not async.
  use ExUnit.Case, async: false

  alias Cinder.ConfigCase
  alias Cinder.Indexers.ParserWorker
  alias Cinder.Test.OsProcess

  @moduletag :tmp_dir

  @plan %{rows: "td", fields: [%{name: "t", selector: nil, attribute: nil, remove: [], case: []}]}
  @round %{
    fields: [%{name: "u", selector: "b", attribute: nil, remove: [], case: []}],
    lenient: true
  }

  # `frame` reads one input: a 4-byte big-endian length, then that many bytes. At the end of the
  # input it reads nothing and fails.
  @read_frame ~S"""
  frame() {
    n=$(dd bs=1 count=4 2>/dev/null | od -An -tu1 | awk 'NF == 4 { print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }')
    [ -n "$n" ] && dd bs=1 count="$n" of=/dev/null 2>/dev/null
  }
  """

  defp framed(answer), do: <<byte_size(answer)::32, answer::binary>>

  # One row of one field whose text is `text`.
  defp row(text), do: <<?R, 1::32, 1::32, 1, byte_size(text)::32, text::binary>>

  # A stub that answers the first input with `first`, each later one with the next of `later`
  # (bytes written as they are), then runs `rest`.
  defp stub!(tmp, first, later, rest) do
    path = Path.join(tmp, "erl-#{System.unique_integer([:positive])}")
    answers = [framed(first) | later]

    steps =
      answers
      |> Enum.with_index(1)
      |> Enum.map(fn {answer, i} ->
        File.write!("#{path}.a#{i}", answer)
        ~s|frame\ncat "$0.a#{i}" >&3\n|
      end)

    File.write!(
      path,
      ["#!/bin/sh\n", @read_frame, ~s|echo $$ >> "$0.pids"\n|, steps, rest, "\n"]
    )

    File.chmod!(path, 0o755)
    ConfigCase.put_env(:parser_worker_erl, path)
    path
  end

  defp pids(stub) do
    stub
    |> Kernel.<>(".pids")
    |> File.read!()
    |> String.split()
    |> Enum.map(&String.to_integer/1)
  end

  defp open(opts \\ []),
    do: ParserWorker.open("<td>x</td>", @plan, Keyword.merge([deadline_ms: 20_000], opts))

  # Opens, runs one round and closes in a task that traps exits or not, and answers the round's
  # result with what is left in the task's mailbox.
  defp round_in_caller(trap?, opts) do
    task =
      Task.async(fn ->
        Process.flag(:trap_exit, trap?)
        {:ok, held, [[{"t", "x"}]]} = open(opts)
        result = ParserWorker.query(held, @round)
        :ok = ParserWorker.close(held)
        {result, Process.info(self(), :messages)}
      end)

    Task.await(task, 60_000)
  end

  test "on each way out of a round, the worker is gone and the caller's mailbox is empty", %{
    tmp_dir: tmp
  } do
    hog = ~S|exec awk 'BEGIN { s = "x"; for (i = 0; i < 27; i++) s = s s; system("sleep 30") }'|

    cases = [
      {"answers", [framed(row("y"))], "exec sleep 30", [], {:ok, [[{"u", "y"}]]}},
      {"crashes", [], "frame\nexit 3", [], {:error, :crash}},
      # Only the header of an answer past the cap, so only the header's size can end it.
      {"answers past the cap", [<<1_000_000::32>>], "exec sleep 30", [max_output_bytes: 100],
       {:error, :output_too_large}},
      {"grows past the memory cap", [], hog, [max_memory_bytes: 50_000_000], {:error, :memory}},
      {"hangs past the page budget", [], "frame\nexec sleep 30", [deadline_ms: 3_000],
       {:error, :timeout}}
    ]

    for {name, later, rest, opts, expected} <- cases, trap? <- [false, true] do
      stub = stub!(tmp, row("x"), later, rest)
      label = "#{name}, trapping exits: #{trap?}"

      assert round_in_caller(trap?, opts) == {expected, {:messages, []}}, label
      assert [pid] = pids(stub), label
      assert OsProcess.dead?(pid), label
    end
  end

  test "a worker left idle past the page budget is killed then, before any later round", %{
    tmp_dir: tmp
  } do
    stub = stub!(tmp, row("x"), [], "exec sleep 30")
    started = System.monotonic_time(:millisecond)
    assert {:ok, held, _rows} = open(deadline_ms: 3_000)
    [pid] = pids(stub)

    Process.sleep(max(started + 3_300 - System.monotonic_time(:millisecond), 0))
    assert OsProcess.dead?(pid)
    assert ParserWorker.query(held, @round) == {:error, :timeout}
    assert ParserWorker.close(held) == :ok
    assert ParserWorker.query(held, @round) == {:error, :crash}
  end

  test "each answer gets the whole output cap", %{tmp_dir: tmp} do
    text = String.duplicate("y", 60)
    stub!(tmp, row(text), [framed(row(text))], "exec sleep 30")

    assert {:ok, held, [[{"t", ^text}]]} = open(max_output_bytes: 100)
    assert ParserWorker.query(held, @round) == {:ok, [[{"u", text}]]}
    assert ParserWorker.close(held) == :ok
  end

  test "the worker is gone at once when the process that opened it exits between rounds", %{
    tmp_dir: tmp
  } do
    stub = stub!(tmp, row("x"), [], "exec sleep 30")
    test = self()

    caller =
      spawn(fn ->
        {:ok, _held, _rows} = open()
        send(test, :opened)
        Process.sleep(:infinity)
      end)

    assert_receive :opened, 20_000
    [pid] = pids(stub)
    Process.exit(caller, :kill)
    assert OsProcess.dead?(pid)
  end

  test "the real worker halts on the end of its input after it answered", %{tmp_dir: tmp} do
    erl = Path.join(tmp, "erl")
    File.write!(erl, ~s|#!/bin/sh\necho $$ >> "$0.pids"\nexec #{ParserWorker.erl_path()} "$@"\n|)
    File.chmod!(erl, 0o755)
    ConfigCase.put_env(:parser_worker_erl, erl)

    page = "<table><tr><td>x</td></tr></table>"
    assert {:ok, held, [[{"t", "x"}]]} = ParserWorker.open(page, @plan, deadline_ms: 20_000)
    [pid] = pids(erl)

    # The holder's death closes the worker's input and kills nothing, so only the worker's own
    # read of the end of its input ends it within the 1 s `dead?/1` waits, 20 s before its halt.
    Process.exit(held.owner, :kill)
    assert OsProcess.dead?(pid)
    assert ParserWorker.close(held) == :ok
  end
end
