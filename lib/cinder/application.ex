defmodule Cinder.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # Before any child starts, so the `Last message:` line of a LiveView crash report runs a form's
    # fields through `:filter_parameters` (#1851).
    :ok = CinderWeb.CrashReportFilter.install()
    :ok = Cinder.Mailer.limit_gen_smtp_logs()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Cinder.Supervisor]
    result = Supervisor.start_link(children(), opts)

    # ponytail: best-effort log, wrapped so a DB hiccup at boot can't crash start/2. The test env
    # turns it off (config/test.exs).
    if Application.get_env(:cinder, :warn_unprotected_at_boot, true) do
      try do
        warn_if_unprotected()
      rescue
        _ -> :ok
      end
    end

    result
  end

  @doc false
  # Cinder.Supervisor's children in start order. Public only so a test can read the order.
  def children do
    [
      # Serializes bounded `df` ports and holds the circuit open if SIGKILL cannot reap one.
      Cinder.Disk.CommandProbe,
      CinderWeb.Telemetry
    ] ++
      repo_watch_children() ++
      [
        Cinder.Repo,
        {Ecto.Migrator,
         repos: Application.fetch_env!(:cinder, :ecto_repos),
         skip: skip_migrations?(),
         migrator: &run_migrations/3},
        {Phoenix.PubSub, name: Cinder.PubSub},
        # Owns cancellable outbound HTTP requests so wall-clock deadlines never link-crash callers.
        {Task.Supervisor, name: Cinder.HTTPPolicy.TaskSupervisor},
        # Owns the built-in indexer source's per-indexer searches, each under a heap cap, so a
        # search past its deadline or its heap is killed without touching the caller.
        {Task.Supervisor, name: Cinder.Acquisition.IndexerSource.Native.TaskSupervisor},
        # One request at a time to each configured indexer, spaced 2 s apart, manual searches
        # first (#1655). A search process that dies holding a slot frees it. The carry, started
        # first, keeps each indexer's holder and spacing across a restart of the lease, but not
        # its waiters (#1771).
        Cinder.Acquisition.IndexerSource.Native.Lease.Carry,
        Cinder.Acquisition.IndexerSource.Native.Lease,
        # Owns each per-indexer Test a page starts, so closing the page does not cancel it, and
        # the runner that holds each running Test's mark (#1660).
        {Task.Supervisor,
         name: Cinder.Acquisition.IndexerSource.Native.TestRunner.TaskSupervisor},
        Cinder.Acquisition.IndexerSource.Native.TestRunner,
        # Owns each commit of the Import from Prowlarr dialog, so a closed page never cuts an
        # import between its writes (#1852).
        {Task.Supervisor, name: Cinder.Indexers.ProwlarrImport.TaskSupervisor},
        # Owns notifier deliveries so a slow transport (e.g. SMTP) runs off the emitting pipeline's
        # critical path instead of wedging a poller tick (Cinder.Notifier.Dispatcher).
        {Task.Supervisor, name: Cinder.Notifier.TaskSupervisor},
        # Owns bounded directory walks and counts the ones a wedged mount keeps stuck, so a walk
        # past its deadline returns {:error, :timeout} instead of freezing its caller (#779, #944).
        {Task.Supervisor, name: Cinder.Library.BoundedWalk.TaskSupervisor},
        Cinder.Library.BoundedWalk,
        # Off-tick, best-effort subtitle fetches dispatched from the import path — serialized through
        # one process so a bulk import can't burst OpenSubtitles into rate-limiting it (issue #80).
        # Always on; inert when subtitles off.
        Cinder.Subtitles.Fetcher,
        # Vault before the loader (it decrypts secret settings); the loader applies the
        # DB settings overlay synchronously, before the Endpoint/poller consume config.
        Cinder.Vault,
        Cinder.Settings,
        Cinder.Catalog.DiscoverCache,
        # Owns the auth rate-limit ETS table (the {ip, email} login guard plus the IP-only
        # registration and login floors); must be up before the Endpoint serves logins.
        Cinder.Accounts.IpRateLimiter,
        Cinder.Accounts.PasskeyChallenges,
        CinderWeb.Endpoint
      ] ++
      [
        # :temporary: a permanently crash-looping poller must exhaust only this supervisor's
        # own restart budget, never Cinder.Supervisor's — see Cinder.PollerSupervisor's
        # moduledoc (#456). Cinder.Supervisor would otherwise retry restarting it and,
        # empirically, itself go down a few seconds later, taking Repo/Endpoint with it.
        Supervisor.child_spec({Cinder.PollerSupervisor, poller_child()}, restart: :temporary),
        Cinder.PollerSupervisor.Watchdog
      ]
  end

  def unprotected_fresh_instance? do
    no_basic_auth? =
      blank_env?("CINDER_BASIC_AUTH_USER") and blank_env?("CINDER_BASIC_AUTH_PASSWORD")

    no_basic_auth? and Cinder.Repo.aggregate(Cinder.Accounts.User, :count) == 0
  end

  # Matches `CinderWeb.Router.present/1`: a nil or blank/whitespace value counts as unset.
  defp blank_env?(key) do
    case System.get_env(key) do
      nil -> true
      val -> String.trim(val) == ""
    end
  end

  defp warn_if_unprotected do
    if unprotected_fresh_instance?() do
      require Logger

      Logger.warning(
        "Cinder has no accounts and no CINDER_BASIC_AUTH_* gate set. First registration requires " <>
          "CINDER_BOOTSTRAP_TOKEN and remains unavailable while it is unset. Keep the token private " <>
          "and put the instance behind a reverse-proxy/VPN until you create your admin."
      )
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    CinderWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations? do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end

  # The default `Ecto.Migrator` supervised migrator; wrapped so a boot-migration failure is logged
  # loudly — naming the repo and the full exception + stacktrace (which names the failing migration
  # module) — BEFORE it propagates. Without this the raise crash-loops the supervisor with the real
  # cause buried under application-controller shutdown noise. The error is re-raised, never
  # swallowed: a bad migration must still stop the boot.
  defp run_migrations(repo, direction, opts) do
    Ecto.Migrator.run(repo, direction, opts)
  rescue
    error ->
      Logger.critical(
        "Cinder boot migration failed for #{inspect(repo)}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      reraise error, __STACKTRACE__
  end

  @doc false
  # Public only so the `:start_repo_watch` gate is assertable in a test. Placed before
  # Cinder.Repo, so the lock and stall lines cover the boot (#1310); see Cinder.RepoWatch.
  def repo_watch_children do
    if Application.get_env(:cinder, :start_repo_watch, true) do
      [Cinder.RepoWatch, Cinder.RepoWatch.Stall]
    else
      []
    end
  end

  @doc false
  # Public only so the `:start_poller` gate is directly assertable in a test; not part of the API.
  def poller_child do
    if Application.get_env(:cinder, :start_poller, true) do
      [
        Cinder.Download.Poller,
        Cinder.Download.TvPoller,
        Cinder.Download.BookPoller,
        Cinder.Catalog.Refresher,
        Cinder.Books.Refresher,
        Cinder.Books.BibliographyRefresher,
        Cinder.Catalog.Rehunter,
        Cinder.Books.Rehunter,
        Cinder.Catalog.UpgradeHunter,
        Cinder.Download.Cleaner,
        Cinder.Subtitles.Sweeper,
        Cinder.Subtitles.Sync.Worker,
        Cinder.Library.MediaServer.Reconciler,
        Cinder.Requests.WatchlistSync,
        Cinder.Accounts.Janitor,
        Cinder.Accounts.PlexSignInWatch,
        Cinder.DatabaseBackup,
        # Re-checks the stored indexer definitions at boot, then fetches them from GitHub at
        # boot and every 24 hours (#1669).
        Cinder.Indexers.Definitions.Updater
      ]
    else
      []
    end
  end
end
