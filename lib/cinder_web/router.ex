defmodule CinderWeb.Router do
  use CinderWeb, :router

  import CinderWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {CinderWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug CinderWeb.ContentSecurityPolicy
    plug :fetch_current_scope_for_user
    plug CinderWeb.Locale
    # Optional HTTP Basic auth — defense-in-depth behind the Caddy + VPN edge.
    # Credentials are read from env at runtime; with either unset the plug is a
    # no-op, so dev/test/local are unaffected until both are set.
    plug :basic_auth
  end

  # JSON for dashboard widgets and trusted automation. No session, no CSRF, no LiveView — a
  # machine caller has no cookie to protect. It still carries `:basic_auth`:
  # an operator who fronts Cinder with HTTP Basic expects that edge to cover every route, and a
  # reverse-proxy config written on that assumption would otherwise leave /api uncovered. The
  # cost is that an API client must send both headers when Basic is enabled, which is stated in
  # the /settings copy next to the key.
  pipeline :api do
    plug :basic_auth
    plug CinderWeb.Plugs.ApiAuth
    # After the gates on purpose: an unauthenticated caller gets a flat 401 and never reaches
    # content negotiation (whose 406 renders an error view).
    plug :accepts, ["json"]
  end

  defp basic_auth(conn, _opts) do
    user = present(System.get_env("CINDER_BASIC_AUTH_USER"))
    pass = present(System.get_env("CINDER_BASIC_AUTH_PASSWORD"))

    case {user, pass} do
      {user, pass} when is_binary(user) and is_binary(pass) ->
        Plug.BasicAuth.basic_auth(conn, username: user, password: pass)

      {nil, nil} ->
        conn

      # Exactly one credential present (or a typo) — fail loud and closed rather than
      # silently serving open, which would hide the misconfig from an operator who
      # believes they enabled auth.
      _ ->
        raise "set both CINDER_BASIC_AUTH_USER and CINDER_BASIC_AUTH_PASSWORD, or neither"
    end
  end

  # A blank/whitespace env var counts as unset, so empty credentials can never
  # *enable* auth (is_binary("") is true — a naive guard would accept empty creds).
  defp present(nil), do: nil

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  scope "/", CinderWeb do
    get "/healthz", HealthController, :show
  end

  scope "/api/v1", CinderWeb do
    pipe_through :api

    get "/status", ApiController, :status
    get "/requests", ApiController, :requests
    post "/requests", ApiController, :create_request
    post "/requests/:id/approve", ApiController, :approve_request
    post "/requests/:id/deny", ApiController, :deny_request
    delete "/requests/:id", ApiController, :delete_request
  end

  scope "/", CinderWeb do
    pipe_through :browser

    get "/locale/:locale", LocaleController, :update
  end

  scope "/", CinderWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :authenticated,
      on_mount: [
        {CinderWeb.Locale, :default},
        {CinderWeb.UserAuth, :require_authenticated},
        {CinderWeb.UserAuth, :require_active},
        {CinderWeb.UserAuth, :require_setup},
        {CinderWeb.UserAuth, :current_path},
        {CinderWeb.UserAuth, :pending_requests_badge},
        {CinderWeb.UserAuth, :operator_holds_badge}
      ] do
      live "/", DiscoverLive
      live "/my-requests", MyRequestsLive
      live "/movie/tmdb/:tmdb_id", MovieDiscoveryLive
      live "/book/:provider/:foreign_id", BookDiscoveryLive
      live "/series/tmdb/:tmdb_id", SeriesDiscoveryLive
      live "/person/tmdb/:tmdb_id", EntityDiscoveryLive, :person
      live "/collection/tmdb/:tmdb_id", EntityDiscoveryLive, :collection
    end

    live_session :admin,
      on_mount: [
        {CinderWeb.Locale, :default},
        {CinderWeb.UserAuth, :require_authenticated},
        {CinderWeb.UserAuth, :require_active},
        {CinderWeb.UserAuth, :require_admin},
        {CinderWeb.UserAuth, :require_setup},
        {CinderWeb.UserAuth, :current_path},
        {CinderWeb.UserAuth, :pending_requests_badge},
        {CinderWeb.UserAuth, :operator_holds_badge}
      ] do
      live "/dashboard", DashboardLive
      live "/activity", ActivityLive
      live "/subtitle-sync", SubtitleSyncLive
      live "/settings", SettingsLive
      live "/settings/profiles", ProfilesLive
      live "/settings/download-folders", DownloadFoldersLive
      live "/requests", RequestsLive
      live "/issues", IssuesLive
      live "/users", UsersLive
      live "/library", LibraryLive
      live "/library/adopt", LibraryAdoptionLive
      live "/movies/:id", MovieDetailLive
      live "/series/:id", SeriesDetailLive
      live "/books/:id", BookDetailLive
      live "/calendar", CalendarLive
    end
  end

  scope "/", CinderWeb do
    pipe_through :browser

    live_session :setup,
      on_mount: [
        {CinderWeb.Locale, :default},
        {CinderWeb.UserAuth, :require_authenticated},
        {CinderWeb.UserAuth, :require_admin},
        {CinderWeb.UserAuth, :current_path}
      ] do
      live "/setup", SetupLive
    end

    # /series folded into Discover (UX-3); redirect old bookmarks.
    get "/series", RedirectController, :to_root
    # /status, /grabs folded into Activity (UX-4); redirect old bookmarks.
    get "/status", RedirectController, :to_activity
    get "/grabs", RedirectController, :to_activity
    # /movies folded into Library (UX-4); redirect old bookmarks.
    get "/movies", RedirectController, :to_library
  end

  # LiveDashboard — admin-only in EVERY environment. The domain telemetry in
  # CinderWeb.Telemetry.metrics/0 is only observable through it, and prod compiles no /dev
  # routes, so without this route every `:telemetry.execute` in prod fires into the void. The
  # pipeline plugs gate the dead render; the `on_mount` hooks gate the LiveView socket (a bare
  # pipeline only gates the initial HTTP request, not the live connection).
  import Phoenix.LiveDashboard.Router

  scope "/admin" do
    pipe_through [:browser, :require_authenticated_user, :require_admin]

    live_dashboard "/dashboard",
      metrics: CinderWeb.Telemetry,
      on_mount: [
        {CinderWeb.UserAuth, :require_authenticated},
        {CinderWeb.UserAuth, :require_admin}
      ]
  end

  scope "/", CinderWeb do
    pipe_through [:browser, :require_authenticated_user, :require_admin]

    get "/settings/database-backup", DatabaseSnapshotController, :download
  end

  # Swoosh mailbox preview stays dev-only (no outbound mail to inspect in prod), same admin gate.
  if Application.compile_env(:cinder, :dev_routes) do
    scope "/dev" do
      pipe_through [:browser, :require_authenticated_user, :require_admin]

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  ## Authentication routes

  scope "/", CinderWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :require_authenticated_user,
      on_mount: [
        {CinderWeb.Locale, :default},
        {CinderWeb.UserAuth, :require_authenticated},
        {CinderWeb.UserAuth, :current_path}
      ] do
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email
    end

    post "/users/update-password", UserSessionController, :update_password
    post "/users/delete-account", UserSessionController, :delete_account
    get "/users/export", DataExportController, :export
  end

  scope "/", CinderWeb do
    pipe_through [:browser]

    live_session :current_user,
      # session MFA threads the cloudflared-resolved client IP (from the endpoint's RemoteIp
      # plug) into the session so UserLive.Registration can key its throttle on the real
      # visitor rather than the shared tunnel peer.
      session: {CinderWeb.Plugs.RemoteIp, :session_client_ip, []},
      on_mount: [
        {CinderWeb.Locale, :default},
        {CinderWeb.UserAuth, :mount_current_scope},
        {CinderWeb.UserAuth, :current_path}
      ] do
      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/pending", PendingApprovalLive
    end

    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete

    get "/auth/plex", PlexAuthController, :start
    get "/auth/plex/callback", PlexAuthController, :callback

    get "/auth/oidc", OIDCAuthController, :start
    get "/auth/oidc/callback", OIDCAuthController, :callback

    post "/auth/jellyfin", JellyfinAuthController, :create

    post "/users/log-in/passkey/options", PasskeyAuthController, :options
    post "/users/log-in/passkey", PasskeyAuthController, :create
  end
end
