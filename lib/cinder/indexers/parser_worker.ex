defmodule Cinder.Indexers.ParserWorker do
  @moduledoc ~S"""
  Runs CSS selectors on one HTML document with `lazy_html` in a separate OS process (#1665, part
  of #1610; threat model "CSS selectors and `lazy_html`" on #1615). lexbor, the C library under
  `lazy_html`, ends its VM with a segmentation fault on some selectors, so the VM that runs Cinder
  never calls `LazyHTML`: this module is the only one under `lib/` that names it
  (`test/code_health/lazy_html_caller_test.exs`), and only its `child/0` calls it, in the worker.

  One worker per HTML document: `run/3` sends the page and an extraction plan, reads the field
  values, and the worker exits. `open/3` does the same but keeps the worker and the parsed page
  for `query/2` rounds until `close/1` ("Held workers" below). `check_selectors/2` runs a
  definition copy's selectors on a small fixed document in one throwaway worker. A worker serves
  one HTML document, that page's `.Result` rounds included, and is never reused for another
  document or shared between indexers.

  ## The worker

  It starts from the running system's own ERTS, `erl_path/0`:
  `<:code.root_dir()>/erts-<:erlang.system_info(:version)>/bin/erl`, which a Mix release and an
  OTP install both hold, never from `mix` or `elixir`. Its boot file is the OTP install's
  `bin/no_dot_erlang` when the root holds one, and otherwise the release's `start_clean`, beside
  the boot file the running release started from, which loads every application of the release
  and starts only `kernel` and `stdlib`. A VM with neither, such as one started with no `-boot`
  from a root without `bin/no_dot_erlang`, still names `bin/no_dot_erlang`; that worker stops
  during boot, and every call that starts a worker answers `:crash`. The worker then keeps on its
  code path only `kernel`, `stdlib`, `elixir`, `lazy_html` and `cinder`, starts no Cinder
  application and reads no config file: `-config` is never passed. It runs under `env -i` with
  only `PATH` and `ERL_CRASH_DUMP_BYTES=0` set, so no secret reaches its environment or
  arguments. Another process of the same OS user can still read the calling VM's environment from
  `/proc`, so the worker isolates crashes, not secrets (#1715).

  `erl_path/0`'s answer, the boot file arguments and the `-pa` paths are kept in
  `:persistent_term` under `{Cinder.Indexers.ParserWorker, :system_paths}`. An `erl_path/0` or
  `command_args/1` call that finds none kept there computes them, asking the code server for the
  root and the library directories, and keeps them: the VM's first call, and each call that starts
  before the first one has kept them. Every other call sends the code server no message. The code
  server answers one call at a time, and tests that timed out while starting a worker on a loaded
  host were waiting in a code server call (#2104).

  The page and the plan go in on its stdin as one Erlang external term behind a 4-byte length.
  The answer comes back on file descriptor 3, which the shell that starts `erl` points at the
  pipe the caller reads, while it points the worker's stdout at `/dev/null`. The VM prints to its
  stdout on its own: in the release image, every start prints an `=ESOCK WARNING MSG` about a
  missing `libsctp.so.1` there, ahead of any answer. The answer uses the same framing as the
  input, but a flat binary format of this module's own: an external term decoded with `[:safe]`
  can still grow far past its byte size (a list of small integers takes 16 bytes per input byte).
  `run/3` and `check_selectors/2` read that format in linear time and refuse anything else as
  `:crash`.

  ## Bounds

  - the caller's deadline (`run/3`'s `:deadline_ms`, `check_deadline_ms/0` for a check), at which
    `Cinder.BoundedCommand` kills the worker's process group: `:timeout`;
  - `max_output_bytes/0` bytes of answer: `:output_too_large`;
  - `max_memory_bytes/0` of resident memory, read every `memory_poll_ms/0` from
    `/proc/<os pid>/status` (`VmRSS`, in kB, so no page size is assumed; the issue names `statm`,
    which counts the same pages): `:memory`. A spike between two reads goes unseen, so the worker
    also runs under `ulimit -v` of `address_space_kib/0`: the BEAM needs about 2 GiB of address
    space to start (#1665's runs), which rules out a tighter limit;
  - `ulimit -t` of the deadline in whole seconds plus 2, so a worker whose caller died spins
    for at most that much CPU time. The worker also halts on its own one second after the
    deadline once it has read its input;
  - `ulimit -c 0`, so a crash leaves no core file.

  A worker that exits on a signal or non-zero, closes its stdin before reading it all, or answers
  something this module cannot read is `:crash`; the calling VM goes on.

  ## Held workers

  A page whose `.Result` selectors take later rounds (#1903, `Cardigann.Rows`) opens its worker
  with `open/3`. The page text goes in once, with the first plan; each `query/2` sends only its
  fields, and the worker answers them for the rows the first plan read, in that order, after
  the `rows.after` merge. A round whose selectors carry `:contains()` needles, or whose `remove`
  needs element numbers the page lacks, rebuilds the held document from its tree with
  `LazyHTML.from_tree/1`, which parses no HTML text, and finds the rows again: with the first
  plan's rows query, or after a `rows.after` merge with the attribute the merge gave each row.
  Each round's markers carry a tag of their own.

  A holder process, which `open/3` spawns, owns the worker's port, so the caller's mailbox gets
  no port message and the caller never traps exits. Across the page it keeps the bounds above,
  checked against the clock before every `receive`, between rounds too: at the `:deadline_ms`
  of `open/3` it kills the worker's process group (`:timeout`), it reads the resident memory
  every `memory_poll_ms/0`, and each answer gets the whole output cap, a frame header past it
  ending the worker at once. `ulimit -t` and the worker's own halt come from that one budget. The
  holder kills the worker on the first failure, which `open/3` or `query/2` answers once
  `close/1` has run; on `close/1`, which returns once the holder is gone; and when the process
  that called `open/3` exits. A `query/2` after `close/1` reads `:crash`. The worker itself halts
  when it reads the end of its input, which it reads between rounds, and which the holder's own
  exit also brings.

  ## The plan

  `%{rows: selector, fields: [field]}`, with optional `after`, `dateheader` and `lenient` keys
  (#1679, see `run/3`), each field `%{name:, selector:, attribute:, remove:,
  case:}`: `selector` nil reads the row itself, and otherwise matches the row itself first, then
  its first descendant, as Prowlarr's `dom.Matches(sel) ? dom : QuerySelector(dom, sel)` does;
  `attribute` nil reads the text, with every descendant that a `remove` selector matches taken out
  first; a non-empty `case` reports the first of its selectors that matches the element or a
  descendant, as `{:case, selector}`, or nil. A field with both matches its `case` keys once
  those descendants are gone, as Prowlarr's `HandleSelector` does (#1904), on a copy of the row
  without them, where the keys' own `:contains()` markers are given again on the text left. A
  key there sees the element's ancestors and siblings up to the row and nothing outside it,
  where Prowlarr's sees the whole page; a `dateheader` field's row is the element it tries. With
  no such descendant, the keys match the element as the page has it. Every selector first goes
  through `Cinder.Indexers.Selector.compile/2`, whose `:contains()` rewrite the worker applies:
  it gives the marker attribute to every element whose text holds the needle. `run/3` runs each
  selector whole: the parts `compile/2` splits off are for the load check, so a `:has()` lexbor
  cannot parse ends the worker, as `td:has(b[border=1])` does.

  Tests point `config :cinder, :parser_worker_erl` at a stub in place of `erl_path/0`.
  """

  alias Cinder.BoundedCommand
  alias Cinder.Indexers.Selector

  @max_output_bytes 4_194_304
  @max_memory_bytes 536_870_912
  @memory_poll_ms 50
  @address_space_kib 4_194_304
  @check_deadline_ms 30_000
  @max_check_workers 2
  @slot_retry_ms 50

  # The document every check worker runs its selectors on.
  @check_document "<html><head><title>x</title></head><body><form><input name=\"x\"></form>" <>
                    "<table><tr><td><a href=\"x\"><b>x</b></a></td></tr></table></body></html>"

  # `ulimit -c 0`: a worker lexbor crashes writes no core file, which a page that crashes it on
  # every search would otherwise repeat at up to the address-space limit each time. The answer
  # goes out on descriptor 3 and the VM's own stdout to /dev/null (moduledoc).
  @limits ~S|ulimit -c 0 && ulimit -v "$1" && ulimit -t "$2" && shift 2 && | <>
            ~S|exec 3>&1 1>/dev/null && exec "$@"|

  @type field :: %{
          name: String.t(),
          selector: String.t() | nil,
          attribute: String.t() | nil,
          remove: [String.t()],
          case: [String.t()]
        }
  @type plan :: %{rows: String.t(), fields: [field()]}
  @type value :: String.t() | {:case, String.t()} | nil
  @type failure :: :crash | :timeout | :memory | :output_too_large
  @type where :: :rows | {:field, non_neg_integer()} | :dateheader
  @opaque held :: %{owner: pid(), token: String.t()}

  @doc "The answer cap in bytes: past it the worker is killed and the answer is `:output_too_large`."
  @spec max_output_bytes() :: pos_integer()
  def max_output_bytes, do: @max_output_bytes

  @doc "The resident memory cap in bytes: past it the worker is killed and the answer is `:memory`."
  @spec max_memory_bytes() :: pos_integer()
  def max_memory_bytes, do: @max_memory_bytes

  @doc "How often the worker's resident memory is read, in milliseconds."
  @spec memory_poll_ms() :: pos_integer()
  def memory_poll_ms, do: @memory_poll_ms

  @doc "The worker's `ulimit -v`, in KiB."
  @spec address_space_kib() :: pos_integer()
  def address_space_kib, do: @address_space_kib

  @doc "The deadline of a `check_selectors/2` worker, in milliseconds."
  @spec check_deadline_ms() :: pos_integer()
  def check_deadline_ms, do: @check_deadline_ms

  @doc "How many `check_selectors/2` workers run at once on this node; the others wait."
  @spec max_check_workers() :: pos_integer()
  def max_check_workers, do: @max_check_workers

  @doc "The `erl` the worker starts from: the running system's own ERTS."
  @spec erl_path() :: String.t()
  def erl_path, do: system_paths().erl

  @doc """
  Runs `plan` on `html` in a new worker and answers one list of `{name, value}` per row, in plan
  order. `opts` takes `:deadline_ms` (required), and `:max_memory_bytes` and
  `:max_output_bytes` in place of the defaults. A selector the gate refuses answers
  `{:error, {:refused, where}}` before any worker starts. One the gate passes and lexbor refuses
  answers the same once the worker queries it. The worker skips each selector a row never
  reaches: every field selector when no row matches, a field's `case` keys and `remove` selectors
  when its selector found nothing, the `case` keys after one that matched, and `remove` selectors
  on a field with an attribute and no `case` key. A selector that crashes lexbor answers `:crash`.

  The plan's optional keys are #1679's. `after: n` above 0 reads each group of a row and the `n`
  rows below it as one row: the group's later rows are emptied into the first, which is read on
  that merged tree, and a last group short of rows merges what it has. `dateheader: field`
  appends a `{:dateheader, value}` pair to each row: the field read on the first element, from
  the row's previous element sibling, else its parent's previous element sibling, up the tree,
  that gives a value, or nil. A dateheader selector the gate or lexbor refuses answers
  `{:error, {:refused, :dateheader}}`. `lenient: true` reads nil for a field whose selector
  lexbor refuses, in place of that error.
  """
  @spec run(binary(), plan(), keyword()) ::
          {:ok, [[{String.t(), value()}]]} | {:error, failure() | {:refused, where()}}
  def run(html, plan, opts) when is_binary(html) do
    deadline_ms = Keyword.fetch!(opts, :deadline_ms)

    with {:ok, input} <- page_input(:run, html, plan, new_token(), deadline_ms),
         {:ok, answer} <- start(input, deadline_ms, opts) do
      read_rows(answer, plan)
    end
  end

  @doc """
  Runs `plan` on `html` as `run/3` does, in a new worker that keeps the page for `query/2`
  rounds until `close/1` (#1903). Answers `{:ok, held, rows}`, or `run/3`'s errors with the
  worker gone. `opts` are `run/3`'s, and `:deadline_ms` is the budget of the whole page: the
  moduledoc's "Held workers" gives the bounds.
  """
  @spec open(binary(), plan(), keyword()) ::
          {:ok, held(), [[{String.t(), value()}]]} | {:error, failure() | {:refused, where()}}
  def open(html, plan, opts) when is_binary(html) do
    deadline_ms = Keyword.fetch!(opts, :deadline_ms)
    token = new_token()

    with {:ok, input} <- page_input(:hold, html, plan, token, deadline_ms) do
      held = start_holder(token, deadline_ms, opts)

      case ask(held, input, plan) do
        {:ok, rows} -> {:ok, held, rows}
        error -> close_after(held, error)
      end
    end
  end

  @doc """
  Reads the `fields` of `plan` (`run/3`'s field shape, and `lenient`) for each row `open/3`
  answered, in that order, from the page the worker holds. Its `:contains()` markers carry a
  tag of their own, so no earlier round's marker matches them. Answers `run/3`'s values, or its
  errors with the worker gone: a selector the gate refuses closes the worker too.
  """
  @spec query(held(), %{fields: [field()]}) ::
          {:ok, [[{String.t(), value()}]]} | {:error, failure() | {:refused, where()}}
  def query(held, %{fields: fields} = plan) do
    case compile_fields(fields, "#{held.token}-q#{System.unique_integer([:positive])}") do
      {:ok, compiled} ->
        marks = marks(Enum.flat_map(compiled, &elem(&1, 1)))
        worker_fields = Enum.map(compiled, fn {field, _compiled} -> field end)
        remove? = Enum.any?(fields, &(&1.remove != []))
        input = {:round, worker_fields, marks, remove?, Map.get(plan, :lenient, false)}

        case ask(held, input, plan) do
          {:ok, rows} -> {:ok, rows}
          error -> close_after(held, error)
        end

      error ->
        close_after(held, error)
    end
  end

  @doc """
  Ends the worker `open/3` started, with its process group, and returns once its holder is
  gone. Safe on a worker that already failed or closed.
  """
  @spec close(held()) :: :ok
  def close(%{owner: owner}) do
    monitor = Process.monitor(owner)
    send(owner, :close)

    receive do
      {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
    end
  end

  defp close_after(held, error) do
    close(held)
    error
  end

  # The page's input to the worker. Each compiled selector's marker tag names its place: "r"
  # the rows, "f<i>" field i's selector, "x<i>-<j>" its j-th `remove` selector, "k<i>-<j>" its
  # j-th `case` key. The date header is field `length(fields)`.
  defp page_input(tag, html, %{rows: rows, fields: fields} = plan, token, deadline_ms) do
    after_rows = Map.get(plan, :after, 0)
    dateheader = Map.get(plan, :dateheader)

    with {:ok, rows_compiled} <- compile_at(rows, token, "r", :rows),
         {:ok, compiled_fields} <- compile_fields(fields ++ List.wrap(dateheader), token) do
      field_marks = marks(Enum.flat_map(compiled_fields, &elem(&1, 1)))
      worker_fields = Enum.map(compiled_fields, fn {field, _compiled} -> field end)
      {worker_fields, worker_dateheader} = Enum.split(worker_fields, length(fields))
      restructure? = after_rows > 0 or dateheader != nil

      number_attribute =
        if restructure? or Enum.any?(fields ++ List.wrap(dateheader), &(&1.remove != [])),
          do: "cinder-#{token}-n"

      extras = %{
        lenient: Map.get(plan, :lenient, false),
        after: after_rows,
        dateheader: List.first(worker_dateheader),
        row_marks: rows_compiled.needles,
        field_marks: field_marks,
        head_attribute: "cinder-#{token}-h",
        number_name: "cinder-#{token}-n"
      }

      {:ok,
       {tag, html, rows_compiled.selector, worker_fields, rows_compiled.needles ++ field_marks,
        number_attribute, extras, deadline_ms}}
    else
      {:error, {:refused, {:field, i}}} when i == length(fields) ->
        {:error, {:refused, :dateheader}}

      error ->
        error
    end
  end

  @doc """
  Runs each of `selectors` through the gate, then those that pass in one new worker on a small
  fixed document: each part `Selector.compile/2` splits off alone, then the whole. Answers each
  selector with `:ok`, the gate's refusal, or `:refused` when lexbor refused a part or the whole;
  or the worker's failure, which then stands for every selector it ran. At most
  `max_check_workers/0` such workers run at once on this node: a call waits for a slot, and each
  slot frees within its holder's deadline. `opts` takes `:deadline_ms`, `:max_memory_bytes` and
  `:max_output_bytes` in place of the defaults.
  """
  @spec check_selectors([String.t()], keyword()) ::
          {:ok, [{String.t(), :ok | :refused | Selector.refusal()}]} | {:error, failure()}
  def check_selectors(selectors, opts \\ []) when is_list(selectors) do
    token = new_token()

    gated =
      selectors
      |> Enum.with_index()
      |> Enum.map(fn {selector, i} -> {selector, Selector.compile(selector, "#{token}-#{i}")} end)

    case for({_selector, {:ok, compiled}} <- gated, do: compiled) do
      [] -> {:ok, Enum.map(gated, fn {selector, {:error, reason}} -> {selector, reason} end)}
      to_run -> check_in_worker(gated, to_run, opts)
    end
  end

  defp check_in_worker(gated, to_run, opts) do
    deadline_ms = Keyword.get(opts, :deadline_ms, @check_deadline_ms)
    items = Enum.map(to_run, &(&1.parts ++ [&1.whole]))
    input = {:check, @check_document, items, marks(to_run), deadline_ms}

    with {:ok, answer} <- with_check_slot(fn -> start(input, deadline_ms, opts) end),
         {:ok, verdicts} <- read_check(answer, length(items)) do
      {results, []} =
        Enum.map_reduce(gated, verdicts, fn
          {selector, {:ok, _compiled}}, [verdict | rest] -> {{selector, verdict}, rest}
          {selector, {:error, reason}}, rest -> {{selector, reason}, rest}
        end)

      {:ok, results}
    end
  end

  ## Compiling the plan

  defp compile_at(nil, _token, _tag, _where), do: {:ok, %{selector: nil, needles: []}}

  defp compile_at(selector, token, tag, where) do
    prefix = "#{token}-#{tag}"

    case Selector.compile(selector, prefix) do
      {:ok, compiled} -> {:ok, %{selector: compiled.whole, needles: needles(prefix, compiled)}}
      {:error, _reason} -> {:error, {:refused, where}}
    end
  end

  defp compile_fields(fields, token) do
    fields
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {field, i}, {:ok, acc} ->
      case compile_field(field, i, token) do
        {:ok, compiled} -> {:cont, {:ok, [compiled | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, compiled} -> {:ok, Enum.reverse(compiled)}
      error -> error
    end
  end

  defp compile_field(field, i, token) do
    where = {:field, i}

    with {:ok, selector} <- compile_at(field.selector, token, "f#{i}", where),
         {:ok, removes} <- compile_list(field.remove, token, "x#{i}", where),
         {:ok, cases} <- compile_list(field.case, token, "k#{i}", where) do
      worker_field = {
        selector.selector,
        field.attribute,
        Enum.map(removes, & &1.selector),
        Enum.map(cases, & &1.selector),
        marks(cases)
      }

      {:ok, {worker_field, [selector | removes ++ cases]}}
    end
  end

  defp compile_list(selectors, token, tag, where) do
    selectors
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {selector, j}, {:ok, acc} ->
      case compile_at(selector, token, "#{tag}-#{j}", where) do
        {:ok, compiled} -> {:cont, {:ok, [compiled | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, compiled} -> {:ok, Enum.reverse(compiled)}
      error -> error
    end
  end

  defp needles(prefix, compiled) do
    compiled.needles
    |> Enum.with_index()
    |> Enum.map(fn {needle, n} -> {Selector.marker(prefix, n), needle} end)
  end

  defp marks(compiled), do: Enum.flat_map(compiled, & &1.needles)

  # 128 random bits in lowercase hex: a page cannot guess the marker attribute names.
  defp new_token, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  ## Starting the worker

  defp start(input, deadline_ms, opts) do
    payload = :erlang.term_to_binary(input)
    max_memory = Keyword.get(opts, :max_memory_bytes, @max_memory_bytes)
    max_output = Keyword.get(opts, :max_output_bytes, @max_output_bytes)

    result =
      BoundedCommand.run("env", command_args(deadline_ms), deadline_ms,
        input: <<byte_size(payload)::32, payload::binary>>,
        max_output_bytes: max_output,
        check: {@memory_poll_ms, &memory_check(&1, max_memory)}
      )

    case result do
      {:ok, output, 0} -> unframe(output)
      {:ok, _output, _status} -> {:error, :crash}
      {:error, {:timeout, _output}} -> {:error, :timeout}
      {:error, {:halted, :memory}} -> {:error, :memory}
      {:error, :output_too_large} -> {:error, :output_too_large}
      {:error, _other} -> {:error, :crash}
    end
  end

  ## Holding a worker
  #
  # The holder is a process of its own that owns the held worker's port, so the caller's
  # mailbox gets no port message and the caller never traps exits. It answers one `{:ask, ref,
  # input}` at a time with `{ref, {:ok, answer} | {:error, failure}}`, and ends on `:close` or
  # when the caller exits. On a failure it kills the worker and answers every later ask with
  # that failure.

  defp start_holder(token, deadline_ms, opts) do
    caller = self()

    settings = %{
      deadline_at: System.monotonic_time(:millisecond) + deadline_ms,
      args: command_args(deadline_ms),
      max_memory: Keyword.get(opts, :max_memory_bytes, @max_memory_bytes),
      max_output: Keyword.get(opts, :max_output_bytes, @max_output_bytes)
    }

    %{owner: spawn(fn -> holder(caller, settings) end), token: token}
  end

  # A holder that is gone, closed or not, reads as `:crash`.
  defp ask(%{owner: owner}, input, plan) do
    monitor = Process.monitor(owner)
    payload = :erlang.term_to_binary(input)
    send(owner, {:ask, monitor, <<byte_size(payload)::32, payload::binary>>})

    receive do
      {^monitor, reply} ->
        Process.demonitor(monitor, [:flush])

        case reply do
          {:ok, answer} -> read_rows(answer, plan)
          {:error, _failure} = error -> error
        end

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        {:error, :crash}
    end
  end

  defp holder(caller, settings) do
    Process.flag(:trap_exit, true)
    caller_monitor = Process.monitor(caller)

    case open_worker(settings.args) do
      {:ok, port} ->
        hold(%{
          port: port,
          os_pid: with({:os_pid, pid} <- Port.info(port, :os_pid), do: pid),
          caller: caller,
          caller_monitor: caller_monitor,
          deadline_at: settings.deadline_at,
          next_check: System.monotonic_time(:millisecond) + @memory_poll_ms,
          max_memory: settings.max_memory,
          max_output: settings.max_output,
          pending: nil,
          writer: nil,
          acc: [],
          size: 0,
          need: nil
        })

      :error ->
        failed(%{caller: caller, caller_monitor: caller_monitor}, :crash)
    end
  end

  defp open_worker(args) do
    case BoundedCommand.find_executable("env") do
      nil ->
        :error

      env ->
        {:ok,
         Port.open({:spawn_executable, env}, [:binary, :exit_status, :use_stdio, args: args])}
    end
  catch
    :error, _reason -> :error
  end

  # The deadline and the memory read are checked against the clock before every `receive`, as
  # `BoundedCommand.run/4` checks them, between rounds too.
  defp hold(%{port: port, caller_monitor: caller_monitor} = state) do
    now = System.monotonic_time(:millisecond)

    cond do
      now >= state.deadline_at ->
        fail(state, :timeout)

      now >= state.next_check ->
        case memory_check(state.os_pid, state.max_memory) do
          :ok ->
            hold(%{state | next_check: System.monotonic_time(:millisecond) + @memory_poll_ms})

          {:halt, :memory} ->
            fail(state, :memory)
        end

      true ->
        receive do
          {^port, {:data, data}} ->
            take_answer(state, data)

          {^port, {:exit_status, _status}} ->
            fail(state, :crash)

          {:EXIT, ^port, _reason} ->
            fail(state, :crash)

          {:ask, ref, input} when state.pending == nil ->
            hold(%{state | pending: ref, writer: write_input(port, input)})

          :close ->
            release(state)

          {:DOWN, ^caller_monitor, :process, _pid, _reason} ->
            release(state)
        after
          min(state.deadline_at, state.next_check) - now -> hold(state)
        end
    end
  end

  # `Port.command/2` suspends its caller while the worker does not read, so another process
  # writes and the holder keeps watching the clock. The write fails once the port closes.
  defp write_input(port, input) do
    spawn(fn ->
      try do
        Port.command(port, input)
      catch
        _kind, _reason -> :ok
      end
    end)
  end

  # Each answer is read as bytes, not as `{:packet, 4}`, so the cap holds before a frame is
  # whole. Output nobody asked for, a header past the cap or bytes past the frame end the worker.
  defp take_answer(%{pending: nil} = state, _data), do: fail(state, :crash)

  defp take_answer(state, data) do
    size = state.size + byte_size(data)
    state = %{state | acc: [data | state.acc], size: size}
    need = state.need || frame_size(state)

    cond do
      size > state.max_output or (need != nil and need > state.max_output) ->
        fail(state, :output_too_large)

      need == nil or size < need ->
        hold(%{state | need: need})

      size == need ->
        <<_header::32, answer::binary>> = IO.iodata_to_binary(Enum.reverse(state.acc))
        send(state.caller, {state.pending, {:ok, answer}})
        Process.exit(state.writer, :kill)
        hold(%{state | pending: nil, writer: nil, acc: [], size: 0, need: nil})

      true ->
        fail(state, :crash)
    end
  end

  defp frame_size(%{size: size}) when size < 4, do: nil

  defp frame_size(state) do
    <<length::32, _rest::binary>> = IO.iodata_to_binary(Enum.reverse(state.acc))
    length + 4
  end

  defp fail(state, failure) do
    if state.pending, do: send(state.caller, {state.pending, {:error, failure}})
    release_port(state)
    failed(state, failure)
  end

  defp failed(%{caller_monitor: caller_monitor} = state, failure) do
    receive do
      {:ask, ref, _input} ->
        send(state.caller, {ref, {:error, failure}})
        failed(state, failure)

      :close ->
        :ok

      {:DOWN, ^caller_monitor, :process, _pid, _reason} ->
        :ok

      _other ->
        failed(state, failure)
    end
  end

  defp release(state) do
    release_port(state)
    :ok
  end

  # A port the worker's exit already closed has no process left to kill.
  defp release_port(state) do
    if state.writer, do: Process.exit(state.writer, :kill)

    if Port.info(state.port),
      do: BoundedCommand.kill_and_close(state.port),
      else: drain(state.port)
  end

  defp drain(port) do
    receive do
      {^port, _message} -> drain(port)
    after
      0 -> :ok
    end
  end

  @doc false
  # The full argument list `run/3` hands `env`; public for its test.
  @spec command_args(pos_integer()) :: [String.t()]
  def command_args(deadline_ms) do
    paths = system_paths()
    erl = Application.get_env(:cinder, :parser_worker_erl) || paths.erl
    cpu_seconds = div(deadline_ms + 999, 1000) + 2

    ["-i", "PATH=" <> System.get_env("PATH", "/usr/bin:/bin"), "ERL_CRASH_DUMP_BYTES=0"] ++
      ["/bin/sh", "-c", @limits, "sh", Integer.to_string(@address_space_kib)] ++
      [Integer.to_string(cpu_seconds), erl] ++
      ["-noshell", "-noinput", "+S", "1:1", "+fnu"] ++
      paths.boot_args ++
      paths.code_path ++
      ["-run", Atom.to_string(__MODULE__), "child"]
  end

  # The moduledoc's "The worker" says when these are computed. Callers that race the first call
  # each compute the same map, and `:persistent_term.put/2` of an equal value does nothing, so
  # no global garbage collection follows.
  defp system_paths do
    case :persistent_term.get({__MODULE__, :system_paths}, nil) do
      nil ->
        root = List.to_string(:code.root_dir())

        paths = %{
          erl: Path.join([root, "erts-#{:erlang.system_info(:version)}", "bin", "erl"]),
          boot_args: boot_args(root),
          code_path: Enum.flat_map([:elixir, :lazy_html, :cinder], &["-pa", ebin(&1)])
        }

        :persistent_term.put({__MODULE__, :system_paths}, paths)
        paths

      paths ->
        paths
    end
  end

  defp ebin(app), do: Path.join(List.to_string(:code.lib_dir(app)), "ebin")

  defp boot_args(root) do
    otp_boot = Path.join([root, "bin", "no_dot_erlang"])

    cond do
      File.regular?(otp_boot <> ".boot", [:raw]) ->
        ["-boot", otp_boot]

      match?({:ok, [[_boot]]}, :init.get_argument(:boot)) ->
        {:ok, [[boot]]} = :init.get_argument(:boot)
        start_clean = Path.join(Path.dirname(List.to_string(boot)), "start_clean")
        ["-boot", start_clean, "-boot_var", "RELEASE_LIB", Path.join(root, "lib")]

      true ->
        ["-boot", otp_boot]
    end
  end

  # A status file that is gone or holds no VmRSS line belongs to a worker that is exiting, which
  # the port reports on its own.
  defp memory_check(os_pid, max_bytes) do
    with {:ok, status} <- :file.read_file(~c"/proc/#{os_pid}/status", [:raw]),
         [_line, kb] <- Regex.run(~r/^VmRSS:\s+(\d+) kB$/m, status),
         true <- String.to_integer(kb) * 1024 > max_bytes do
      {:halt, :memory}
    else
      _under_cap_or_unread -> :ok
    end
  end

  # Each slot is a `:global` lock on this node, held by the calling process and freed when the
  # call returns or the process ends. A call that finds every slot taken retries.
  defp with_check_slot(fun) do
    slot = take_slot()

    try do
      fun.()
    after
      :global.del_lock({{__MODULE__, :check_slot, slot}, self()}, [node()])
    end
  end

  defp take_slot do
    found =
      Enum.find(1..@max_check_workers, fn slot ->
        :global.set_lock({{__MODULE__, :check_slot, slot}, self()}, [node()], 0)
      end)

    if found do
      found
    else
      Process.sleep(@slot_retry_ms)
      take_slot()
    end
  end

  ## Reading the answer

  defp unframe(<<size::32, answer::binary-size(size)>>), do: {:ok, answer}
  defp unframe(_output), do: {:error, :crash}

  defp read_rows(<<?X, 0::32>>, _plan), do: {:error, {:refused, :rows}}

  defp read_rows(<<?X, index::32>>, plan) when index <= length(plan.fields),
    do: {:error, {:refused, {:field, index - 1}}}

  defp read_rows(<<?X, index::32>>, %{dateheader: %{}} = plan)
       when index == length(plan.fields) + 1,
       do: {:error, {:refused, :dateheader}}

  defp read_rows(<<?R, count::32, width::32, values::binary>>, plan) do
    fields = plan.fields ++ List.wrap(Map.get(plan, :dateheader))
    read_rows(count, width, values, fields)
  end

  defp read_rows(_answer, _plan), do: {:error, :crash}

  # A row of a plan with no fields takes no bytes, so the count alone is bounded here. The date
  # header's value is each row's last, under the name `:dateheader`.
  defp read_rows(count, width, values, fields)
       when width == length(fields) and (width > 0 or count <= @max_output_bytes) do
    names = Enum.map(fields, &Map.get(&1, :name, :dateheader))

    with {:ok, flat} <- read_values(values, count * width, []),
         {:ok, flat} <- resolve_cases(flat, fields) do
      rows =
        if width == 0,
          do: List.duplicate([], count),
          else: flat |> Enum.chunk_every(width) |> Enum.map(&Enum.zip(names, &1))

      {:ok, rows}
    else
      :error -> {:error, :crash}
    end
  end

  defp read_rows(_count, _width, _values, _fields), do: {:error, :crash}

  defp read_values(<<>>, 0, acc), do: {:ok, Enum.reverse(acc)}
  defp read_values(_rest, 0, _acc), do: :error
  defp read_values(<<0, rest::binary>>, n, acc), do: read_values(rest, n - 1, [nil | acc])

  defp read_values(<<1, size::32, text::binary-size(size), rest::binary>>, n, acc),
    do: read_values(rest, n - 1, [text | acc])

  defp read_values(<<2, index::32, rest::binary>>, n, acc),
    do: read_values(rest, n - 1, [{:case, index} | acc])

  defp read_values(_rest, _n, _acc), do: :error

  # The values run row by row, each row in plan order. A case index names one of its own
  # field's case selectors, or the answer is not the worker's.
  defp resolve_cases([], _fields), do: {:ok, []}

  defp resolve_cases(flat, fields) do
    flat
    |> Enum.zip(Stream.cycle(fields))
    |> Enum.reduce_while({:ok, []}, fn
      {{:case, index}, %{case: cases}}, {:ok, acc} when index < length(cases) ->
        {:cont, {:ok, [{:case, Enum.at(cases, index)} | acc]}}

      {{:case, _index}, _field}, _acc ->
        {:halt, :error}

      {value, _field}, {:ok, acc} ->
        {:cont, {:ok, [value | acc]}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :error -> :error
    end
  end

  defp read_check(<<?C, count::32, verdicts::binary-size(count)>>, count) do
    verdicts
    |> :binary.bin_to_list()
    |> Enum.reduce_while([], fn
      0, acc -> {:cont, [:ok | acc]}
      1, acc -> {:cont, [:refused | acc]}
      _byte, _acc -> {:halt, :error}
    end)
    |> case do
      :error -> {:error, :crash}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp read_check(_answer, _count), do: {:error, :crash}

  ## The worker side: runs in the worker VM only, from `-run`.

  @doc false
  def child do
    keep_code_paths()
    port = :erlang.open_port({:fd, 0, 3}, [:binary, {:packet, 4}, :eof])

    receive do
      {^port, {:data, payload}} ->
        input = :erlang.binary_to_term(payload)
        halt_after(elem(input, tuple_size(input) - 1) + 1000)
        serve(port, input)

      {^port, :eof} ->
        :erlang.halt(1)
    end
  catch
    _kind, _reason -> :erlang.halt(2)
  end

  defp serve(port, {:hold, html, rows, fields, marks, number, extras, _deadline_ms}) do
    {answer, page} = read_page(html, rows, fields, marks, number, extras)
    :erlang.port_command(port, answer)
    serve_rounds(port, page)
  end

  defp serve(port, input) do
    :erlang.port_command(port, answer(input))
    :erlang.port_close(port)
    :erlang.halt(0)
  end

  # A held worker answers rounds until its input closes, which the holder's exit does too.
  defp serve_rounds(port, page) do
    receive do
      {^port, {:data, payload}} ->
        :erlang.port_command(port, round_answer(page, :erlang.binary_to_term(payload)))
        serve_rounds(port, page)

      {^port, :eof} ->
        :erlang.halt(0)
    end
  end

  defp keep_code_paths do
    [:kernel, :stdlib, :elixir, :lazy_html, :cinder]
    |> Enum.map(&:filename.join(:code.lib_dir(&1), ~c"ebin"))
    |> :code.set_path()
  end

  defp halt_after(ms) do
    spawn(fn ->
      Process.sleep(ms)
      :erlang.halt(3)
    end)
  end

  defp answer({:run, html, rows, fields, marks, number, extras, _deadline_ms}) do
    {answer, _page} = read_page(html, rows, fields, marks, number, extras)
    answer
  end

  defp answer({:check, html, items, marks, _deadline_ms}) do
    document = html |> LazyHTML.from_document() |> mark(marks, nil)

    verdicts =
      for selectors <- items do
        if Enum.all?(selectors, &runs?(document, &1)), do: 0, else: 1
      end

    <<?C, length(items)::32, :binary.list_to_bin(verdicts)::binary>>
  end

  # The answer, and the page a held worker keeps for its rounds: the document, the rows in
  # answer order, the query that finds those rows again on a rebuilt document, and the number
  # attribute when the elements carry one. A refused selector keeps no page.
  defp read_page(html, rows, fields, marks, number_attribute, extras)
       when extras.after == 0 and extras.dateheader == nil do
    document = html |> LazyHTML.from_document() |> mark(marks, number_attribute)
    found = document |> query(rows, 0) |> Enum.to_list()

    answer =
      found
      |> Enum.map(fn row -> row_values(row, fields, number_attribute, extras.lenient) end)
      |> encode_rows(length(fields))

    {answer, held_page(document, found, rows, number_attribute, extras)}
  catch
    :throw, {__MODULE__, :refused, where} -> {<<?X, where::32>>, nil}
  end

  # `rows.after` and `dateheaders` (#1679): the rows run on a rebuilt tree. Every element is
  # numbered; with `after` the rows are queried first with only their own needles marked, each
  # group's head gets the next `after` rows' child nodes appended and those rows are emptied
  # (they stay in the tree, as in Prowlarr), then the fields' needles are marked on the merged
  # tree and the heads are found again by the attribute each got. A head that ended up inside
  # another group's moved nodes is not found again, so it reads as no row.
  defp read_page(html, rows, fields, marks, number, extras) do
    tree = html |> LazyHTML.from_document() |> LazyHTML.to_tree()
    pass_marks = if extras.after > 0, do: extras.row_marks, else: marks
    {numbered, _text, _next} = mark_nodes(tree, pass_marks, number, 0)
    document = LazyHTML.from_tree(numbered)
    found = query(document, rows, 0)

    {document, tree, found, rows_query} =
      if extras.after > 0 do
        {document, tree, heads} =
          merged(numbered, LazyHTML.attribute(found, number), extras, number)

        {document, tree, heads, "[#{extras.head_attribute}]"}
      else
        {document, numbered, found, rows}
      end

    found = Enum.to_list(found)
    width = length(fields) + if(extras.dateheader, do: 1, else: 0)
    header = dateheader_reader(document, tree, extras.dateheader, number, width)

    answer =
      found
      |> Enum.map(fn row ->
        values = row_values(row, fields, number, extras.lenient)
        if header, do: values ++ [header.(row)], else: values
      end)
      |> encode_rows(width)

    {answer, held_page(document, found, rows_query, number, extras)}
  catch
    :throw, {__MODULE__, :refused, where} -> {<<?X, where::32>>, nil}
  end

  defp held_page(document, rows, rows_query, number_attribute, extras) do
    %{
      document: document,
      rows: rows,
      rows_query: rows_query,
      number: number_attribute,
      number_name: extras.number_name
    }
  end

  # A round reads the held rows as they are when it marks nothing and its fields need no
  # numbers the page lacks. Otherwise it rebuilds the held document from its tree with the
  # round's markers, and numbers every element when the page had no numbers, and finds the rows
  # again with the query `held_page/5` kept, the plan's rows selector or, after a `rows.after`
  # merge, the heads' attribute: the round reads them in that order.
  defp round_answer(page, {:round, fields, marks, remove?, lenient?}) do
    number = page.number || if(remove?, do: page.number_name)

    rows =
      if marks == [] and number == page.number do
        page.rows
      else
        added = if number == page.number, do: nil, else: number
        tree = LazyHTML.to_tree(page.document)
        {marked, _text, _next} = mark_nodes(tree, marks, added, 0)
        marked |> LazyHTML.from_tree() |> query(page.rows_query, 0) |> Enum.to_list()
      end

    rows
    |> Enum.map(fn row -> row_values(row, fields, number, lenient?) end)
    |> encode_rows(length(fields))
  catch
    :throw, {__MODULE__, :refused, where} -> <<?X, where::32>>
  end

  defp row_values(row, fields, number_attribute, lenient?) do
    fields
    |> Enum.with_index(1)
    |> Enum.map(fn {field, where} ->
      lenient_value(row, field, number_attribute, where, lenient?)
    end)
  end

  # A lenient plan (a `.Result` round, #1679, whose selectors a page's text rendered) reads a
  # selector lexbor refuses as nil for that field, where any other plan refuses the whole plan.
  defp lenient_value(row, field, number_attribute, where, false),
    do: field_value(row, field, number_attribute, where)

  defp lenient_value(row, field, number_attribute, where, true) do
    field_value(row, field, number_attribute, where)
  catch
    :throw, {__MODULE__, :refused, _where} -> nil
  end

  defp encode_rows(rows, width) do
    values = for row <- rows, value <- row, do: encode_value(value)
    IO.iodata_to_binary([?R, <<length(rows)::32, width::32>>, values])
  end

  defp merged(tree, row_numbers, extras, number) do
    groups = Enum.chunk_every(row_numbers, extras.after + 1)
    moved = Map.new(groups, fn [head | rest] -> {head, rest} end)
    emptied = groups |> Enum.flat_map(&tl/1) |> MapSet.new()
    children = moved_children(tree, number, emptied, %{})
    rebuilt = rebuild(tree, number, %{moved: moved, emptied: emptied, children: children}, extras)
    {marked, _text, _next} = mark_nodes(rebuilt, extras.field_marks, nil, 0)
    document = LazyHTML.from_tree(marked)
    {document, marked, query(document, "[#{extras.head_attribute}]", 0)}
  end

  # The child nodes of each emptied row, by its number, as the tree had them.
  defp moved_children(nodes, number, emptied, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &moved_children(&1, number, emptied, &2))

  defp moved_children({tag, attributes, children}, number, emptied, acc) when is_binary(tag) do
    acc = moved_children(children, number, emptied, acc)

    case List.keyfind(attributes, number, 0) do
      {_name, n} -> if MapSet.member?(emptied, n), do: Map.put(acc, n, children), else: acc
      nil -> acc
    end
  end

  defp moved_children(_other, _number, _emptied, acc), do: acc

  defp rebuild(nodes, number, merge, extras) when is_list(nodes),
    do: Enum.map(nodes, &rebuild(&1, number, merge, extras))

  defp rebuild({tag, attributes, children}, number, merge, extras) when is_binary(tag) do
    n = with {_name, n} <- List.keyfind(attributes, number, 0), do: n

    cond do
      MapSet.member?(merge.emptied, n) ->
        {tag, attributes, []}

      Map.has_key?(merge.moved, n) ->
        appended = Enum.flat_map(merge.moved[n], &Map.get(merge.children, &1, []))

        {tag, attributes ++ [{extras.head_attribute, ""}],
         rebuild(children, number, merge, extras) ++ appended}

      true ->
        {tag, attributes, rebuild(children, number, merge, extras)}
    end
  end

  defp rebuild(other, _number, _merge, _extras), do: other

  # `dateheaders`: a function from a row to the value of the first element before it that the
  # date header block reads, walking as Prowlarr's `ParseResponse` walks: the previous element
  # sibling, else the parent's previous element sibling, from each element tried. An element
  # qualifies when its selector matches it or a descendant and its attribute or `case` key is
  # found. Each element is tried at most once and each walk's answer is kept for the elements
  # it passed, so the walks stay linear in the page.
  defp dateheader_reader(_document, _tree, nil, _number, _width), do: nil

  defp dateheader_reader(document, tree, field, number, where) do
    {parents, previous} = tree_index(tree, number)

    elements =
      document |> query("[#{number}]", 0) |> Map.new(&{hd(LazyHTML.attribute(&1, number)), &1})

    memo = :ets.new(:dateheader, [:set, :private])

    step = fn n ->
      Map.get(previous, n) ||
        with(p when p != nil <- Map.get(parents, n), do: Map.get(previous, p))
    end

    fn row ->
      [n] = LazyHTML.attribute(row, number)
      walk(step.(n), step, elements, field, number, where, memo, [])
    end
  end

  defp walk(nil, _step, _elements, _field, _number, _where, memo, passed),
    do: remember(memo, passed, nil)

  defp walk(n, step, elements, field, number, where, memo, passed) do
    case :ets.lookup(memo, n) do
      [{^n, value}] ->
        remember(memo, passed, value)

      [] ->
        value = field_value(Map.fetch!(elements, n), field, number, where)

        if is_nil(value),
          do: walk(step.(n), step, elements, field, number, where, memo, [n | passed]),
          else: remember(memo, [n | passed], value)
    end
  end

  defp remember(memo, passed, value) do
    :ets.insert(memo, Enum.map(passed, &{&1, value}))
    value
  end

  # Each numbered element's parent's number and previous element sibling's number.
  defp tree_index(tree, number) do
    {parents, previous, _last} = index_nodes(tree, number, nil, {%{}, %{}, nil})
    {parents, previous}
  end

  defp index_nodes(nodes, number, parent, {parents, previous, _last}) when is_list(nodes) do
    {parents, previous, _last} =
      Enum.reduce(nodes, {parents, previous, nil}, fn node, acc ->
        index_node(node, number, parent, acc)
      end)

    {parents, previous, nil}
  end

  defp index_node({tag, attributes, children}, number, parent, {parents, previous, last})
       when is_binary(tag) do
    case List.keyfind(attributes, number, 0) do
      {_name, n} ->
        parents = if parent, do: Map.put(parents, n, parent), else: parents
        previous = if last, do: Map.put(previous, n, last), else: previous
        {parents, previous, _} = index_nodes(children, number, n, {parents, previous, nil})
        {parents, previous, n}

      nil ->
        {parents, previous, _} = index_nodes(children, number, parent, {parents, previous, nil})
        {parents, previous, last}
    end
  end

  defp index_node(_other, _number, _parent, acc), do: acc

  defp runs?(document, selector) do
    _ = LazyHTML.query(document, selector)
    true
  rescue
    ArgumentError -> false
  end

  defp query(lazy, selector, where) do
    LazyHTML.query(lazy, selector)
  rescue
    ArgumentError -> throw({__MODULE__, :refused, where})
  end

  defp field_value(
         row,
         {selector, attribute, removes, cases, case_marks},
         number_attribute,
         where
       ) do
    case field_element(row, selector, where) do
      nil ->
        nil

      element when cases != [] and removes != [] ->
        removed_case_value(row, element, {removes, cases, case_marks}, number_attribute, where)

      element when cases != [] ->
        case_value(element, cases, where)

      element when attribute != nil ->
        element |> LazyHTML.attribute(attribute) |> List.first()

      element when removes != [] ->
        text_without(element, removes, number_attribute, where)

      element ->
        LazyHTML.text(element)
    end
  end

  defp field_element(row, nil, _where), do: row

  # `LazyHTML.query/2` matches the element itself too, ahead of its descendants in document order,
  # so its first match is Prowlarr's `dom.Matches(sel) ? dom : QuerySelector(dom, sel)`.
  defp field_element(row, selector, where),
    do: row |> query(selector, where) |> Enum.take(1) |> List.first()

  defp case_value(element, cases, where) do
    cases
    |> Enum.find_index(&(not Enum.empty?(query(element, &1, where))))
    |> case do
      nil -> nil
      index -> {:case, index}
    end
  end

  # `remove` with `case` (#1904): Prowlarr's `HandleSelector` takes the removed descendants out
  # first, then matches the case keys. With nothing removed the keys match the element as the
  # page has it. Otherwise they match on a copy of the row: the removed descendants and their
  # subtrees left out, and the keys' `:contains()` markers given again on the text that is left.
  # A key matches in the row's context only: the copy holds nothing outside the row.
  defp removed_case_value(row, element, {removes, cases, marks}, number_attribute, where) do
    {own, removed} = removed(element, removes, number_attribute, where)

    if MapSet.size(removed) == 0 do
      case_value(element, cases, where)
    else
      names = MapSet.new(marks, &elem(&1, 0))
      pruned = row |> LazyHTML.to_tree() |> pruned(number_attribute, removed, names)
      {marked, _text, _next} = mark_nodes(pruned, marks, nil, 0)
      copy = LazyHTML.from_tree(marked)
      copy |> query("[#{number_attribute}=\"#{own}\"]", where) |> case_value(cases, where)
    end
  end

  # The nodes without the elements numbered in `removed`, and without the marker attributes
  # in `names`.
  defp pruned(nodes, number_attribute, removed, names) do
    Enum.flat_map(nodes, fn
      {tag, attributes, children} when is_binary(tag) ->
        {_name, number} = List.keyfind(attributes, number_attribute, 0, {nil, nil})

        if MapSet.member?(removed, number) do
          []
        else
          attributes = Enum.reject(attributes, &MapSet.member?(names, elem(&1, 0)))
          [{tag, attributes, pruned(children, number_attribute, removed, names)}]
        end

      other ->
        [other]
    end)
  end

  defp text_without(element, removes, number_attribute, where) do
    {_own, removed} = removed(element, removes, number_attribute, where)
    element |> LazyHTML.to_tree() |> tree_text(number_attribute, removed) |> IO.iodata_to_binary()
  end

  # The element's number, and the numbers of the descendants its `remove` selectors match.
  # `LazyHTML.query/2` also matches the element itself, which `remove` leaves in place: Prowlarr
  # removes what `QuerySelectorAll` on the element finds, its descendants.
  defp removed(element, removes, number_attribute, where) do
    [own] = LazyHTML.attribute(element, number_attribute)

    removed =
      removes
      |> Enum.flat_map(&LazyHTML.attribute(query(element, &1, where), number_attribute))
      |> MapSet.new()
      |> MapSet.delete(own)

    {own, removed}
  end

  defp tree_text(nodes, number_attribute, removed) when is_list(nodes),
    do: Enum.map(nodes, &tree_text(&1, number_attribute, removed))

  defp tree_text(text, _number_attribute, _removed) when is_binary(text), do: text

  defp tree_text({tag, attributes, children}, number_attribute, removed) when is_binary(tag) do
    case List.keyfind(attributes, number_attribute, 0) do
      {_name, number} ->
        if MapSet.member?(removed, number),
          do: [],
          else: tree_text(children, number_attribute, removed)

      nil ->
        tree_text(children, number_attribute, removed)
    end
  end

  defp tree_text(_comment, _number_attribute, _removed), do: []

  defp encode_value(nil), do: <<0>>
  defp encode_value(text) when is_binary(text), do: <<1, byte_size(text)::32, text::binary>>
  defp encode_value({:case, index}), do: <<2, index::32>>

  # Gives each element the marker attribute of every needle its text holds, and, when the plan
  # removes anything, its number under `number_attribute`. A document with neither stays as parsed.
  defp mark(document, [], nil), do: document

  defp mark(document, marks, number_attribute) do
    {tree, _text, _next} = mark_nodes(LazyHTML.to_tree(document), marks, number_attribute, 0)
    LazyHTML.from_tree(tree)
  end

  defp mark_nodes(nodes, marks, number_attribute, next) do
    {marked, {texts, next}} =
      Enum.map_reduce(nodes, {[], next}, fn node, {texts, next} ->
        {node, text, next} = mark_node(node, marks, number_attribute, next)
        {node, {[texts | text], next}}
      end)

    {marked, texts, next}
  end

  defp mark_node(text, _marks, _number_attribute, next) when is_binary(text),
    do: {text, text, next}

  defp mark_node({tag, attributes, children}, marks, number_attribute, next)
       when is_binary(tag) do
    own = next
    {children, texts, next} = mark_nodes(children, marks, number_attribute, next + 1)
    text = IO.iodata_to_binary(texts)
    added = for {name, needle} <- marks, String.contains?(text, needle), do: {name, ""}
    numbered = if number_attribute, do: [{number_attribute, Integer.to_string(own)}], else: []
    {{tag, attributes ++ added ++ numbered, children}, text, next}
  end

  defp mark_node(other, _marks, _number_attribute, next), do: {other, [], next}
end
