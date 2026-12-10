defmodule Cinder.Acquisition.IndexerSource.Native do
  @moduledoc """
  The built-in `Cinder.Acquisition.IndexerSource`: searches every configured indexer that
  `Cinder.Indexers.searchable/0` returns (enabled, secrets decrypted, by priority then id),
  whatever the `indexer_source` setting holds, each through the `Cinder.Acquisition.Indexer`
  adapter of its type, and returns a `Cinder.Acquisition.IndexerSource.Report` keyed
  `{"native", id}` beside the rows.

  ## Which indexers are asked

  - A type with no adapter in the `:indexer_adapters` map is `{:not_asked, {:not_supported,
    type}}` and gets no request.
  - Otherwise a Newznab or Torznab indexer whose FlareSolverr toggle is on is `{:not_asked,
    {:not_supported, :flaresolverr}}`, and its adapter is never called. A Cardigann indexer with
    the toggle on is asked: its adapter solves a challenge through FlareSolverr (#1682).
  - Otherwise Native reads the indexer's backoff state
    (`Cinder.Acquisition.IndexerSource.Native.IndexerStatus.read/1`) before any request. An
    indexer whose credentials are rejected is `{:failed, :rejected_credentials}`, and one in a
    failure or limit backoff whose until-time is after the clock is `{:skipped, {:backoff,
    until}}`. Neither gets a request, a caps fetch included.
  - Every other indexer is searched in its own process under
    `Cinder.Acquisition.IndexerSource.Native.TaskSupervisor`, all at once. Each such process runs
    under a `max_heap_size` that kills it. A search that raises `DBConnection.ConnectionError`,
    such as the pool's error for a checkout it dropped, reads as `{:failed,
    :database_unavailable}`, for which Native records nothing (#2000). Any other crashed or
    raising search, one killed before Native kills it one second past the deadline (below), or
    an answer outside the adapter contract, reads as `{:failed, :crashed}`, which Native records
    as a failure through `IndexerStatus.record/3`, whose own rules can drop the write. The
    adapter records its other answers from the search process
    (`Cinder.Acquisition.Indexer.Newznab`).

  ## The spacing

  Each request a search process sends (a caps fetch, a search request) waits for the indexer's
  slot of `Cinder.Acquisition.IndexerSource.Native.Lease`
  (`Cinder.Acquisition.Indexer.leased/4`): one request at a time to each configured indexer,
  2 s from the end of one to the start of the next. A seam call made inside
  `Cinder.Acquisition.IndexerSource.interactive/1`, a manual
  search, queues its requests ahead of every background one; Native reads that mark in the
  calling process before it starts the search processes. A request still waiting at the deadline
  is never sent and changes no state, and an indexer whose requests never left the queue reads
  `{:skipped, :deadline}`. A request granted the slot reads the backoff state again first, so one
  queued behind a failure is skipped as that backoff says.

  ## The deadline

  A seam call has 90 s from the moment it enters Native. Each adapter request gets the smaller of
  its own timeout and the time left (`Cinder.Acquisition.Indexer.request/3`), so a search cut by
  the deadline still answers. The shipped adapters report an indexer whose query answered before
  the cut as `:asked` with its rows, or as failed when one of its queries failed. One cut
  before any query answered or failed has no rows and reads `{:skipped, :deadline}`. "What a search
  callback returns" says which rows reach the caller. One second past the deadline Native kills
  every search process still running, reports each such indexer `{:skipped, :deadline}`, and answers
  from the other indexers' answers by the same rules. A request task a killed search process
  started ends with it (`Cinder.HTTPPolicy.bounded_request/3`).

  The calling process gets a `Cinder.Download.PollerProgress.beat/0` each time one indexer's
  search answers or crashes. A search the deadline kills writes no stamp.

  ## Rows and order

  Native stamps every row with the configured indexer's `indexer_id`, `indexer_name`,
  `indexer_source` (`"native"`) and `credentials_version`, over any value the adapter set. A row
  whose `query_origins` is not exactly `[:id_scoped]` or `[:free_text]` is dropped. Rows come
  back id-scoped first, then free text; inside each, by indexer (priority, then id), and inside
  one indexer in the adapter's order.

  ## What a search callback returns

  - `{:error, :no_indexers}` with no searchable configured indexer.
  - `{:ok, [], report}` when no indexer could be asked.
  - `{:error, {:indexers_backing_off, retry_at}}` when none was asked or failed and some were
    skipped. `retry_at` is the earliest of each skipped indexer's backoff end and, when the
    deadline cut one, 60 s after the search ends. Any row a skipped indexer returned is dropped:
    a report of skips alone never reads incomplete (`Report.incomplete?/1`), so returning those
    rows would let a partial answer read as a complete search. The shipped adapters never pair
    rows with a skip: their `outcome/3` reports an indexer that answered before a deadline cut
    or a backoff skip as `:asked`, and one with a failed query as failed. So this drops rows
    only from an adapter that breaks that rule.
  - `{:error, {:no_indexer_answered, report}}` when none was asked, one or more failed, and no
    row was kept ("Rows and order").
  - `{:ok, rows, report}` otherwise: one or more were asked, or none was asked, one or more
    failed and a row was kept (#1738). The rows are every indexer's kept rows, a failed or
    skipped indexer's included.

  `fetch_download/3` fetches a grab's link through the adapter of the configured indexer the
  grab recorded, read at grab time (#1659; its doc says when it answers with no request).
  `health/0` answers from the recorded state (`IndexerState.health/2`), with no request.

  `config :cinder, #{inspect(__MODULE__)}` may set `deadline_ms` (a shorter deadline for a test)
  and `clock`, a 0-arity function returning the `DateTime` that `retry_at`, the backoff check
  and the backoff state count from.
  """
  @behaviour Cinder.Acquisition.IndexerSource

  alias Cinder.Acquisition.Indexer.Cardigann
  alias Cinder.Acquisition.IndexerSource
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerCaptchas, IndexerState, IndexerStatus}
  alias Cinder.Acquisition.IndexerSource.Report
  alias Cinder.Download.PollerProgress
  alias Cinder.Indexers
  alias Cinder.Indexers.ConfiguredIndexer

  require Logger

  @source "native"
  @deadline_ms 90_000
  @test_budget_ms 90_000
  @retry_after_s 60

  # How long past the deadline a search process may take to answer before it is killed. Its
  # requests already end at the deadline (`Cinder.Acquisition.Indexer.request/3`), so a search
  # cut there still returns the rows of the paths that answered before it.
  @kill_grace_ms 1_000

  # 16 Mi words, 128 MiB on a 64-bit VM. A response body is at most 4 MiB
  # (`Cinder.Acquisition.Indexer.request/3`) and arrives as an off-heap binary, which
  # `max_heap_size` does not count. Parsing it into terms costs the heap: a body read as a
  # charlist at its worst takes 2 words per byte, 8 Mi words, and a garbage collection can hold
  # the old and the new copy at once, so twice that.
  @max_heap_words 16_777_216

  @origins [[:id_scoped], [:free_text]]

  @impl true
  def search(imdb_id), do: run({:search, imdb_id})

  @impl true
  def search_movie(imdb_id, query, opts), do: run({:search_movie, imdb_id, query, opts})

  @impl true
  def search_movie_query(query, opts), do: run({:search_movie_query, query, opts})

  @impl true
  def search_tv_query(query, opts), do: run({:search_tv_query, query, opts})

  @impl true
  def search_tv(tvdb_id, title, season), do: run({:search_tv, tvdb_id, title, season})

  @impl true
  def search_ebook(author, title, opts), do: run({:search_ebook, author, title, opts})

  @impl true
  def search_ebook_query(query, opts), do: run({:search_ebook_query, query, opts})

  @impl true
  def search_audiobook(author, title, opts), do: run({:search_audiobook, author, title, opts})

  @impl true
  def search_audiobook_query(query, opts), do: run({:search_audiobook_query, query, opts})

  @doc """
  The source's health from what Native recorded, with no request: `IndexerState.health/2` of
  `IndexerState.list/1`, both at one reading of the clock (#1657).
  """
  @impl true
  def health do
    now = now()
    now |> IndexerState.list() |> IndexerState.health(now)
  end

  @doc """
  Fetches a grab's link `url` for a download client whose fetch options are `opts` (#1659). The
  configured indexer is the one `opts[:indexer_id]` names, the id `Cinder.Download` puts there
  from the intent's provenance, read with `Cinder.Indexers.fetch_with_secrets/1`, enabled or not.
  The stored source origin is not read: the indexer's adapter takes the origin from the row.

  - `{:error, :indexer_changed}`, with no request, when `opts` holds no integer id or no integer
    `:credentials_version`, the read answers `:not_found` or `:undecryptable_secrets`, or the
    row's credentials version is newer than `opts[:credentials_version]`: credentials changed
    after `Cinder.Download.GrabFailure.check/1` passed, so the link holds the old key and an
    answer to it would be recorded against the new one.
  - `{:error, :not_supported}`, with no request, when the `:indexer_adapters` map names no
    adapter for the indexer's type, or its adapter has no `fetch_download/3`.
  - Otherwise the adapter's `fetch_download/3` answer, outside the spacing lease and the backoff
    gate: Newznab and Torznab fetch through `Cinder.Acquisition.Indexer.Newznab.Grab`, Cardigann
    through `Cinder.Acquisition.Indexer.Cardigann.Grab` (#1672).
  """
  @impl true
  def fetch_download(url, _source_origin, opts) do
    with {:ok, indexer} <-
           grab_indexer(Keyword.get(opts, :indexer_id), Keyword.get(opts, :credentials_version)),
         {:ok, adapter} <- grab_adapter(indexer.type) do
      adapter.fetch_download(indexer, url, opts)
    end
  end

  defp grab_indexer(id, version) when is_integer(id) and is_integer(version) do
    case Indexers.fetch_with_secrets(id) do
      {:ok, %{credentials_version: current} = indexer} when version >= current -> {:ok, indexer}
      _changed_or_unreadable -> {:error, :indexer_changed}
    end
  end

  defp grab_indexer(_id, _version), do: {:error, :indexer_changed}

  defp grab_adapter(type) do
    with {:ok, adapter} <- Map.fetch(Application.fetch_env!(:cinder, :indexer_adapters), type),
         true <- Code.ensure_loaded?(adapter) and function_exported?(adapter, :fetch_download, 3) do
      {:ok, adapter}
    else
      _no_fetch -> {:error, :not_supported}
    end
  end

  @doc """
  The per-indexer Test of the configured indexer `id` (#1657, #1619 point 11): a plain call
  that #1660 runs in a supervised task. It reads the indexer by id, enabled or not
  (`Cinder.Indexers.fetch_with_secrets/1`), and refuses with no request `{:error, :not_found}`,
  `{:error, :undecryptable_secrets}` or `{:error, {:not_supported, feature}}`
  (`not_supported/2`, or the adapter's own not-asked answer, as the Cardigann adapter gives for a
  running copy it does not run). Otherwise its adapter's `test/3` asks the indexer whatever its
  backoff state holds, in the interactive class, under a 90 s budget, and
  `IndexerStatus.record_test/3` stores the answer. Answers:

  - `{:ok, last_test}`: the outcome and time it stored;
  - `{:error, :dropped}`: the indexer's `config_version` rose or the indexer went while the
    Test ran, so neither the status nor the last Test changed;
  - `{:error, :not_written}`: the write failed (`IndexerStatus.record_test/3`);
  - `{:error, :deadline}`: a request never left the slot queue inside the budget, and nothing
    was stored.

  `opts` may hold `captcha: %{token: token, answer: answer}` (#1681): the token of a captcha
  load (`load_captcha/1`) and a 0-arity function answering the admin's answer, so no inspected
  term holds it. The Cardigann adapter then logs in with that load's form and the answer, and
  a session gone or expired reads `:captcha_expired` with no request.

  `config :cinder, #{inspect(__MODULE__)}` may set `test_budget_ms` (a shorter budget for a
  test).
  """
  @spec test_indexer(pos_integer(), keyword()) ::
          {:ok, IndexerStatus.last_test()} | {:error, term()}
  def test_indexer(id, opts \\ []) do
    context =
      %{
        deadline_at: System.monotonic_time(:millisecond) + test_budget_ms(),
        priority: :interactive
      }
      |> with_captcha(Keyword.get(opts, :captcha))

    adapters = Application.fetch_env!(:cinder, :indexer_adapters)

    with {:ok, indexer} <- Indexers.fetch_with_secrets(id),
         :ok <- supported(indexer, adapters) do
      record = fn answer -> IndexerStatus.record_test(indexer, answer, now()) end

      case Map.fetch!(adapters, indexer.type).test(indexer, context, record) do
        {:ran, {:written, last_test}} -> {:ok, last_test}
        {:ran, refused} when refused in [:dropped, :not_written] -> {:error, refused}
        {:not_run, {:not_asked, {:not_supported, feature}}} -> {:error, {:not_supported, feature}}
        {:not_run, _outcome} -> {:error, :deadline}
      end
    end
  end

  defp with_captcha(context, %{token: token, answer: answer} = captcha)
       when is_binary(token) and is_function(answer, 0),
       do: Map.put(context, :captcha, Map.take(captcha, [:token, :answer]))

  defp with_captcha(context, nil), do: context

  @doc """
  Loads the image captcha of the Cardigann configured indexer `id` (#1681) for the admin to
  solve: the adapter's `load_captcha/2` (`Cinder.Acquisition.Indexer.Cardigann.load_captcha/2`),
  in the interactive class, under the Test's budget, then `IndexerCaptchas.store/3`, which
  replaces any earlier load's session. It runs in its own process under `TaskSupervisor`,
  unlinked from the caller and under the search processes' heap cap (`max_heap_size/0`), so a
  load killed past the cap or past the budget answers `{:error, :crashed}` or `{:error,
  :deadline}` and the caller lives on. It reads the indexer enabled or not, and records nothing
  in `IndexerStatus`. Answers:

  - `{:ok, %{token: token, mime: mime, image: base64}}`: the token the answer comes back with
    (`test_indexer/2`), the image's type and its bytes in Base64;
  - `{:error, :not_found}`, `{:error, :undecryptable_secrets}` or `{:error, {:not_supported,
    feature}}` with no request, as `test_indexer/1` refuses, and `{:error, :no_captcha}` with no
    request for an indexer whose adapter loads no captcha or whose login has none;
  - `{:error, :not_found}` too when the indexer went while the load ran, and `{:error,
    :not_written}` when the session's write failed;
  - otherwise the adapter's error: `:captcha_not_found`, `{:captcha_image, :type}`,
    `{:captcha_image, :too_large}`, `:deadline` or a failure class.
  """
  @spec load_captcha(pos_integer()) ::
          {:ok, %{token: String.t(), mime: String.t(), image: String.t()}} | {:error, term()}
  def load_captcha(id) when is_integer(id) do
    task =
      Task.Supervisor.async_nolink(__MODULE__.TaskSupervisor, fn ->
        Process.flag(:max_heap_size, max_heap_size())
        captcha(id)
      end)

    case Task.yield(task, test_budget_ms() + @kill_grace_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      {:exit, _reason} -> {:error, :crashed}
      nil -> {:error, :deadline}
    end
  end

  defp captcha(id) do
    context = %{
      deadline_at: System.monotonic_time(:millisecond) + test_budget_ms(),
      priority: :interactive
    }

    adapters = Application.fetch_env!(:cinder, :indexer_adapters)

    with {:ok, indexer} <- Indexers.fetch_with_secrets(id),
         :ok <- supported(indexer, adapters),
         {:ok, adapter} <- captcha_adapter(Map.fetch!(adapters, indexer.type)),
         {:ok, loaded} <- adapter.load_captcha(indexer, context) do
      session = Map.take(loaded, [:binding, :jar, :landing, :form])

      case IndexerCaptchas.store(id, session, now()) do
        {:ok, token} ->
          {:ok, %{token: token, mime: loaded.mime, image: Base.encode64(loaded.image)}}

        :refused ->
          {:error, :not_found}

        :not_written ->
          {:error, :not_written}
      end
    end
  end

  @doc """
  Whether the captcha session that the load `token` stored for the configured indexer `id` would
  serve an answer now (`IndexerCaptchas.live?/4`), under the base URL and the running copy the
  indexer has now (`Cinder.Acquisition.Indexer.Cardigann.captcha_binding/1`). False for an
  indexer gone or unreadable, or one whose copy does not run. It writes nothing and sends no
  request.
  """
  @spec captcha_live?(pos_integer(), String.t()) :: boolean()
  def captcha_live?(id, token) when is_integer(id) and is_binary(token) do
    with {:ok, indexer} <- Indexers.fetch_with_secrets(id),
         {:ok, binding} <- Cardigann.captcha_binding(indexer) do
      IndexerCaptchas.live?(id, token, binding, now())
    else
      _gone_or_not_running -> false
    end
  end

  defp captcha_adapter(adapter) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :load_captcha, 2),
      do: {:ok, adapter},
      else: {:error, :no_captcha}
  end

  @doc """
  The `max_heap_size` flag each search process runs under, each Test's task in
  `Cinder.Acquisition.IndexerSource.Native.TestRunner`, the captcha load, and each `jsonjoinarray`
  filter chain of a grab (`Cinder.Acquisition.Indexer.Cardigann.CappedFilters`): a heap past it
  kills the process.
  """
  @spec max_heap_size() :: %{size: pos_integer(), kill: true, error_logger: true}
  def max_heap_size, do: %{size: @max_heap_words, kill: true, error_logger: true}

  @doc "The Test's budget in milliseconds: 90 s unless config sets `test_budget_ms`."
  @spec test_budget_ms() :: pos_integer()
  def test_budget_ms, do: Keyword.get(config(), :test_budget_ms, @test_budget_ms)

  defp supported(indexer, adapters) do
    case not_supported(indexer, adapters) do
      nil -> :ok
      feature -> {:error, {:not_supported, feature}}
    end
  end

  @doc """
  One seam call of a parity run (`Cinder.Indexers.ParityRun`, #1684): the search callback that
  `query` names (`t:Cinder.Acquisition.Indexer.query/0`), as the callback runs it, with two
  changes taken from `run`:

  - only the searchable indexers whose id is in `run.only` are searched; the others are left out
    of the search and of its report, so none left answers `{:error, :no_indexers}`;
  - each request to an indexer first calls `run.budget.(indexer_id)`, from that indexer's search
    process, and a request it refuses is never sent (`Cinder.Acquisition.Indexer.request/3`).

  The callbacks above never pass a `run`, so a live search checks no budget.
  """
  @spec search_run(Cinder.Acquisition.Indexer.query(), %{
          only: [pos_integer()],
          budget: (pos_integer() -> :ok | :refused)
        }) :: IndexerSource.result()
  def search_run(query, %{only: only, budget: budget})
      when is_list(only) and is_function(budget, 1),
      do: run(query, &(&1.id in only), budget)

  # The priority is read here, in the calling process: the search processes are new ones, which
  # do not inherit the mark of `Cinder.Acquisition.IndexerSource.interactive/1`.
  defp run(query, keep \\ fn _indexer -> true end, budget \\ nil) do
    context = %{
      deadline_at: System.monotonic_time(:millisecond) + deadline_ms(),
      priority: IndexerSource.priority(),
      run_budget: budget
    }

    case Enum.filter(Indexers.searchable(), keep) do
      [] -> {:error, :no_indexers}
      indexers -> indexers |> search_all(query, context) |> answer(indexers)
    end
  end

  defp deadline_ms, do: Keyword.get(config(), :deadline_ms, @deadline_ms)
  defp config, do: Application.get_env(:cinder, __MODULE__, [])

  @doc """
  The time Native's backoff state counts from: the `clock` of `config :cinder,
  #{inspect(__MODULE__)}`, `DateTime.utc_now/0` by default.
  """
  @spec now() :: DateTime.t()
  def now, do: Keyword.get(config(), :clock, &DateTime.utc_now/0).()

  # --- the searches ---

  # Each indexer's `{rows, outcome}`, by id.
  defp search_all(indexers, query, context) do
    adapters = Application.fetch_env!(:cinder, :indexer_adapters)
    {supported, left_out} = Enum.split_with(indexers, &(not_supported(&1, adapters) == nil))

    left_out =
      Map.new(
        left_out,
        &{&1.id, {[], {:not_asked, {:not_supported, not_supported(&1, adapters)}}}}
      )

    {asked, held} = gate(supported)

    asked
    |> Enum.map(&{&1, Map.fetch!(adapters, &1.type)})
    |> collect(query, context)
    |> Map.merge(left_out)
    |> Map.merge(held)
  end

  # The indexers whose backoff state lets the search ask them, and the outcome of each other one:
  # skipped while a backoff runs, failed while its credentials are rejected.
  defp gate(indexers) do
    states = IndexerStatus.read(indexers)
    now = now()

    Enum.reduce(indexers, {[], %{}}, fn indexer, {asked, held} ->
      case IndexerStatus.gate(Map.fetch!(states, indexer.id), now) do
        :ask -> {[indexer | asked], held}
        outcome -> {asked, Map.put(held, indexer.id, {[], outcome})}
      end
    end)
    |> then(fn {asked, held} -> {Enum.reverse(asked), held} end)
  end

  @doc """
  The feature Native lacks to ask `indexer`, or nil when it can ask it: the type when `adapters`
  (the `:indexer_adapters` map) names no adapter for it, else `:flaresolverr` when its
  FlareSolverr toggle is on and it is no Cardigann indexer, whose adapter uses FlareSolverr
  (#1682). The search, the Test and `IndexerState` read it.
  """
  @spec not_supported(ConfiguredIndexer.t(), map()) :: atom() | nil
  def not_supported(%ConfiguredIndexer{type: type}, adapters) when not is_map_key(adapters, type),
    do: type

  def not_supported(%ConfiguredIndexer{type: type, flaresolverr: true}, _adapters)
      when type != :cardigann,
      do: :flaresolverr

  def not_supported(%ConfiguredIndexer{}, _adapters), do: nil

  defp collect([], _query, _context), do: %{}

  defp collect(searches, query, context) do
    searches
    |> Map.new(fn {indexer, adapter} ->
      task = start(indexer, adapter, query, context)
      {task.ref, {indexer, task}}
    end)
    |> await(%{}, context.deadline_at + @kill_grace_ms)
  end

  defp start(indexer, adapter, query, context) do
    context = indexer_context(context, indexer)

    Task.Supervisor.async_nolink(__MODULE__.TaskSupervisor, fn ->
      Process.flag(:max_heap_size, max_heap_size())
      search_one(adapter, indexer, query, context)
    end)
  end

  # The adapter's context for one indexer: a parity run's budget becomes that indexer's
  # `budget` (`t:Cinder.Acquisition.Indexer.context/0`); a live search carries none.
  defp indexer_context(%{run_budget: nil} = context, _indexer),
    do: Map.delete(context, :run_budget)

  defp indexer_context(%{run_budget: budget} = context, indexer) do
    context
    |> Map.delete(:run_budget)
    |> Map.put(:budget, fn -> budget.(indexer.id) end)
  end

  # A raised `DBConnection.ConnectionError`, such as a checkout the pool dropped, reads as
  # `:database_unavailable`, for which Native records nothing (#2000). An adapter that raises
  # anything else, exits or throws reads as crashed. The log names the indexer and the kind of
  # failure or the error's module only: an exception's message can hold a URL with its key.
  defp search_one(adapter, indexer, query, context) do
    adapter.search(indexer, query, context)
  catch
    :error, %DBConnection.ConnectionError{} ->
      Logger.warning(
        "native search of indexer #{indexer.id} ended on #{inspect(DBConnection.ConnectionError)}"
      )

      {[], {:failed, :database_unavailable}}

    kind, _reason ->
      Logger.warning("native search of indexer #{indexer.id} ended on #{kind}")
      :crashed
  end

  defp await(tasks, answers, _kill_at) when map_size(tasks) == 0, do: answers

  defp await(tasks, answers, kill_at) do
    left_ms = max(kill_at - System.monotonic_time(:millisecond), 0)

    receive do
      {task_ref, answer} when is_map_key(tasks, task_ref) ->
        Process.demonitor(task_ref, [:flush])
        {{indexer, _task}, tasks} = Map.pop!(tasks, task_ref)
        PollerProgress.beat()
        await(tasks, Map.put(answers, indexer.id, recorded(indexer, checked(answer))), kill_at)

      {:DOWN, task_ref, :process, _pid, _reason} when is_map_key(tasks, task_ref) ->
        {{indexer, _task}, tasks} = Map.pop!(tasks, task_ref)
        PollerProgress.beat()

        await(
          tasks,
          Map.put(answers, indexer.id, recorded(indexer, {[], {:failed, :crashed}})),
          kill_at
        )
    after
      left_ms -> expire(tasks, answers)
    end
  end

  # The search processes still running past the deadline. Each request task one started ends
  # with it (`Cinder.HTTPPolicy.bounded_request/3`).
  defp expire(tasks, answers) do
    Enum.reduce(tasks, answers, fn {_task_ref, {indexer, task}}, answers ->
      Task.shutdown(task, :brutal_kill)
      Map.put(answers, indexer.id, {[], {:skipped, :deadline}})
    end)
  end

  # A crashed search is a failure in the indexer's backoff state. The process that ran it may be
  # dead, so the calling process records it. Native records no other answer here: the adapter
  # records its own, and nothing records `:database_unavailable`.
  defp recorded(indexer, {_rows, {:failed, :crashed}} = answer) do
    IndexerStatus.record(indexer, :crashed, now())
    answer
  end

  defp recorded(_indexer, answer), do: answer

  # The adapter's answer as Native reads it: a row list and an outcome of the closed set, the
  # deadline tag read as a skip. Anything else reads as crashed.
  defp checked({rows, {:failed, :deadline}}), do: checked({rows, {:skipped, :deadline}})

  defp checked({rows, outcome}) when is_list(rows) do
    if Report.outcome?(outcome) and Enum.all?(rows, &is_map/1),
      do: {rows, outcome},
      else: {[], {:failed, :crashed}}
  end

  defp checked(_answer), do: {[], {:failed, :crashed}}

  # --- the answer ---

  defp answer(answers, indexers) do
    report =
      Enum.reduce(indexers, Report.new(), fn indexer, report ->
        {_rows, outcome} = Map.fetch!(answers, indexer.id)
        Report.put(report, {@source, indexer.id}, indexer.name, outcome)
      end)

    outcomes = Enum.map(indexers, &elem(Map.fetch!(answers, &1.id), 1))

    cond do
      Enum.all?(outcomes, &match?({:not_asked, _reason}, &1)) ->
        {:ok, [], report}

      :asked in outcomes ->
        {:ok, rows(indexers, answers), report}

      Enum.any?(outcomes, &match?({:failed, _reason}, &1)) ->
        case rows(indexers, answers) do
          [] -> {:error, {:no_indexer_answered, report}}
          rows -> {:ok, rows, report}
        end

      true ->
        {:error, {:indexers_backing_off, retry_at(outcomes)}}
    end
  end

  # The earliest time a skipped indexer can be asked again: its backoff's end, or 60 s after the
  # search for one the deadline cut.
  defp retry_at(outcomes) do
    deadline_retry = DateTime.add(now(), @retry_after_s, :second)

    outcomes
    |> Enum.flat_map(fn
      {:skipped, {:backoff, until}} -> [until]
      {:skipped, :deadline} -> [deadline_retry]
      _outcome -> []
    end)
    |> Enum.min(DateTime)
  end

  # Id-scoped rows of every indexer, then free-text rows; inside each, indexers in the searchable
  # order (priority, then id); inside one indexer, the adapter's order.
  defp rows(indexers, answers) do
    for origins <- @origins,
        indexer <- indexers,
        {rows, _outcome} = Map.fetch!(answers, indexer.id),
        %{query_origins: ^origins} = row <- rows,
        do: stamp(row, indexer)
  end

  defp stamp(row, indexer) do
    Map.merge(row, %{
      indexer_id: indexer.id,
      indexer_name: indexer.name,
      indexer_source: @source,
      credentials_version: indexer.credentials_version
    })
  end
end
