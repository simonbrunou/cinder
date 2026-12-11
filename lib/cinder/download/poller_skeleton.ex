defmodule Cinder.Download.PollerSkeleton do
  @moduledoc """
  Shared GenServer skeleton for the household's periodic background workers. Every tick
  re-derives its work from the DB/filesystem and reschedules itself, so a worker recovers
  cleanly after a crash. A restart loses what the process keeps in its own memory, such as the
  stateful flavour's throttled warnings and search holds below.
  This injects that identical lifecycle
  (`start_link`/`poll`/`init`/`handle_*`/`schedule`/`config_interval`) plus the per-unit
  `isolate/2` guard.

  Two flavours, selected by `:stateful`:

  - The pipeline pollers (`Cinder.Download.Poller`, `Cinder.Download.TvPoller`,
    `Cinder.Download.BookPoller`) use `stateful: true` (the default): a `do_poll/1` pass
    receiving the state, and `warn_throttled/2`. The failure budget and what a failure does
    stay with each pipeline: `TvPoller` and `BookPoller` each define their own `@max_attempts`,
    and the movie poller hands both to `Cinder.Catalog.MovieLifecycle`.

    A stateful poller also gets the search backoff unless it passes `search_backoff: false`:
    `search_due?/2`, and a `search_retry_after` state key that `init/1` takes from the
    `search_retry_after:` start option, else from the module's `@search_retry_after`. The
    movie and TV pollers have it. `BookPoller` passes `search_backoff: false`, since it has no
    search pass, and so declares no `@search_retry_after` and gets neither. The stateless
    flavour never has the backoff and ignores the option.

        @default_interval 5_000
        @search_retry_after 60
        use Cinder.Download.PollerSkeleton, log_prefix: "tv poller"

        @default_interval 5_000
        use Cinder.Download.PollerSkeleton, log_prefix: "book poller", search_backoff: false

    A poller with the backoff also gets the search hold, for a search that reached no indexer:
    `{:indexers_backing_off, retry_at}` (every indexer that could take a query was skipped) or
    `:no_indexers` (none enabled). `hold_search/2` tells the caller to skip its strike or
    attempt. It holds the units until `retry_at`, or for 60 s from the hold when `retry_at` is
    not in the future by then. After `:no_indexers` it holds them for the `no_indexers_hold:`
    start option's seconds (default 60). `search_hold_end/3` gives each end.
    `reject_held_searches/1` drops the held units from a search pass. The holds live in the
    poller process's dictionary, beside `warn_throttled/2`'s keys, so a restart forgets them and
    each held unit is searched once more.

  - The slow sweeps (`Cinder.Catalog.Refresher`, `Cinder.Subtitles.Sweeper`) use
    `stateful: false`: a no-arg `do_poll/0` pass, no backoff, and an `:infinity`
    `poll/1` call timeout — a pass can issue many external calls (1 + N TMDB fetches,
    or a whole library of subtitle lookups) and exceed the default 5s call timeout.

        @default_interval :timer.hours(12)
        use Cinder.Download.PollerSkeleton, log_prefix: "refresher", stateful: false

  Both flavours stamp their completion time into `:persistent_term` after each pass,
  exposed non-blocking via `status/0`. The stamp is VM-global, so it survives a crash but is
  *not* per-test isolated: a test that runs `poll/1` should erase `{module, :last_run}`. The
  stateless flavour's `status/0` feeds the `/activity` sweeps view (`Cinder.Jobs`); the
  stateful flavour's feeds `/healthz` (`CinderWeb.HealthController`).

  A stateless worker can also keep its passes in a store that outlives a restart of the VM,
  by passing `pass_log:`, a `Cinder.Download.PollerSkeleton.PassLog` module. `first_interval:`,
  which sets the first delay of a worker without a pass log, is then the `floor` of `first_delay/4`
  instead, and the macro refuses `pass_log:` without it. `Cinder.Subtitles.Sweeper` does this,
  with `Cinder.Subtitles.SweepRun` (#2115). Each pass, scheduled or through `poll/1`, tries
  to store its start before it runs and its start and finish once it returns. When the worker
  starts, it reads the store once, puts the stored finish into the `{module, :last_run}` stamp
  when the stamp is empty, and arms its first pass after `first_delay/4`. At that arm and at each
  arm after a scheduled pass, it puts the time plus the delay it arms into `{module, :next_run}`,
  which `status/0` returns as `next_run_at` (#2130); a test that starts the worker erases it too.
  A `poll/1` pass arms nothing and leaves that stamp as it was. A store call that
  raises, throws or exits logs a warning and the worker carries on; a failed read counts as
  no stored pass. The start options `:pass_log` and `:schedule` (a 2-arity function given the
  delay in ms and `:poll`) let a test swap the store and see each delay the worker arms.

  The stateful flavour also records its tick in flight in `Cinder.Download.PollerProgress`:
  `run/1` flags the tick from its start to its end, and `isolate/2` stamps progress as each unit
  starts and finishes, nested and raising units included. `/healthz` judges a tick in flight by
  that progress (unhealthy after 10 minutes with none), and an idle poller by its last tick
  (unhealthy once it ended more than 3 intervals ago). `init/1` clears the in-flight state on
  every (re)start, so a poller killed mid-tick falls back to the idle rule. A test that erases
  `{module, :last_run}` and `{module, :started_at}` for `/healthz` also calls
  `PollerProgress.reset/1`.

  The interval is module config (`config :cinder, <module>, interval: <ms>`), not a
  `/settings` field — there's no string→int coercion seam there.
  """
  alias Cinder.Download.PollerProgress
  alias Cinder.Download.PollerSkeleton.PassLog

  require Logger

  # How long a search hold lasts when every indexer was skipped and the search's `retry_at` is
  # not in the future by the time the poller holds the units (#2108).
  @stale_backoff_hold_s 60

  @doc """
  When the search hold for a search that answered `reason` ends, read at `now`, or `nil` for
  any other `reason`, which gets no hold.

  - `{:indexers_backing_off, retry_at}`: `retry_at` when it is after `now`, else 60 s after
    `now`. An anime search runs its queries one after another, so the `retry_at` of a query the
    deadline cut early in it can pass before the search returns.
  - `:no_indexers`: `no_indexers_hold` seconds after `now`, `now` itself for 0.
  """
  @spec search_hold_end(term(), DateTime.t(), non_neg_integer()) :: DateTime.t() | nil
  def search_hold_end({:indexers_backing_off, %DateTime{} = retry_at}, now, _no_indexers_hold) do
    if DateTime.compare(retry_at, now) == :gt,
      do: retry_at,
      else: DateTime.add(now, @stale_backoff_hold_s, :second)
  end

  def search_hold_end(:no_indexers, now, no_indexers_hold),
    do: DateTime.add(now, no_indexers_hold, :second)

  def search_hold_end(_reason, _now, _no_indexers_hold), do: nil

  # How soon after a pass started a worker with a pass log runs again when that pass never
  # returned, as when a deploy cut it short (#2115).
  @cut_pass_retry :timer.hours(1)

  @doc """
  The first delay, in ms, that a worker with a pass log arms after it starts, read at `now`
  (#2115). The first pass is due at the later of the stored finish plus `interval` and the stored
  start plus 1 hour, and at `now` when `pass` is `nil` or holds neither time. The delay is the time
  left until then, at most `interval`, and at least `floor` when `interval` is longer.
  """
  @spec first_delay(PassLog.pass() | nil, DateTime.t(), pos_integer(), non_neg_integer()) ::
          non_neg_integer()
  def first_delay(pass, now, interval, floor) do
    due =
      [
        pass_time(pass, :finished_at, interval),
        pass_time(pass, :started_at, @cut_pass_retry)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> now end)

    min(interval, max(floor, DateTime.diff(due, now, :millisecond)))
  end

  defp pass_time(%{} = pass, key, after_ms) do
    case Map.get(pass, key) do
      %DateTime{} = at -> DateTime.add(at, after_ms, :millisecond)
      nil -> nil
    end
  end

  defp pass_time(nil, _key, _after_ms), do: nil

  defmacro __using__(opts) do
    prefix = Keyword.fetch!(opts, :log_prefix)
    stateful = Keyword.get(opts, :stateful, true)
    first_interval = Keyword.get(opts, :first_interval)
    search_backoff = Keyword.get(opts, :search_backoff, true)
    pass_log = Keyword.get(opts, :pass_log)

    if pass_log && (stateful || is_nil(first_interval)) do
      raise ArgumentError, "pass_log: needs stateful: false and a first_interval:"
    end

    # Only a stateful poller's tick is judged by /healthz, so only its units record progress.
    mark_progress =
      if stateful,
        do: quote(do: PollerProgress.mark(__MODULE__)),
        else: :ok

    # Chosen here, at expansion, so a poller without the backoff never reads
    # `@search_retry_after` and never defines `search_due?/2` (skip-name-check: the quote below
    # defines it in each poller with the backoff).
    {search_state, search_backoff_defs} =
      if search_backoff do
        {quote do
           # Beside the holds it times, in the process dictionary, since the hold helper below
           # runs deep in a search unit, where the state does not reach.
           Process.put(:no_indexers_hold, Keyword.get(opts, :no_indexers_hold, 60))
           %{search_retry_after: Keyword.get(opts, :search_retry_after, @search_retry_after)}
         end,
         quote do
           # Fresh units (search_attempts == 0) attempt immediately; failed ones back off to once
           # per `retry_after` seconds (external services — don't hammer). retry_after 0 (test) =
           # all due.
           defp search_due?(_unit, 0), do: true
           defp search_due?(%{search_attempts: 0}, _retry_after), do: true

           defp search_due?(unit, retry_after),
             do: DateTime.diff(DateTime.utc_now(), unit.updated_at) >= retry_after

           # The units of this search pass that no search hold covers. It also drops each hold
           # that has ended and each hold of a unit no longer in the pass, so the map stays
           # bounded by the pass.
           defp reject_held_searches(units) do
             now = DateTime.utc_now()
             in_pass = MapSet.new(units, & &1.id)

             holds =
               :search_holds
               |> Process.get(%{})
               |> Map.filter(fn {id, until} ->
                 MapSet.member?(in_pass, id) and DateTime.compare(now, until) == :lt
               end)

             Process.put(:search_holds, holds)
             Enum.reject(units, &Map.has_key?(holds, &1.id))
           end

           # Whether `reason` is a search that reached no indexer: every indexer that could take a
           # query was skipped (`{:indexers_backing_off, retry_at}`), or none is enabled. Such a
           # search costs the units `ids` no strike and no attempt, so the caller skips its
           # failure write when this returns true. Each unit is then held until the end
           # `Cinder.Download.PollerSkeleton.search_hold_end/3` gives. An end that is not in the
           # future, as `no_indexers_hold: 0` gives, holds nothing, so the hold keeps no later
           # tick from searching the unit.
           defp hold_search(ids, reason) do
             now = DateTime.utc_now()

             case unquote(__MODULE__).search_hold_end(
                    reason,
                    now,
                    Process.get(:no_indexers_hold)
                  ) do
               nil ->
                 false

               until ->
                 if DateTime.compare(now, until) == :lt do
                   holds = Process.get(:search_holds, %{})
                   Process.put(:search_holds, Map.merge(holds, Map.new(ids, &{&1, until})))
                 end

                 true
             end
           end
         end}
      else
        {quote(do: %{}), nil}
      end

    lifecycle =
      if stateful do
        quote do
          # A per-tick condition (a full disk) warns at most once per this window instead of every
          # tick. Deduped in the long-lived poller process dictionary (see warn_throttled/2).
          @warn_throttle_ms :timer.minutes(10)

          @doc "Runs one poll pass synchronously. The scheduled timer path is asynchronous."
          def poll(server \\ __MODULE__), do: GenServer.call(server, :poll, :infinity)

          @doc """
          Non-blocking health snapshot for `CinderWeb.HealthController`. Reads `:persistent_term`
          and `Cinder.Download.PollerProgress` (never the busy worker process), so it returns
          instantly even mid-tick. `last_run_at` is `nil` until the first tick completes;
          `started_at` is stamped in `init/1`, so a worker that wedges or crash-loops before ever
          completing a tick still has a start time the controller can bound against (rather than
          reporting healthy forever). `tick_in_flight?` is true from a tick's start to its end, and
          `last_progress_at` is then the `PollerProgress.now_ms/0` stamp of its last progress
          (`nil` while idle).
          """
          def status do
            # The in-flight state first: a tick writes `:last_run` before it clears the flag, so a
            # reader that sees the tick idle reads that tick's `:last_run` below.
            progress = PollerProgress.read(__MODULE__)

            %{
              module: __MODULE__,
              last_run_at: :persistent_term.get({__MODULE__, :last_run}, nil),
              started_at: :persistent_term.get({__MODULE__, :started_at}, nil),
              tick_in_flight?: progress.in_flight?,
              last_progress_at: progress.progress_at,
              interval: config_interval()
            }
          end

          @impl true
          def init(opts) do
            interval = Keyword.get(opts, :interval, config_interval())
            search = unquote(search_state)
            # Stamp the (re)start time so /healthz can catch a first tick that never completes. A
            # supervisor restart re-runs init and re-stamps, giving each fresh worker its own
            # first-tick grace window.
            :persistent_term.put({__MODULE__, :started_at}, DateTime.utc_now())
            # A process killed mid-tick never cleared its in-flight flag: drop it, so /healthz
            # judges this fresh worker by the idle rule until its own first tick starts.
            PollerProgress.reset(__MODULE__)
            {:ok, Map.put(search, :interval, interval), {:continue, :schedule}}
          end

          # Time-throttled Logger.warning keyed by an arbitrary term, deduped in the (long-lived)
          # poller process dictionary so a per-tick condition warns at most once per
          # @warn_throttle_ms instead of every tick. Resets on a crash/restart — fine for a warning.
          defp warn_throttled(key, message) do
            now = System.monotonic_time(:millisecond)
            last = Process.get({:warn_throttled, key})

            if is_nil(last) or now - last >= @warn_throttle_ms do
              Process.put({:warn_throttled, key}, now)
              Logger.warning(message)
            end

            :ok
          end

          @impl true
          def handle_info(:poll, state) do
            run(state)
            schedule(state.interval)
            {:noreply, state}
          end

          @impl true
          def handle_call(:poll, _from, state) do
            run(state)
            {:reply, :ok, state}
          end

          # Flag the tick in flight, then stamp completion, so the status (and /healthz) can see
          # both without calling the busy process. `:last_run` goes before the flag clears (see
          # `status/0` above; skip-name-check: this quote defines it in each poller). A raise
          # here would still crash-loop the GenServer — do_poll/1 is expected to isolate its own
          # units (and preamble) so this only ever sees a genuinely successful tick; the
          # restart's init clears the flag the crash left.
          defp run(state) do
            PollerProgress.tick_started(__MODULE__)
            result = emit_tick(fn -> do_poll(state) end)
            :persistent_term.put({__MODULE__, :last_run}, DateTime.utc_now())
            PollerProgress.tick_finished(__MODULE__)
            result
          end

          unquote(search_backoff_defs)
        end
      else
        if pass_log,
          do: pass_log_lifecycle(prefix, pass_log, first_interval),
          else: stateless_lifecycle()
      end

    # A worker with a pass log arms its passes through its `:schedule` option and its first pass
    # from the stored times instead (#2115).
    continue_def =
      unless pass_log do
        quote do
          @impl true
          def handle_continue(:schedule, state) do
            schedule(unquote(first_interval) || state.interval)
            {:noreply, state}
          end

          defp schedule(interval), do: Process.send_after(self(), :poll, interval)
        end
      end

    quote do
      use GenServer

      require Logger

      def start_link(opts \\ []) do
        GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
      end

      unquote(lifecycle)

      unquote(continue_def)

      # Per-unit isolation: an unexpected raise OR exit (e.g. a DBConnection checkout timeout under
      # two-poller write contention — not rescue-able) skips that one unit (leaving it for next-tick
      # retry) instead of crashing the whole tick.
      # Full Exception.format (message + stacktrace) so an intermittent failure names its
      # call site from a single occurrence (issue #139).
      # The stateful flavour stamps progress as each unit starts and finishes, raise or not, so
      # /healthz reads a long tick that keeps moving as healthy (Cinder.Download.PollerProgress).
      defp isolate(label, fun) do
        unquote(mark_progress)
        fun.()
      rescue
        e ->
          Logger.error(
            "#{unquote(prefix)} skipped #{label}: #{Exception.format(:error, e, __STACKTRACE__)}"
          )
      catch
        kind, value ->
          Logger.error(
            "#{unquote(prefix)} skipped #{label}: #{Exception.format(kind, value, __STACKTRACE__)}"
          )
      after
        unquote(mark_progress)
      end

      # `[:cinder, :poller, :tick]` fires once per tick, scheduled or through the synchronous
      # `poll/1` test path (skip-name-check: the quote above defines it in each poller), timing
      # the whole do_poll pass — never inside it, so instrumentation can't drift as either
      # flavor's pass grows.
      defp emit_tick(fun) do
        started_at = System.monotonic_time()
        result = fun.()

        :telemetry.execute(
          [:cinder, :poller, :tick],
          %{duration: System.monotonic_time() - started_at},
          %{poller: __MODULE__}
        )

        result
      end

      defp config_interval do
        :cinder
        |> Application.get_env(__MODULE__, [])
        |> Keyword.get(:interval, @default_interval)
      end
    end
  end

  defp stateless_lifecycle do
    quote do
      @doc "Runs one pass synchronously (tests). The scheduled timer path is asynchronous."
      def poll(server \\ __MODULE__), do: GenServer.call(server, :poll, :infinity)

      @doc """
      Non-blocking last-run + schedule snapshot for the activity view. Reads
      `:persistent_term` (never the busy worker process), so it returns instantly even mid-
      sweep. `last_run_at` is `nil` until the first pass completes.
      """
      def status do
        %{
          module: __MODULE__,
          last_run_at: :persistent_term.get({__MODULE__, :last_run}, nil),
          interval: config_interval()
        }
      end

      @impl true
      def init(opts) do
        interval = Keyword.get(opts, :interval, config_interval())
        {:ok, %{interval: interval}, {:continue, :schedule}}
      end

      @impl true
      def handle_info(:poll, state) do
        run()
        schedule(state.interval)
        {:noreply, state}
      end

      @impl true
      def handle_call(:poll, _from, state) do
        run()
        {:reply, :ok, state}
      end

      # Stamp completion so the status can show "last run" without calling the busy process.
      defp run do
        result = emit_tick(fn -> do_poll() end)
        :persistent_term.put({__MODULE__, :last_run}, DateTime.utc_now())
        result
      end
    end
  end

  # The stateless flavour with a pass log (#2115): each pass tries to store its start and finish,
  # and the first pass after a start is armed from the stored times by `first_delay/4`.
  defp pass_log_lifecycle(prefix, pass_log, floor) do
    quote do
      @doc "Runs one pass synchronously. The scheduled timer path is asynchronous."
      def poll(server \\ __MODULE__), do: GenServer.call(server, :poll, :infinity)

      @doc """
      Non-blocking last-run + schedule snapshot for the activity view. Reads `:persistent_term`
      (never the busy worker process), so it returns instantly even mid-sweep. `last_run_at` is
      the end of the last pass that returned in this VM, or else the finish the worker read from
      its pass log when it started, and `nil` until one of those exists. `next_run_at` is the
      time of the last arm plus the delay it handed the `:schedule` option (#2130), and `nil`
      until a worker first arms a pass in this VM. A `poll/1` pass arms nothing and leaves it as
      it was, and so does a scheduled pass until it returns and arms the next one.
      """
      def status do
        %{
          module: __MODULE__,
          last_run_at: :persistent_term.get({__MODULE__, :last_run}, nil),
          next_run_at: :persistent_term.get({__MODULE__, :next_run}, nil),
          interval: config_interval()
        }
      end

      # Options, for tests: `:pass_log` (the store, default the `pass_log:` module) and
      # `:schedule` (a 2-arity function given the delay in ms and the message to send the worker
      # then).
      @impl true
      def init(opts) do
        state = %{
          interval: Keyword.get(opts, :interval, config_interval()),
          pass_log: Keyword.get(opts, :pass_log, unquote(pass_log)),
          schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &2, &1))
        }

        {:ok, state, {:continue, :schedule}}
      end

      # The read sits here rather than in init/1, so PollerSupervisor's start of the later
      # workers never waits on it.
      @impl true
      def handle_continue(:schedule, state) do
        pass = pass_log_call(state, :load, [])
        unquote(__MODULE__).stamp_stored_finish(__MODULE__, pass)
        now = DateTime.utc_now()
        delay = unquote(__MODULE__).first_delay(pass, now, state.interval, unquote(floor))
        unquote(__MODULE__).arm(__MODULE__, state.schedule, delay, now)
        {:noreply, state}
      end

      @impl true
      def handle_info(:poll, state) do
        run(state)
        unquote(__MODULE__).arm(__MODULE__, state.schedule, state.interval, DateTime.utc_now())
        {:noreply, state}
      end

      @impl true
      def handle_call(:poll, _from, state) do
        run(state)
        {:reply, :ok, state}
      end

      # Tries to store the start, then stamps the finish and tries to store it. A pass that raises
      # stores no finish and crashes the worker, as without a pass log; its stored start then
      # counts in the first delay that the restart arms (first_delay/4).
      defp run(state) do
        started_at = DateTime.truncate(DateTime.utc_now(), :second)
        pass_log_call(state, :record_start, [started_at])
        result = emit_tick(fn -> do_poll() end)
        finished_at = DateTime.truncate(DateTime.utc_now(), :second)
        :persistent_term.put({__MODULE__, :last_run}, finished_at)
        pass_log_call(state, :record_finish, [started_at, finished_at])
        result
      end

      defp pass_log_call(state, fun, args),
        do: unquote(__MODULE__).call_pass_log(unquote(prefix), state.pass_log, fun, args)
    end
  end

  @doc false
  # The guard around each pass log call of a worker with a pass log (#2115): a call that raises,
  # throws or exits logs a warning and returns nil, so a broken store never stops the worker, and
  # a failed read counts as no stored pass.
  def call_pass_log(prefix, pass_log, fun, args) do
    apply(pass_log, fun, args)
  rescue
    e ->
      Logger.warning(
        "#{prefix} pass log #{fun} failed: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      nil
  catch
    kind, value ->
      Logger.warning(
        "#{prefix} pass log #{fun} failed: " <> Exception.format(kind, value, __STACKTRACE__)
      )

      nil
  end

  @doc false
  # Puts a stored finish into `module`'s `:last_run` stamp at start (#2115). A stamp already set
  # is this VM's own, at least as new as the stored finish, so the stored one fills only an empty
  # stamp.
  def stamp_stored_finish(module, %{finished_at: %DateTime{} = finished_at}) do
    unless :persistent_term.get({module, :last_run}, nil),
      do: :persistent_term.put({module, :last_run}, finished_at)

    :ok
  end

  def stamp_stored_finish(_module, _pass), do: :ok

  @doc false
  # Puts `now` plus `delay` into `module`'s `:next_run` stamp for its `status/0` (#2130), then hands
  # `delay` and `:poll` to the worker's `:schedule` option. Each arm overwrites the stamp, a
  # previous worker process's included.
  def arm(module, schedule, delay, now) do
    :persistent_term.put({module, :next_run}, DateTime.add(now, delay, :millisecond))
    schedule.(delay, :poll)
  end
end
