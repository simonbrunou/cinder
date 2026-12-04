defmodule Cinder.Health do
  @moduledoc """
  Reachability checks for the probe targets the pipeline depends on: external services (metadata
  providers, indexer, download clients, media servers, migration sources, notifiers), library
  roots and local tools. Each check resolves the configured impl behind its behaviour at check
  time and calls its `health/0`; a library root is checked by writing to it. One exception: in
  `check_all/0`, while the indexer source is the built-in one, the indexer row reads
  `IndexerState.list/1` once for its own status and the per-indexer rows under it.

  `targets/1` is the one list of targets. The `/settings` Test buttons, the `/setup` gate and the
  `/dashboard` service-health rows all read it, so a new adapter with a `health/0` is one entry
  here. Each external `health/0` keeps 3-second connect and receive timeouts; the probe timeout
  budget only guards against a probe that ignores its own.

  Every check, `check/1` included, runs its probe in a task under a timeout budget counted from
  the probe's own start. Past it, a probe that has not answered is killed and reads
  `{:error, :timeout}`, and every other probe keeps its own status. `check_all/0` and
  `check_targets/1` start all their probes at once, so a sweep's wall clock is bounded by its
  slowest probe instead of the sum of every probe's own timeout.

  The budget is 15 s. The `:cinder` env key `:health_probe_timeout_ms`, which no config sets,
  lets a test shrink it: one integer gives every probe of a check that budget, and a map from
  probe id to milliseconds gives each probe it names its own, the others keeping 15 s. The id is
  the target's `id`; in `check_all/0` it is the row's `id`, which also names the finding rows
  `stored_credentials` and `sidecar_files`.
  """
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerState
  alias Cinder.Books.Metadata
  alias Cinder.Download
  alias Cinder.Health.Target
  alias Cinder.Indexers
  alias Cinder.Library.SidecarQuarantine
  alias Cinder.LibraryKind
  alias Cinder.Settings.Registry

  # Backstop above the worst individual probe today (~12s: qBittorrent/SABnzbd's login + probe
  # round trip, or Plex's 2 video kinds × 6s) — the normal bound is each impl's own timeout, this
  # only guards against a probe that ignores its own timeout and hangs outright. Overridable via
  # `:health_probe_timeout_ms` (moduledoc) so a test can shrink the budget of the one probe meant
  # to time out instead of waiting out the real default.
  @probe_timeout_ms 15_000

  # TMDB drives discovery, requests, and the monitored-series refresh; the indexer drives every
  # search. Setup cannot finish without either.
  @service_targets [
    %Target{id: "tmdb", group: :tmdb, label: "TMDB", probe: {:env, :tmdb}, setup: :required},
    %Target{
      id: "indexer",
      group: :indexer,
      label: "Indexers",
      probe: {:env, :indexer_source},
      setup: :required,
      names_adapter: true
    }
  ]

  # Optional adoption sources: a Test button each, no dashboard row.
  @migration_targets (for source <- Registry.migration_sources() do
                        %Target{
                          id: source.key,
                          group: :migration,
                          label: source.name,
                          probe: {:migration_source, String.to_atom(source.key)},
                          dashboard: :never
                        }
                      end)

  # One client per protocol; setup needs at least one, and a disabled protocol has no row.
  @download_targets (for choice <- Registry.download_client_choices() do
                       %Target{
                         id: Atom.to_string(choice.protocol),
                         group: :download,
                         label: choice.label,
                         probe: {:download, choice.protocol},
                         setup: :any,
                         dashboard: :configured,
                         names_adapter: true
                       }
                     end)

  @server_targets [
    %Target{
      id: "media_server",
      group: :media_server,
      label: "Media server",
      probe: {:env, :media_server},
      setup: :required,
      names_adapter: true
    },
    # The media-server row asks the local Plex server, which kept answering while plex.tv stopped
    # listing it for every account (#1204). Sign-in reads the owner's account and the server's
    # share list on plex.tv, so it gets its own row.
    %Target{
      id: "plex_signin",
      group: :media_server,
      label: "Plex sign-in (owner account)",
      help:
        "Checks that plex.tv returns the owner's account and who the household server is " <>
          "shared with, for the owner's Plex token. It does not try a sign-in or show what a " <>
          "shared user sees.",
      probe: {:module, Cinder.Accounts.PlexAuth.SignInProbe},
      dashboard: :configured
    },
    %Target{
      id: "audiobook_server",
      group: :audiobook_server,
      label: "Audiobookshelf",
      probe: {:env, :audiobook_server}
    }
  ]

  # Setup needs a writable root for every kind. A missing video root shows red on the dashboard,
  # the visible signal that imports are holding; a book root has no row until it is set.
  @library_targets (for kind <- LibraryKind.all() do
                      %Target{
                        id: "#{kind}_library",
                        group: :library,
                        label: "#{LibraryKind.label(kind)} library",
                        probe: {:library, kind},
                        setup: :required,
                        dashboard: if(LibraryKind.video?(kind), do: :always, else: :configured)
                      }
                    end)

  @feature_targets [
    # `config :cinder, media_info: nil` turns ffprobe verification off on purpose: no row, not
    # red noise on an install that disabled it.
    %Target{
      id: "media_info",
      group: :library,
      label: "Media info (ffprobe)",
      probe: {:env, :media_info},
      dashboard: :configured
    },
    # Off by default: with no api_key the row stays hidden.
    %Target{
      id: "subtitles",
      group: :subtitles,
      label: "OpenSubtitles",
      probe: :subtitles,
      dashboard: :configured
    },
    %Target{
      id: "openlibrary",
      group: :books,
      label: "Open Library",
      probe: {:books_metadata, :openlibrary}
    },
    %Target{
      id: "hardcover",
      group: :books,
      label: "Hardcover",
      probe: {:books_metadata, :hardcover}
    },
    %Target{
      id: "discord",
      group: :notifications,
      label: "Discord",
      probe: {:module, Cinder.Notifier.Discord},
      dashboard: :never
    }
  ]

  # In `Registry.groups/0` order, which is the order of the Test buttons and the dashboard rows.
  @targets @service_targets ++
             @migration_targets ++
             @download_targets ++
             @server_targets ++ @library_targets ++ @feature_targets

  # Dashboard rows that report a finding rather than probe a target.
  @stored_credentials %{id: "stored_credentials", label: "Stored credentials"}
  @sidecar_files %{id: "sidecar_files", label: "Sidecar files"}

  @type status :: :ok | {:warning, term()} | {:error, term()}

  @doc """
  The probe targets in `/settings` group order, optionally filtered by field
  (`group:`, `setup:`, `dashboard:`, `names_adapter:`, `probe:` or `id:`). Pure: it reads no
  config and calls no adapter, so a page can render every Test button without touching a service.
  """
  @spec targets(keyword()) :: [Target.t()]
  def targets(filter \\ [])
  def targets([]), do: @targets

  def targets(filter) do
    Enum.filter(@targets, fn target ->
      Enum.all?(filter, fn {field, value} -> Map.fetch!(target, field) == value end)
    end)
  end

  @doc """
  Checks one target, by id, against the currently applied config. Never raises: a failure while
  resolving the adapter or inside its `health/0` is an `{:error, reason}`. A target with nothing
  wired is `{:error, :not_configured}`; an id no target has is `{:error, :unknown_target}` (the id
  comes from the client, so callers ignore it). Past the probe's timeout budget (moduledoc), the
  check is `{:error, :timeout}`, so a caller waits no longer than the budget.
  """
  @spec check(term()) :: status()
  def check(id) do
    case Enum.find(@targets, &(&1.id == id)) do
      nil -> {:error, :unknown_target}
      target -> Map.fetch!(check_targets([target]), target.id)
    end
  end

  @doc """
  Checks every dashboard target concurrently and returns a list of
  `%{id: String.t(), label: String.t(), adapter: String.t() | {:msgid, String.t()} | nil,
  status: status}` in `targets/0` order, followed by the stored-credentials and retained-sidecar
  findings. `label` is an English msgid. `adapter` names the wired module of a `names_adapter`
  target, even when its probe fails or times out, and is `nil` elsewhere. For the indexer target
  it is `{:msgid, label}`, the `indexer_source` option label of the wired module ("Prowlarr",
  "Built-in"), or `nil` for a module no option lists. A `:configured` target that is not
  configured, and a finding with nothing to report, have no row. A probe that exceeds its timeout
  budget (moduledoc) reports `{:error, :timeout}` for its row without affecting any other row.

  While the indexer source is `Cinder.Acquisition.IndexerSource.Native`, the indexer row is
  followed by one row per enabled configured indexer, `%{id: "indexer-<id>", label: name,
  adapter: nil, help: nil, status: status, indexer_state: state, definition_code: code,
  checked_at: at}`: `label` is the indexer's own name, not a msgid, `state` is its
  `IndexerState` state, `code` its entry's `definition_code` (#1791) and `at` the instant every
  state was judged at. `status` reads the state alone, never the code: `:ok` for
  `{:usable, _}`, `{:error, {:native_indexer, state, at}}` for a state the admin must act on
  (`IndexerState.needs_admin?/1`: undecryptable, not supported, a definition that no longer
  loads, credentials rejected), else `{:warning, {:native_indexer, state, at}}`, the usable
  states that carry a definition code included. `native_indexer_level/1` gives that colour. The
  rows come from the indexer probe's one state read; when that probe times out, only the indexer
  row shows, with its timeout.
  """
  def check_all do
    Enum.flat_map(concurrently(dashboard_probes()), fn
      {_row, :skip} -> []
      {row, {:expand, status, rows}} -> [Map.put(row, :status, status) | rows]
      {row, status} -> [Map.put(row, :status, status)]
    end)
  end

  @doc """
  Checks the given targets concurrently and returns a map of each target's id to its status, as
  `check/1` documents it. Each probe has its own timeout budget (moduledoc): a probe that exceeds
  it is `{:error, :timeout}` and does not hold up the others.
  Unlike `check_all/0`, it drops no target: a `:configured` target with nothing wired is
  `{:error, :not_configured}` here.
  """
  @spec check_targets([Target.t()]) :: %{String.t() => status()}
  def check_targets(targets) do
    targets
    |> Enum.map(&{&1.id, fn -> run_target(&1) end})
    |> concurrently()
    |> Map.new()
  end

  @doc """
  Every English string `targets/0` and `check_all/0` can hand the view.
  `CinderWeb.DomainLabels.known/0` registers them for translation.
  """
  def msgids,
    do:
      Enum.uniq(
        Enum.map(@targets, & &1.label) ++
          for(%Target{help: help} <- @targets, help, do: help) ++
          [@stored_credentials.label, @sidecar_files.label]
      )

  # Runs each `{key, fun}` probe in its own task, all started at once, and returns
  # `{key, status}` pairs in input order. Each probe has its own budget (`budget_ms/2`), counted
  # from its own start, which `Task.async_stream/3` cannot give: it takes one timeout for every
  # task. A probe that has not answered by then is killed and reads `{:error, :timeout}`. A raise
  # or exit inside a probe is already a status (`safely/1`).
  #
  # The tasks are awaited in deadline order, so no task is looked at after its deadline: in input
  # order, a 200 ms probe queued behind a 15 s one that answers at 5 s could answer at 2 s and
  # read its status. A reply that arrives while its task is being killed is kept.
  #
  # The tasks are linked to the caller, so any other exit takes the caller down too, unless the
  # caller traps exits, in which case that probe reads `{:error, reason}`. A trapping caller also
  # receives each task's `{:EXIT, pid, :normal}`; no caller of this module traps exits.
  defp concurrently(probes) do
    budgets = Application.get_env(:cinder, :health_probe_timeout_ms, @probe_timeout_ms)

    tasks =
      for {key, fun} <- probes do
        task = Task.async(fun)
        {key, task, System.monotonic_time(:millisecond) + budget_ms(budgets, key)}
      end

    statuses =
      tasks
      |> Enum.sort_by(fn {_key, _task, deadline} -> deadline end)
      |> Map.new(fn {_key, task, deadline} -> {task.ref, await_probe(task, deadline)} end)

    for {key, task, _deadline} <- tasks, do: {key, Map.fetch!(statuses, task.ref)}
  end

  # `:health_probe_timeout_ms` is one budget for every probe, or a map from probe id to that
  # probe's budget. An id the map lacks gets the default.
  defp budget_ms(budgets, key) when is_map(budgets),
    do: Map.get(budgets, probe_id(key), @probe_timeout_ms)

  defp budget_ms(budget, _key), do: budget

  # `check_all/0` keys each probe by its row, the other two paths by the target id.
  defp probe_id(%{id: id}), do: id
  defp probe_id(id), do: id

  defp await_probe(task, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
      {:ok, status} -> status
      nil -> {:error, :timeout}
      {:exit, reason} -> {:error, reason}
    end
  end

  # Ordered `{row, fun}` pairs: the row's id, label and adapter are known upfront (cheap, no
  # network); `fun` is a 0-arity closure that runs the probe and returns `status`, `:skip`, or
  # `{:expand, status, rows}` for the built-in source's indexer row (`dashboard_rows/1`).
  # `check_all/0` fans these out through `concurrently/1`.
  defp dashboard_probes do
    for(
      %Target{dashboard: policy} = target <- @targets,
      policy != :never,
      do:
        {row(target.id, target.label, adapter_name(target), target.help),
         fn -> dashboard_rows(target) end}
    ) ++
      [
        {row(@stored_credentials.id, @stored_credentials.label, nil, nil), &stored_credentials/0},
        {row(@sidecar_files.id, @sidecar_files.label, nil, nil), &sidecar_files/0}
      ]
  end

  defp row(id, label, adapter, help), do: %{id: id, label: label, adapter: adapter, help: help}

  # While the indexer source is Native, its row expands into one row per enabled configured
  # indexer, right under it, all from one read of `IndexerState.list/1` (#1657, #1619 point 13).
  # A disabled indexer gets no row.
  defp dashboard_rows(%Target{id: "indexer", probe: probe} = target) do
    case safely(fn -> resolve(probe) end) do
      {:ok, Native} -> safely(&native_rows/0)
      _other -> dashboard_status(target)
    end
  end

  defp dashboard_rows(target), do: dashboard_status(target)

  # The source row and every per-indexer row judge the states at one reading of Native's clock,
  # and carry it, so each text counts its waits and dates from the instant its state was judged.
  defp native_rows do
    now = Native.now()
    entries = IndexerState.list(now)

    {:expand, IndexerState.health(entries, now),
     for(%{enabled: true} = e <- entries, do: native_row(e, now))}
  end

  # A per-indexer row: its label is the indexer's name, never a msgid, and `indexer_state` and
  # `checked_at` hold the state its detail line reads and the instant it was judged at, green
  # rows included; `definition_code` is the entry's, which the dashboard words beside a wait.
  # Red when `IndexerState.needs_admin?/1` holds, green for `{:usable, _}`, and yellow for every
  # other state, the usable states that carry a definition code included.
  defp native_row(%{id: id, name: name, state: state, definition_code: code}, now) do
    row("indexer-#{id}", name, nil, nil)
    |> Map.merge(%{
      status: native_status(state, now),
      indexer_state: state,
      definition_code: code,
      checked_at: now
    })
  end

  defp native_status(state, now) do
    case native_indexer_level(state) do
      :ok -> :ok
      level -> {level, {:native_indexer, state, now}}
    end
  end

  @doc """
  The colour of a configured indexer's `IndexerState` state, which the dashboard's per-indexer
  rows and the indexers table in `/settings` (#1660) both show: `:ok` for `{:usable, _}`,
  `:error` for a state `IndexerState.needs_admin?/1` holds, else `:warning`. The usable states
  that carry a definition code (an update held, a definition removed or replaced upstream) read
  `:warning`, as does a state neither names.
  """
  @spec native_indexer_level(term()) :: :ok | :warning | :error
  def native_indexer_level({:usable, _at}), do: :ok

  def native_indexer_level(state),
    do: if(IndexerState.needs_admin?(state), do: :error, else: :warning)

  defp dashboard_status(%Target{dashboard: policy} = target) do
    case run_target(target) do
      {:error, :not_configured} when policy == :configured -> :skip
      status -> status
    end
  end

  # Resolved before the probe runs, so the row names the wired adapter even when its probe times
  # out. Resolving a `names_adapter` target only reads config.
  defp adapter_name(%Target{names_adapter: false}), do: nil

  # The indexer source's option label, an English msgid the view translates (#1623 point 8); a
  # module no option lists, such as the test mock, has none.
  defp adapter_name(%Target{probe: {:env, :indexer_source} = probe}) do
    with {:ok, mod} <- safely(fn -> resolve(probe) end),
         label when is_binary(label) <- Registry.indexer_source_label(mod) do
      {:msgid, label}
    else
      _none -> nil
    end
  end

  defp adapter_name(%Target{probe: probe}) do
    case safely(fn -> resolve(probe) end) do
      {:ok, mod} -> short(mod)
      _not_configured -> nil
    end
  end

  # Resolution runs inside `safely/1` too: it calls into config and, for the books providers,
  # into each adapter's `Cinder.Books.Metadata.provider/0`.
  defp run_target(%Target{probe: probe}) do
    case safely(fn -> resolve(probe) end) do
      {:ok, mod} -> run(mod)
      {:path, path} -> library_writable(path)
      {:error, _reason} = error -> error
    end
  end

  defp resolve({:env, key}), do: present(Application.get_env(:cinder, key))
  defp resolve({:module, mod}), do: {:ok, mod}
  defp resolve({:download, protocol}), do: found(Download.client_for(protocol))

  defp resolve({:migration_source, source}),
    do: found(Map.fetch(Application.fetch_env!(:cinder, :migration_sources), source))

  defp resolve({:books_metadata, provider}),
    do: present(Enum.find(Metadata.providers(), &(&1.provider() == provider)))

  defp resolve({:library, kind}) do
    case Cinder.Settings.configured_library_path(kind) do
      nil -> {:error, :not_configured}
      path -> {:path, path}
    end
  end

  defp resolve(:subtitles) do
    provider = Application.get_env(:cinder, :subtitles_provider)

    case provider && Application.get_env(:cinder, provider, [])[:api_key] do
      blank when blank in [nil, false, ""] -> {:error, :not_configured}
      _api_key -> {:ok, provider}
    end
  end

  defp present(nil), do: {:error, :not_configured}
  defp present(mod), do: {:ok, mod}

  defp found({:ok, mod}), do: {:ok, mod}
  defp found(:error), do: {:error, :not_configured}

  # A stored secret that can't be decrypted (SECRET_KEY_BASE changed) is skipped at load, so every
  # service row above can read green while the pipeline is actually credential-less. Surface it as
  # its own red row naming the count; skip the row entirely when every secret decodes. Reads the
  # DB, so it goes through `safely/1` — a checkout failure (or anything else) degrades to "no
  # finding" rather than taking the whole panel down.
  #
  # This runs inside the same `Task.async_stream/3` sweep as every other probe, not inline in the
  # caller. `Cinder.Repo`'s Ecto SQL Sandbox ownership (via `DBConnection.Ownership`) resolves the
  # checked-out connection through the `$callers` process-dictionary chain that `Task` sets on the
  # spawned process — the same mechanism Mox's private mode already relies on for `run/1`'s
  # network probes — so no sandbox allowance is needed here.
  #
  # A configured indexer whose secrets do not decrypt counts too, enabled or not (#1620 point 7):
  # the row names the settings secrets, the indexers, or both counts.
  defp stored_credentials do
    settings = count(safely(fn -> Cinder.Settings.undecryptable_secret_keys() end))
    indexers = count(safely(fn -> Enum.reject(Indexers.list(), & &1.secrets_readable) end))

    case {settings, indexers} do
      {0, 0} -> :skip
      {settings, 0} -> {:error, {:undecryptable_secrets, settings}}
      {0, indexers} -> {:error, {:undecryptable_indexer_secrets, indexers}}
      {settings, indexers} -> {:error, {:undecryptable_secrets, settings, indexers}}
    end
  end

  defp count(list) when is_list(list), do: length(list)
  defp count(_error), do: 0

  # Issue #585: `Cinder.Library.Sidecars` retains a sidecar it can't prove it owns by renaming it
  # to an unguessable `.cinder-sidecar-quarantine-*` name and logging it, but nothing sweeps that
  # prefix and the log line is the only trace. `PathPolicy.walk/2` hard-caps at 100_000 entries
  # and this probe runs on every `/dashboard` mount via `start_async`, so it can't recover those
  # paths by walking the library — it only reads what `SidecarQuarantine.record/3` recorded at
  # the moment retention happened. Reads the DB, so — like `stored_credentials/0` — it goes
  # through `safely/1` and degrades to `:skip` on anything unexpected rather than taking the panel
  # down.
  defp sidecar_files do
    case safely(fn -> SidecarQuarantine.list_present() end) do
      [] ->
        :skip

      rows when is_list(rows) ->
        {:warning, {:retained_sidecars, Enum.map(rows, & &1.path)}}

      _error ->
        :skip
    end
  end

  # Probes run inside a LiveView async task or event handler, so a misbehaving impl must degrade
  # to a red row rather than take the page down. `catch` covers exits/throws (e.g. a
  # pool-checkout timeout deep in the HTTP stack) that `rescue` would miss.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, e}
  catch
    kind, value -> {:error, {kind, value}}
  end

  defp run(mod) do
    safely(fn ->
      case mod.health() do
        :ok -> :ok
        {:warning, _} = warning -> warning
        {:error, _} = err -> err
      end
    end)
  end

  # The library import target isn't a behaviour with health/0; "reachable" means the
  # configured path is writable. `mkdir_p` alone doesn't prove that: it's a no-op on an
  # existing directory, so a read-only mount or a Docker UID/GID mismatch reports healthy
  # while every import then fails. Actually create and remove a uniquely named, disposable
  # entry through the same Filesystem behaviour the import uses (mockable in tests).
  defp library_writable(path) do
    safely(fn ->
      fs = Application.fetch_env!(:cinder, :filesystem)
      probe = Path.join(path, ".cinder-health-probe-#{System.unique_integer([:positive])}")

      with :ok <- fs.mkdir_p(path), do: write_probe(fs, probe)
    end)
  end

  defp write_probe(fs, probe) do
    case fs.write_exclusive(probe, "") do
      :ok ->
        fs.rm(probe)
        :ok

      # The one error where the file under the probe name is not ours to remove.
      {:error, :eexist} = error ->
        error

      # `Disk.write_exclusive/2` can fail after its `O_EXCL` create: a later write, fsync or
      # parent-sync error, or a mergerfs `:effect_committed` hold, keeps the file. Remove the
      # name, or each failing check leaves another probe in the library root (#995). After an
      # error before the create, the removal finds nothing. The check reports the create's
      # error whatever the removal returns.
      {:error, _reason} = error ->
        fs.rm(probe)
        error
    end
  end

  defp short(mod), do: mod |> Module.split() |> List.last()
end
