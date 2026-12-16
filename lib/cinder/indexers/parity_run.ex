defmodule Cinder.Indexers.ParityRun do
  @moduledoc """
  The parity run (#1684, from the #1624 resolution and its amendment): it searches a seeded
  corpus from the library through both indexer sources, Prowlarr and the built-in one, records
  every seam call, hands the records to `Cinder.Indexers.Parity.compare/1` and prints its report.
  An operator starts it over `bin/cinder rpc`:

      bin/cinder rpc 'Cinder.Indexers.ParityRun.run(seed: 42)'

  `bin/cinder rpc` waits for the run to return with no timeout of its own: Elixir's
  `--rpc-eval`, which it runs, calls `:erpc.call/4` with the default timeout, `:infinity`.
  Follow AGENTS.md "Merge authority" to set a merge hold before the run and clear it afterward.
  Keep the hold for the entire run, even for merges you expect Coolify to skip.

  ## Options

  - `seed:`, an integer; a random one by default. It is printed, and the same seed draws the same
    corpus and side order from the same library (`Cinder.Indexers.ParityRun.Corpus`).
  - `indexers:`, configured indexer ids or names: the set to compare
    (`Cinder.Indexers.ParityRun.IndexerSet`). By default every linked, enabled indexer whose state
    is not "not supported".
  - `budget:`, the requests per indexer over the run, both sources, retries and link checks
    counted: 200 by default (#1624 point 7).
  - `counts:`, a map of kind to searches, in place of `Corpus.planned_counts/1`'s plan for the
    budget. A kind it leaves out has no search.
  - `deadline_s:`, the indexer requests' deadline: 2,700 s by default. A search or retry not
    started by then has no try, and the engine reads it inconclusive.
  - `retry_spacing_s:`, how long after a search's first try ended its retry may start: 660 s by
    default. At Prowlarr `b0b5774` only two indexer definitions answer a query from a cache,
    AnimeBytes for 3 minutes and Rarbg for 10 (`_queryResultCache.Set` in their `FetchPage`),
    and a cached answer leaves the engine's cell uncovered (`:prowlarr_cached`).
  - `indexer_spacing_ms:`, how long after a side that sent an indexer a request the next side that
    may reach it starts: 10,000 ms by default ("Spacing" below).
  - `history_wait_ms:`, how long after the last Prowlarr call the run reads Prowlarr's history:
    5,000 ms by default, the engine's slack for Prowlarr writing an entry after its answer.
  - `fetch_opts:`, extra fetch options for the link check (a test's `plug:` and `resolver:`).
  - `picks:`, the function each side's search runs through, `Cinder.Indexers.Parity.Picks.run/4`
    by default (a test's wrapper that sees each side's opts).
  - `compare:`, the function each compare runs the engine's input through,
    `Cinder.Indexers.Parity.compare/1` by default (a test's wrapper that sees that input).

  ## What it does

  1. Refuses to start, printing one closed tag, when `inspect` of a `Release`, an
     `EbookRelease` or an `AudiobookRelease` holding a synthetic `download_url` shows it
     (`:inspect_shows_download_url`, #1624 point 16), when another run is in progress on the node
     (`:already_running`), when Prowlarr's URL or key is unset (`:prowlarr_not_configured`),
     when the set names an unknown indexer (`:unknown_indexer`), when an indexer of the set has
     secrets that do not decrypt (`:undecryptable_indexer`), when Prowlarr's indexer status
     cannot be read (`:prowlarr_status`), or when its indexer list cannot be read as each
     indexer's `id` and `implementation` (`:prowlarr_indexers`, `ProwlarrReads.indexers/1`).
  2. Reads Prowlarr's indexer status and the implementation of each mapped Prowlarr indexer the
     list names, which the engine reads to tell whether a search's fan-out could rewrite a
     request's type to `search` (#1963), draws the corpus and prints the seed, the set,
     the run's limits and the planned counts. The kinds with a planned count above 0 go to
     the engine as `planned` (#1915): one whose draw gave no search, since the library holds
     no candidate, has its cells read not asked. A kind planned at 0 keeps its cells uncovered.
  3. Runs each search once through both sides (`Cinder.Indexers.ParityRun.Recorder`), the side
     that goes first alternating per search from a first side the seed picks. Both sides get the
     same opts: the household policy (`HouseholdPolicy.for_target/2`, or the book panel's opts),
     each one-source block's twin under the other source, and one `now:`. Native asks only the
     set's indexers; Prowlarr's requests carry one `indexerIds` per mapped indexer. Each side
     first waits for the spacing of the indexers it may reach ("Spacing" below).
  4. After each search it reads Prowlarr's status again. An indexer whose allowance refused a
     request (`:budget`), whose Native answer was a limit or an HTTP 429 (`:rate_limited`), or
     whose Prowlarr indexer shows a new backoff (`:prowlarr_failure`, #1979) is stopped for the
     rest of the run, and the search records the stop. A backoff is new when its failure date
     is no earlier than the second the try's first side started, or, with no failure date, when
     the status read before the run held no identical entry. Prowlarr's status names no cause,
     so `:prowlarr_failure` covers a limit and a server error alike. An indexer keeps the reason
     of its first stop: the status read comes after both sides, so a budget or Native limit
     stop in the same try wins. A search with no indexer of the set left has no try.
  5. Reads each indexer's kinds and whether its TV search takes a TVDB id
     (`Cinder.Indexers.ParityRun.IndexerSet.caps/3`), runs its link check
     (`Cinder.Indexers.ParityRun.LinkCheck`), then reads Prowlarr's history over the run and
     compares. Each indexer the run did not stop first waits for its spacing, the deadline at
     most; a stopped one waits for nothing (#1978). A stopped indexer, and every indexer whose
     turn comes once the deadline has passed, gets no link check, and `IndexerSet.local_caps/2`
     in place of `caps/3` (#1939): a Cardigann indexer whose running copy runs gets its kinds
     and TVDB answer from that copy, with no request; any other indexer, and a copy that does
     not run, keeps every kind and no TVDB answer.
  6. Runs each search the engine lists in `retry` once more, through both sides, once
     `retry_spacing_s` has passed since its first try ended, reads the history again and
     compares the two tries. A stop in a retry makes the indexer inconclusive from that search
     on, as the engine reads a stop.
  7. Prints the engine's report, then the requests each indexer spent.

  It never calls `Application.put_env/3` and writes no setting, so the live pollers keep
  reading the app env. It stores nothing beyond what Native's own searches write: each
  indexer's status and caps rows, as any search does (#1624 point 15).

  It rescues every raise, exit and throw and prints one line, `Parity run failed: <tag>`, with
  the exception's module name after a raise (`raised KeyError`), never a message or a term that
  can hold a link or a key. It answers `:ok` once the report is printed, else `{:error, tag}`.

  ## Spacing

  Native spaces its own requests to each indexer (`Native.Lease`), but nothing spaced Prowlarr's
  side of a search from Native's, or one search from the next. In #1687's run 3 Torrent9
  answered a limit after Prowlarr's side alone had sent it 5 queries in 20 s, and the run
  stopped it (#1969). So the run spaces each configured indexer between sides:

  - Before a side, the run reads which indexers of the try's set it may reach
    (`IndexerSet.reaches?/3`, from the stored caps row or the running Cardigann copy, with no
    request). Native's side reaches each one unless Native's plan of every seam call of the kind
    answers that the indexer's caps take none of it (`{:not_asked, :caps}`). A plan whose every
    query fails to build also sends nothing, but counts as reached: that side waits a spacing it
    did not need, and sends nothing early.
    Prowlarr's side reaches the mapped ones, except where every request of the kind names
    categories that the indexer's caps do not list: Prowlarr leaves such an indexer out of the
    search (`ReleaseSearchService.Dispatch` at `b0b5774`). A TV search and a movie by IMDb id
    name no categories, so they reach every mapped indexer. An indexer with no usable caps row,
    or a copy that does not run, counts as reached. The second side reads its reach after the
    first side ran, so a caps row the first side's fetch stored counts.
  - A side starts once `indexer_spacing_ms` has passed, for each indexer it may reach, since the
    end of the last side or step 5 read that sent that indexer a request. An indexer it cannot
    reach does not hold it back, as a movie-only indexer does not hold back a book search.
  - After the side, each indexer it sent a request starts its spacing. On Native's side that is
    each indexer whose spent requests rose. On Prowlarr's it is each reached one whose spent
    requests rose, since a Prowlarr request charges every mapped indexer it names
    (`Recorder`).
  - Within one side, requests go out as the source sends them: Native's at its lease's spacing,
    Prowlarr's with none from Cinder, as an anime search's alias queries or a season's two TV
    queries. Spacing each of those would make an anime search wait once per alias query.
  - Each indexer the run did not stop waits once for its spacing before its step 5 reads, the
    deadline at most, and its spacing starts again when those reads sent it a request. A
    stopped indexer is sent nothing at step 5, so it waits for nothing there (#1978). Between
    its two reads there is no wait: a caps fetch and the link check's fetch can go out back to
    back.
  - The spacing is per configured indexer: two indexers on one host, and Cinder's live pollers,
    are not spaced from each other.

  The default, 10 s, is a guess. #1969's data does not tell a burst limit from a count over a
  longer window, holds no request time of Native's, and so gives no gap known to be safe. It is
  five times the 2 s Native's lease keeps by default between two requests to one indexer.

  ### Spacing and the deadline

  The one `deadline_s` bounds the run's indexer requests: the first tries, step 5's reads and
  the retries. The history reads and the compares run past it. A try starts only when its first
  side's wait ends before the deadline; otherwise it has no try, which the engine
  reads inconclusive. Once a try has started, its second side waits its whole spacing, past the
  deadline too, so a started try never sends its second side early. Every wait is one spacing at
  most, since a spacing ends one spacing after a side or read ends. So a try waits two spacings
  at most: run 3's counts, 21 searches, wait 420 s at most at the default. Run 3 drew 20 of them,
  whose first tries took 529 s unspaced (#1969). A retry, which starts `retry_spacing_s` after
  its first try ended at the earliest, waits two spacings at most too. The deadline stays
  2,700 s: the waits leave less of it to step 5's reads and the retries, and a retry not started
  by it has no try. An operator who wants room for more retries passes a longer `deadline_s:`.

  ## Live pollers and Prowlarr's history

  Prowlarr's history does not tell the run's `/api/v1/search` requests from a live poller's. The
  engine reads only the entries of each search's window that match a request of the run's calls
  there (`Cinder.Indexers.Parity.HistoryMatch`, #1859), so a live poller's query, or another
  application's through the same Prowlarr, counts only when it holds the same request, on an
  indexer of the run, in that window. Cinder has no switch that pauses its pollers, and this run sets none.
  To keep every poller's search away from Prowlarr, configure the built-in source: every Cinder
  search reads the configured source (`Cinder.Acquisition.IndexerSource.configured/0`). The run
  itself passes each side's source explicitly and does not read that setting.
  """

  alias Cinder.Acquisition.{AudiobookRelease, EbookRelease, HouseholdPolicy, Release}
  alias Cinder.Acquisition.IndexerSource
  alias Cinder.Books
  alias Cinder.Download
  alias Cinder.Indexers.{Parity, ProwlarrApi}
  alias Cinder.Indexers.Parity.{Picks, ProwlarrReads, Rows, Text}
  alias Cinder.Indexers.ParityRun.{Budget, Corpus, IndexerSet, LinkCheck, Recorder}

  @budget 200
  @deadline_s 2_700
  @retry_spacing_s 660
  @indexer_spacing_ms 10_000
  @history_wait_ms 5_000

  @probe_url "https://parity.invalid/get?apikey=PARITYPROBEKEY"
  @release_structs [Release, EbookRelease, AudiobookRelease]

  @doc "Runs a parity run and prints its report. See the moduledoc."
  @spec run(keyword()) :: :ok | {:error, atom()}
  def run(opts \\ []) do
    print = Keyword.get(opts, :print, &IO.puts/1)

    answer =
      try do
        guarded(opts, print)
      rescue
        exception -> {:error, :raised, inspect(exception.__struct__)}
      catch
        :exit, _reason -> {:error, :exited}
        :throw, {__MODULE__, tag} -> {:error, tag}
        :throw, _value -> {:error, :thrown}
      end

    case answer do
      :ok ->
        :ok

      # The exception's module name alone: its message can hold a link or a key.
      {:error, :raised, module} ->
        print.("Parity run failed: raised #{module}")
        {:error, :raised}

      {:error, tag} when is_atom(tag) ->
        print.("Parity run failed: #{tag}")
        {:error, tag}
    end
  end

  defp guarded(opts, print) do
    with :ok <- inspect_hides_links(Keyword.get(opts, :release_structs, @release_structs)) do
      locked(fn -> start(opts, print) end)
    end
  end

  defp inspect_hides_links(structs) do
    if Enum.any?(structs, &(inspect(struct(&1, download_url: @probe_url)) =~ "PARITYPROBEKEY")),
      do: {:error, :inspect_shows_download_url},
      else: :ok
  end

  # One run per node: the run's process holds the module's name while it runs.
  defp locked(fun) do
    if register() do
      try do
        fun.()
      after
        Process.unregister(__MODULE__)
      end
    else
      {:error, :already_running}
    end
  end

  defp register do
    Process.register(self(), __MODULE__)
  rescue
    ArgumentError -> false
  end

  defp start(opts, print) do
    with {:ok, connection} <- connection(),
         {:ok, indexers, map} <- IndexerSet.resolve(Keyword.get(opts, :indexers)),
         {:ok, before} <- read(ProwlarrReads.status(connection), :prowlarr_status),
         {:ok, implementations} <- read(ProwlarrReads.indexers(connection), :prowlarr_indexers) do
      seed = Keyword.get_lazy(opts, :seed, fn -> :rand.uniform(1_000_000_000) end)
      limits = limits(opts)
      counts = Keyword.get_lazy(opts, :counts, fn -> Corpus.planned_counts(limits.budget) end)

      ctx = %{
        opts: opts,
        limits: limits,
        connection: connection,
        indexers: indexers,
        map: map,
        implementations: Map.take(implementations, Map.keys(map)),
        budget: Budget.new(Enum.map(indexers, & &1.id), limits.budget),
        deadline_at: mono() + limits.deadline_s * 1000,
        free_at: %{},
        stopped: %{},
        statuses: before,
        before: before,
        print: print
      }

      searches = Corpus.draw(seed, counts, DateTime.utc_now())
      print_header(ctx, seed, counts, searches)
      planned = for kind <- Corpus.kinds(), Map.get(counts, kind, 0) > 0, do: kind
      compare_and_print(Map.put(ctx, :planned, planned), seed, searches)
    end
  end

  defp connection do
    case ProwlarrApi.connection() do
      {:ok, connection} -> {:ok, connection}
      {:error, :not_configured} -> {:error, :prowlarr_not_configured}
    end
  end

  # The run's limits, read once: the header prints them and the run uses these values.
  defp limits(opts),
    do: %{
      budget: Keyword.get(opts, :budget, @budget),
      deadline_s: Keyword.get(opts, :deadline_s, @deadline_s),
      retry_spacing_s: Keyword.get(opts, :retry_spacing_s, @retry_spacing_s),
      indexer_spacing_ms: Keyword.get(opts, :indexer_spacing_ms, @indexer_spacing_ms),
      history_wait_ms: Keyword.get(opts, :history_wait_ms, @history_wait_ms)
    }

  defp read({:ok, value}, _tag), do: {:ok, value}
  defp read({:error, _reason}, tag), do: {:error, tag}

  defp mono, do: System.monotonic_time(:millisecond)

  defp print_header(ctx, seed, counts, searches) do
    names = Enum.map_join(ctx.indexers, ", ", &"#{Text.safe(&1.name)} (##{&1.id})")
    planned = Enum.map_join(Corpus.kinds(), ", ", &"#{&1} #{Map.get(counts, &1, 0)}")

    ctx.print.("Parity run, seed #{seed}")
    ctx.print.("Indexers: #{if names == "", do: "none", else: names}")

    ctx.print.(
      "Limits: #{ctx.limits.budget} requests per indexer, deadline #{ctx.limits.deadline_s} s, " <>
        "retry spacing #{ctx.limits.retry_spacing_s} s, " <>
        "indexer spacing #{ctx.limits.indexer_spacing_ms} ms, " <>
        "history wait #{ctx.limits.history_wait_ms} ms"
    )

    ctx.print.("Planned searches: #{planned}; drawn: #{length(searches)}")
  end

  # --- the searches ---

  defp compare_and_print(ctx, seed, drawn) do
    first_side = if rem(abs(seed), 2) == 0, do: :prowlarr, else: :native

    {searches, ctx} =
      drawn
      |> Enum.with_index()
      |> Enum.map_reduce(ctx, fn {search, index}, ctx ->
        side = if rem(index, 2) == 0, do: first_side, else: other(first_side)
        search = Map.merge(search, %{first: side, opts: search_opts(search, ctx), tries: []})
        {try, ctx} = run_try(search, ctx)
        {%{search | tries: List.wrap(try)}, ctx}
      end)

    {engine_indexers, ctx} = engine_indexers(searches, ctx)

    with {:ok, run} <- engine_run(ctx, seed, searches, engine_indexers),
         {:ok, result} <- retried(compare(run, ctx), searches, ctx, seed, engine_indexers) do
      ctx.print.(result.report)
      print_spent(result.ctx)
      :ok
    end
  end

  defp retried(%{retry: []} = result, _searches, ctx, _seed, _engine_indexers),
    do: {:ok, Map.put(result, :ctx, ctx)}

  defp retried(%{retry: retry}, searches, ctx, seed, engine_indexers) do
    {searches, ctx} = retries(searches, retry, ctx)

    with {:ok, run} <- engine_run(ctx, seed, searches, engine_indexers) do
      {:ok, run |> compare(ctx) |> Map.put(:ctx, ctx)}
    end
  end

  defp compare(run, ctx), do: Keyword.get(ctx.opts, :compare, &Parity.compare/1).(run)

  defp other(:prowlarr), do: :native
  defp other(:native), do: :prowlarr

  defp retries(searches, retry, ctx) do
    spacing_ms = ctx.limits.retry_spacing_s * 1000

    searches
    |> Enum.with_index()
    |> Enum.map_reduce(ctx, fn
      {%{tries: [first]} = search, index}, ctx ->
        if index in retry do
          wait_until(first_ended_ms(first) + spacing_ms, ctx)
          {try, ctx} = run_try(search, ctx)
          {%{search | tries: [first | List.wrap(try)]}, ctx}
        else
          {search, ctx}
        end

      {search, _index}, ctx ->
        {search, ctx}
    end)
  end

  defp first_ended_ms(%{ended_ms: ended_ms}), do: ended_ms

  # Waits for `at` (monotonic ms), never past the deadline.
  defp wait_until(at, ctx) do
    left = min(at, ctx.deadline_at) - mono()
    if left > 0, do: Process.sleep(left)
  end

  # One try of a search through both sides, in the search's order, or nil when no indexer of the
  # set is left or the first side's spacing wait would end at the deadline or past it
  # ("Spacing" in the moduledoc).
  defp run_try(search, ctx) do
    left = for i <- ctx.indexers, not Map.has_key?(ctx.stopped, i.id), do: i.id

    with [_ | _] <- left,
         reached = reached(search.first, search.kind, left, ctx),
         true <- wait_at(reached, ctx) < ctx.deadline_at do
      tried(search, left, reached, ctx)
    else
      _no_try -> {nil, ctx}
    end
  end

  # The second side reads its reach once the first has run: a caps row the first side's fetch
  # stored tells it more than the run knew before.
  defp tried(search, left, reached, ctx) do
    second = other(search.first)
    pace(search, search.first, reached, ctx)
    started_at = DateTime.utc_now()
    {first, ctx} = spaced_side(search.first, search, left, reached, ctx)
    reached = reached(second, search.kind, left, ctx)
    pace(search, second, reached, ctx)
    {second_record, ctx} = spaced_side(second, search, left, reached, ctx)

    sides = %{search.first => first, second => second_record}
    {statuses, ctx} = after_status(started_at, ctx)
    sides = put_in(sides, [:prowlarr, :stops], sides.prowlarr.stops ++ statuses)

    {%{prowlarr: sides.prowlarr, native: sides.native, ended_ms: mono()}, ctx}
  end

  # The indexers of the try's `left` that `side` of a search of `kind` may send a request
  # (`IndexerSet.reaches?/3`), on Prowlarr's side only the mapped ones. An indexer the first side
  # stopped stays in: the second side still asks it (`run_side/4`).
  defp reached(side, kind, left, ctx) do
    mapped = Map.values(ctx.map)

    for i <- ctx.indexers,
        i.id in left,
        side == :native or i.id in mapped,
        IndexerSet.reaches?(i, kind, side),
        do: i.id
  end

  # When a side that reaches `ids` may start: now, or the latest spacing end among them.
  defp wait_at(ids, ctx),
    do: Enum.max([mono() | for(id <- ids, at = ctx.free_at[id], at != nil, do: at)])

  # Waits for the side's spacing in full, past the deadline too: only a try's first side is
  # held to the deadline (`run_try/2`). `[:cinder, :parity_run, :paced]` names the indexers the
  # side reaches, and as `waiting` those of them whose spacing still runs. The sleep reads only
  # `waiting`, so a test reads which indexers held the side back with no clock.
  defp pace(search, side, reached, ctx) do
    now = mono()
    waiting = for id <- reached, at = ctx.free_at[id], at != nil, at > now, do: id

    :telemetry.execute([:cinder, :parity_run, :paced], %{}, %{
      kind: search.kind,
      side: side,
      indexers: reached,
      waiting: waiting
    })

    wait_ms = wait_at(waiting, ctx) - mono()
    if wait_ms > 0, do: Process.sleep(wait_ms)
  end

  # Runs one side, then starts the spacing of each indexer it sent a request: on Native's side
  # every indexer whose spent requests rose, on Prowlarr's each reached one whose did, since a
  # Prowlarr request charges every mapped indexer it names (`Recorder`).
  defp spaced_side(side, search, left, reached, ctx) do
    spent = Map.new(left, &{&1, Budget.spent(ctx.budget, &1)})
    {record, ctx} = run_side(side, search, left, ctx)
    sent = for id <- left, Budget.spent(ctx.budget, id) > spent[id], do: id
    sent = if side == :native, do: sent, else: Enum.filter(sent, &(&1 in reached))
    {record, spaced(ctx, sent)}
  end

  defp spaced(ctx, ids) do
    at = mono() + ctx.limits.indexer_spacing_ms
    %{ctx | free_at: Enum.reduce(ids, ctx.free_at, &Map.put(&2, &1, at))}
  end

  defp run_side(side, search, left, ctx) do
    source = side_source(side, left, ctx)
    picks = Keyword.get(ctx.opts, :picks, &Picks.run/4)

    {result, calls, asked_ids} =
      Recorder.record(source, fn ->
        picks.(search.kind, search.target, search.opts, Recorder)
      end)

    finished_at = DateTime.utc_now()

    # Every refused indexer not stopped yet, whether its allowance refused a request of this side
    # or one sent between tries (a caps read, a link check): a spent allowance sends nothing on
    # either side, so the try records the stop and the indexer's later searches read
    # inconclusive.
    budget_stops =
      for cid <- Budget.refused(ctx.budget),
          not Map.has_key?(ctx.stopped, cid),
          do: %{indexer_id: cid, reason: :budget}

    limit_stops =
      if side == :native,
        do:
          for(
            cid <- limited(calls),
            cid in left,
            not Map.has_key?(ctx.stopped, cid),
            do: %{indexer_id: cid, reason: :rate_limited}
          ),
        else: []

    stops = Enum.uniq_by(budget_stops ++ limit_stops, & &1.indexer_id)
    ctx = stop(ctx, stops)
    record = %{calls: calls, finished_at: finished_at, result: result, stops: stops}
    # The Prowlarr ids its requests carried, which the engine reads for a rewrite (#1963).
    record = if side == :prowlarr, do: Map.put(record, :asked_ids, asked_ids), else: record
    {record, ctx}
  end

  defp side_source(:native, left, ctx), do: %{side: :native, only: left, budget: ctx.budget}

  defp side_source(:prowlarr, left, ctx) do
    pids = for {pid, cid} <- Enum.sort(ctx.map), cid in left, do: {pid, cid}
    %{side: :prowlarr, pids: pids, budget: ctx.budget}
  end

  # The configured indexers a Native call reported limited: a limit, or an HTTP 429.
  defp limited(calls) do
    for call <- calls,
        {{"native", cid}, %{outcome: outcome}} <- Rows.report(call.outcome).indexers,
        match?({:failed, {:limit, _until}}, outcome) or outcome == {:failed, {:http_status, 429}},
        uniq: true,
        do: cid
  end

  defp stop(ctx, stops),
    do: %{
      ctx
      | stopped: Enum.reduce(stops, ctx.stopped, &Map.put_new(&2, &1.indexer_id, &1.reason))
    }

  # Prowlarr's status after a search: each mapped indexer of the set newly held in a backoff
  # (`new_backoff?/3`) is stopped with `:prowlarr_failure`. Prowlarr's status gives no cause, so
  # the reason claims neither a limit nor a server error (#1979). An indexer stopped earlier in the
  # run, a budget or Native limit stop in this try included, keeps that stop's reason.
  defp after_status(started_at, ctx) do
    case ProwlarrReads.status(ctx.connection) do
      {:ok, statuses} ->
        stops =
          for status <- statuses,
              cid = Map.get(ctx.map, status.indexer_id),
              cid != nil,
              not Map.has_key?(ctx.stopped, cid),
              new_backoff?(status, started_at, ctx.before),
              uniq: true,
              do: %{indexer_id: cid, reason: :prowlarr_failure}

        {stops, %{stop(ctx, stops) | statuses: ctx.statuses ++ statuses}}

      {:error, _reason} ->
        throw_tag(:prowlarr_status)
    end
  end

  # Prowlarr lists only the indexers its backoff holds (`GetBlockedProviders` keeps a status whose
  # `DisabledTill` is ahead, at `b0b5774`). A backoff is new when a failure no earlier than the
  # second the try's first side started set it (Prowlarr writes whole seconds), or, with no
  # failure date, when the snapshot before the run held no identical entry.
  defp new_backoff?(status, started_at, before) do
    case status.most_recent_failure do
      %DateTime{} = failure ->
        not DateTime.before?(failure, DateTime.truncate(started_at, :second))

      nil ->
        status not in before
    end
  end

  defp throw_tag(tag), do: throw({__MODULE__, tag})

  # --- the opts both sides get ---

  defp search_opts(search, ctx) do
    base =
      case search.policy do
        {:title, target} -> HouseholdPolicy.for_target(target)
        {:anime, series, policy} -> HouseholdPolicy.for_target(series) ++ [anime_policy: policy]
        {:book, target} -> book_opts(target)
      end

    base
    |> Keyword.update(:release_blocklist, [], &with_twins(&1, ctx.map))
    |> Keyword.put(:now, DateTime.utc_now())
  end

  # The manual book panel's opts (`CinderWeb.BookManualSearchComponent`).
  defp book_opts(target),
    do: [
      protocols: Download.available_protocols(),
      language: target.preferred_language,
      release_blocklist: Books.blocked_release_titles(target.id)
    ]

  # Each block scoped to one source, with its twin under the other source's mapped indexer
  # added once, so both sides skip the same releases.
  defp with_twins(blocklist, map) do
    native_pids = Enum.group_by(map, &elem(&1, 1), &elem(&1, 0))

    twins =
      for {title, {source, id}} <- blocklist,
          twin <- twins(source, id, map, native_pids),
          {title, twin} not in blocklist,
          uniq: true,
          do: {title, twin}

    blocklist ++ twins
  end

  defp twins("prowlarr", pid, map, _native_pids) do
    case Map.get(map, pid) do
      nil -> []
      cid -> [{"native", cid}]
    end
  end

  defp twins("native", cid, _map, native_pids),
    do: for(pid <- Map.get(native_pids, cid, []), do: {"prowlarr", pid})

  defp twins(_source, _id, _map, _native_pids), do: []

  # --- the engine's input ---

  # Each indexer's kinds, `tvdb_search` and link check, read once after the first tries. A
  # stopped indexer, or any whose turn comes once the deadline has passed, is sent nothing more:
  # its link check is not run, which names the stop and its reason, or else the deadline (#1954).
  # A Cardigann one whose running copy runs gets the kinds and `tvdb_search` that copy holds, a
  # read that sends no request (#1939); any other, and a Cardigann one whose copy does not run,
  # keeps every kind, and its `tvdb_search` is nil (`IndexerSet.local_caps/2`).
  #
  # Each indexer the run did not stop first waits for its spacing, the deadline at most
  # ("Spacing" in the moduledoc), and its spacing starts again when these reads sent it a
  # request. A stopped one waits for nothing, since it is sent nothing (#1978). The stop is read
  # before the wait and the deadline after it, so a wait that reaches the deadline sends nothing.
  defp engine_indexers(searches, ctx) do
    fetch_opts = Keyword.get(ctx.opts, :fetch_opts, [])

    Enum.map_reduce(ctx.indexers, ctx, fn indexer, ctx ->
      unless Map.has_key?(ctx.stopped, indexer.id),
        do: wait_until(wait_at([indexer.id], ctx), ctx)

      spent = Budget.spent(ctx.budget, indexer.id)

      {caps, link_check} =
        case not_sent(indexer, ctx) do
          nil ->
            {IndexerSet.caps(indexer, Corpus.kinds(), adapter_context(indexer, ctx)),
             LinkCheck.check(indexer, searches, ctx.budget, fetch_opts)}

          reason ->
            {IndexerSet.local_caps(indexer, Corpus.kinds()), {:not_run, reason}}
        end

      sent = if Budget.spent(ctx.budget, indexer.id) > spent, do: [indexer.id], else: []

      {%{
         id: indexer.id,
         name: indexer.name,
         kinds: caps.kinds,
         tvdb_search: caps.tvdb_search,
         link_check: link_check
       }, spaced(ctx, sent)}
    end)
  end

  # Why the run sends `indexer` nothing more, or nil: its stop first, then the deadline.
  defp not_sent(indexer, ctx) do
    cond do
      Map.has_key?(ctx.stopped, indexer.id) -> {:stopped, Map.fetch!(ctx.stopped, indexer.id)}
      mono() >= ctx.deadline_at -> :deadline
      true -> nil
    end
  end

  # The adapter context Native's searches hand an indexer (`Native.search_run/2`).
  defp adapter_context(indexer, ctx),
    do: %{
      deadline_at: ctx.deadline_at,
      priority: IndexerSource.priority(),
      budget: fn -> Budget.take(ctx.budget, indexer.id) end
    }

  defp engine_run(ctx, seed, searches, engine_indexers) do
    wait_for_history(searches, ctx)
    window = window(searches)

    with {:ok, history} <- history(ctx, window) do
      {:ok,
       %{
         seed: seed,
         window: window,
         indexers: engine_indexers,
         prowlarr_map: ctx.map,
         prowlarr_implementations: ctx.implementations,
         planned: ctx.planned,
         history: history,
         statuses: ctx.statuses,
         searches: Enum.map(searches, &engine_search/1)
       }}
    end
  end

  defp engine_search(search) do
    tries = for try <- search.tries, do: %{prowlarr: try.prowlarr, native: try.native}
    Map.take(%{search | tries: tries}, [:label, :kind, :first, :target, :opts, :tries])
  end

  defp wait_for_history(searches, ctx) do
    ends = for s <- searches, try <- s.tries, try.prowlarr.calls != [], do: try.ended_ms

    with [_ | _] <- ends do
      left = Enum.max(ends) + ctx.limits.history_wait_ms - mono()
      if left > 0, do: Process.sleep(left)
    end

    :ok
  end

  # From the first call of any try to 5 s past the last side's end.
  defp window(searches) do
    sides = for s <- searches, try <- s.tries, side <- [try.prowlarr, try.native], do: side
    starts = for %{calls: [call | _]} <- sides, do: call.started_at
    ends = for side <- sides, do: side.finished_at

    case {starts, ends} do
      {[], _ends} ->
        now = DateTime.utc_now()
        {now, now}

      {starts, ends} ->
        {Enum.min(starts, DateTime), DateTime.add(Enum.max(ends, DateTime), 5, :second)}
    end
  end

  defp history(ctx, window) do
    pids = ctx.map |> Map.keys() |> Enum.sort()
    read(ProwlarrReads.history(ctx.connection, pids, window), :prowlarr_history)
  end

  defp print_spent(ctx) do
    spent =
      Enum.map_join(ctx.indexers, ", ", fn i ->
        "#{Text.safe(i.name)} (##{i.id}) #{Budget.spent(ctx.budget, i.id)}"
      end)

    ctx.print.("Requests spent: #{if spent == "", do: "none", else: spent}")
  end
end
