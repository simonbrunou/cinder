defmodule CinderWeb.UserAuth do
  @moduledoc false

  use CinderWeb, :verified_routes
  use Gettext, backend: CinderWeb.Gettext

  import Plug.Conn
  import Phoenix.Controller

  alias Cinder.Accounts
  alias Cinder.Accounts.Scope
  alias Cinder.Catalog.Attention

  # Make the remember me cookie valid for 14 days. This should match
  # the session validity setting in UserToken.
  @max_cookie_age_in_days 14
  @remember_me_cookie "_cinder_web_user_remember_me"

  # How old the session token should be before a new one is issued. When a request is made
  # with a session token older than this value, then a new session token will be created
  # and the session and remember-me cookies (if set) will be updated with the new token.
  # Lowering this value will result in more tokens being created by active users. Increasing
  # it will result in less time before a session token expires for a user to get issued a new
  # token. This can be set to a value greater than `@max_cookie_age_in_days` to disable
  # the reissuing of tokens completely.
  @session_reissue_age_in_days 7

  @doc """
  Logs the user in.

  Returns to a specific destination, or opens the signed-in user's home for a root or absent return path.
  """
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)

    conn
    |> create_or_extend_session(user, params)
    |> redirect(to: login_destination(user_return_to, user))
  end

  defp login_destination(path, user) when path in [nil, "/"], do: home(Scope.for_user(user))
  defp login_destination(path, _user), do: path

  @doc """
  Logs the user out.

  It clears authentication/session data while preserving a validated locale choice.
  See renew_session.
  """
  def log_out_user(conn) do
    user_token = get_session(conn, :user_token)
    locale = get_session(conn, :locale)
    user_token && Accounts.delete_user_session_token(user_token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      CinderWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session(nil)
    |> maybe_restore_locale(locale)
    |> delete_resp_cookie(@remember_me_cookie, remember_me_options())
    |> redirect(to: ~p"/")
  end

  # renew_session clears the session (fixation protection), but a display-locale
  # choice (set via /locale/:locale) is not security-sensitive and must survive
  # the renewal — on login, otherwise the post-login redirect re-negotiates from
  # Accept-Language and the language flips back; on logout, so a visitor who
  # switched keeps their choice after logging out.
  defp maybe_restore_locale(conn, locale) do
    case CinderWeb.Locale.supported(locale) do
      nil -> conn
      locale -> put_session(conn, :locale, locale)
    end
  end

  @doc """
  Authenticates the user by looking into the session and remember me token.

  Will reissue the session token if it is older than the configured age.
  """
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, token_inserted_at} <- Accounts.get_user_by_session_token(token) do
      conn
      |> assign(:current_scope, Scope.for_user(user))
      |> maybe_reissue_user_session_token(user, token_inserted_at)
    else
      nil -> assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, conn |> put_token_in_session(token) |> put_session(:user_remember_me, true)}
      else
        nil
      end
    end
  end

  # Reissue the session token if it is older than the configured reissue age.
  defp maybe_reissue_user_session_token(conn, user, token_inserted_at) do
    token_age = DateTime.diff(DateTime.utc_now(:second), token_inserted_at, :day)

    if token_age >= @session_reissue_age_in_days do
      old_token = get_session(conn, :user_token)

      case Accounts.replace_user_session_token(user, old_token) do
        {:ok, new_token, old_tokens} ->
          remember_me = get_session(conn, :user_remember_me)
          locale = get_session(conn, :locale)

          conn =
            conn
            |> renew_session(user)
            |> maybe_restore_locale(locale)
            |> put_token_in_session(new_token)
            |> maybe_write_remember_me_cookie(new_token, %{}, remember_me)

          disconnect_sessions(old_tokens)
          conn

        {:error, :session_revoked} ->
          # The missing DB token is the authorization boundary, so this request is fail-closed.
          # Emit no cookie/session write: a concurrent request may already have rotated the same old
          # token, and a later-arriving loser response must not overwrite the winner's session.
          conn
          |> assign(:current_scope, Scope.for_user(nil))
          |> configure_session(ignore: true)
      end
    else
      conn
    end
  end

  # This function is the one responsible for creating session tokens
  # and storing them safely in the session and cookies. It may be called
  # either when logging in, during sudo mode, or to renew a session which
  # will soon expire.
  #
  # When the session is created, rather than extended, the renew_session
  # function will clear the session to avoid fixation attacks. See the
  # renew_session function to customize this behaviour.
  defp create_or_extend_session(conn, user, params) do
    token = Accounts.generate_user_session_token(user)
    remember_me = get_session(conn, :user_remember_me)
    locale = get_session(conn, :locale)

    conn
    |> renew_session(user)
    |> maybe_restore_locale(locale)
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params, remember_me)
  end

  # Do not renew session if the user is already logged in
  # to prevent CSRF errors or data being lost in tabs that are still open
  defp renew_session(conn, user) when conn.assigns.current_scope.user.id == user.id do
    conn
  end

  # Renews the session ID and erases the whole session to avoid fixation attacks.
  defp renew_session(conn, _user) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}, _),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, token, _params, true),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, _token, _params, _), do: conn

  defp write_remember_me_cookie(conn, token) do
    conn
    |> put_session(:user_remember_me, true)
    |> put_resp_cookie(@remember_me_cookie, token, remember_me_options())
  end

  defp remember_me_options do
    [
      sign: true,
      max_age: @max_cookie_age_in_days * 24 * 60 * 60,
      same_site: "Lax",
      secure: Application.get_env(:cinder, :secure_cookies, false)
    ]
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, user_session_topic(token))
  end

  @doc """
  Disconnects existing sockets for the given tokens.
  """
  def disconnect_sessions(tokens) do
    Enum.each(tokens, fn %{token: token} ->
      CinderWeb.Endpoint.broadcast(user_session_topic(token), "disconnect", %{})
    end)
  end

  defp user_session_topic(token), do: "users_sessions:#{Base.url_encode64(token)}"

  @doc """
  Handles mounting and authenticating the current_scope in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_scope` - Assigns current_scope
      to socket assigns based on user_token, or nil if
      there's no user_token or no matching user.

    * `:require_authenticated` - Authenticates the user from the session,
      and assigns the current_scope to socket assigns based
      on user_token.
      Redirects to login page if there's no logged user.

    * `:require_active` - Redirects an authenticated, pending user to the
      account approval page.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the `current_scope`:

      defmodule CinderWeb.PageLive do
        use CinderWeb, :live_view

        on_mount {CinderWeb.UserAuth, :mount_current_scope}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{CinderWeb.UserAuth, :require_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope && socket.assigns.current_scope.user do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, gettext("You must log in to access this page."))
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount(:require_active, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if active?(socket.assigns[:current_scope]) do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/pending")}
    end
  end

  def on_mount(:require_sudo_mode, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if Accounts.sudo_mode?(socket.assigns.current_scope.user) do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(
          :error,
          gettext("You must re-authenticate to access this page.")
        )
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  # One live session keeps the connection across the main tabs. Only these views
  # are open to every active user. New views require admin access by default.
  @household_views [
    CinderWeb.DiscoverLive,
    CinderWeb.MyRequestsLive,
    CinderWeb.MovieDiscoveryLive,
    CinderWeb.BookDiscoveryLive,
    CinderWeb.SeriesDiscoveryLive,
    CinderWeb.EntityDiscoveryLive
  ]

  def on_mount(:require_app_access, _params, _session, %{view: view} = socket)
      when view in @household_views,
      do: {:cont, socket}

  def on_mount(:require_app_access, params, session, socket),
    do: on_mount(:require_admin, params, session, socket)

  def on_mount(:require_admin, _params, _session, socket) do
    if admin?(socket.assigns[:current_scope]) do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, gettext("You don't have access to that page."))
        |> Phoenix.LiveView.redirect(to: ~p"/")

      {:halt, socket}
    end
  end

  def on_mount(:require_setup, _params, _session, socket) do
    cond do
      not enforce_setup?() or Cinder.Settings.setup_complete?() ->
        {:cont, socket}

      admin?(socket.assigns[:current_scope]) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/setup")}

      true ->
        socket =
          socket
          |> Phoenix.LiveView.put_flash(:error, gettext("Setup in progress. Try again shortly."))
          |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

        {:halt, socket}
    end
  end

  # Assigns route metadata on initial mount and every live navigation so layouts can
  # highlight the active nav item and render a useful document title. Read-only: attaches
  # a `:handle_params` hook and never halts, so it does not affect authorization.
  #
  # A nested LiveView (nil `router`) — e.g. the sticky activity beacon rendered in the root
  # layout — inherits this live_session's on_mount but has no router `handle_params` lifecycle
  # to attach to (`attach_hook/:handle_params` raises on a router-less socket), so route
  # metadata does not apply there. Skip it.
  def on_mount(:current_path, _params, _session, %{router: nil} = socket),
    do: {:cont, socket}

  def on_mount(:current_path, _params, _session, socket) do
    socket =
      Phoenix.LiveView.attach_hook(socket, :current_path, :handle_params, fn _params,
                                                                             uri,
                                                                             socket ->
        path = URI.parse(uri).path

        {:cont,
         Phoenix.Component.assign(socket,
           current_path: path,
           page_title: page_title(path)
         )}
      end)

    {:cont, socket}
  end

  # Feeds the admin nav badge (`Layouts.app`'s `pending_count` attr). Assigns the current count on
  # every mount; for a connected admin it also subscribes to the requests topic and re-reads the
  # count on each request event, so the badge updates live. Non-admins get `nil` (no badge). The
  # hook returns `{:cont, _}` so pages that also handle these events (RequestsLive) still get them.
  def on_mount(:pending_requests_badge, _params, _session, socket) do
    socket =
      if admin?(socket.assigns[:current_scope]) do
        if Phoenix.LiveView.connected?(socket) do
          Cinder.Requests.subscribe()

          Phoenix.LiveView.attach_hook(
            socket,
            :pending_requests_badge,
            :handle_info,
            &pending_requests_badge_hook/2
          )
        else
          socket
        end
        |> Phoenix.Component.assign(:pending_count, Cinder.Requests.count_pending())
      else
        Phoenix.Component.assign(socket, :pending_count, nil)
      end

    {:cont, socket}
  end

  # Feeds the admin Activity nav badge (`Layouts.app`'s `holds_count` attr): the count of items
  # that need attention (`Cinder.Catalog.Attention.attention_count/1`).
  # Assigns the count on every mount; for a connected admin it also subscribes to the `"movies"`,
  # `"series"` and `"book_targets"` topics those hold states broadcast on and re-reads the count
  # on each status event, so the badge updates live. A page that subscribes to one of these
  # topics itself receives its messages twice; each such handler re-reads, so twice is harmless.
  # Non-admins get `nil` (no badge). Returns `{:cont, _}` so pages that also handle these events
  # still get them (they carry their own catch-all handle_info).
  def on_mount(:operator_holds_badge, _params, _session, socket) do
    socket =
      if admin?(socket.assigns[:current_scope]) do
        if Phoenix.LiveView.connected?(socket) do
          Cinder.Catalog.subscribe()
          Cinder.Catalog.subscribe_series()
          Cinder.Books.subscribe_targets()

          Phoenix.LiveView.attach_hook(
            socket,
            :operator_holds_badge,
            :handle_info,
            &operator_holds_badge_hook/2
          )
        else
          socket
        end
        |> assign_attention()
      else
        Phoenix.Component.assign(socket, :holds_count, nil)
      end

    {:cont, socket}
  end

  @doc "Returns the localized section title for a routed LiveView path."
  def page_title("/"), do: gettext("Discover")
  def page_title("/my-requests"), do: gettext("My requests")
  def page_title("/dashboard"), do: gettext("Inbox")
  def page_title("/activity"), do: gettext("Activity")
  def page_title("/settings"), do: gettext("Settings")
  def page_title("/requests"), do: gettext("Requests")
  def page_title("/issues"), do: gettext("Reported issues")
  def page_title("/users"), do: gettext("Users")
  def page_title("/library"), do: gettext("Library")
  def page_title("/calendar"), do: gettext("Calendar")
  def page_title("/setup"), do: gettext("Setup")
  def page_title("/users/register"), do: gettext("Register")
  def page_title("/users/log-in"), do: gettext("Log in")
  def page_title("/pending"), do: gettext("Pending approval")
  def page_title("/series/tmdb/" <> _id), do: gettext("Discover")
  def page_title("/movies/" <> _id), do: gettext("Library")
  def page_title("/series/" <> _id), do: gettext("Library")
  def page_title("/users/settings" <> _rest), do: gettext("Account")
  def page_title(_path), do: "Cinder"

  defp enforce_setup?, do: Application.get_env(:cinder, :enforce_setup, true)

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      {user, _} =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end || {nil, nil}

      Scope.for_user(user)
    end)
  end

  @doc "Returns the default home for the current scope."
  def signed_in_path(%{assigns: %{current_scope: scope}}),
    do: home(scope)

  def signed_in_path(_), do: ~p"/"

  defp home(scope), do: if(admin?(scope), do: ~p"/dashboard", else: ~p"/")

  @doc """
  Plug for routes that require the user to be authenticated.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_flash(:error, gettext("You must log in to access this page."))
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn

  @doc """
  Plug for routes that require the user to be an admin.
  """
  def require_admin(conn, _opts) do
    if admin?(conn.assigns[:current_scope]) do
      conn
    else
      conn
      |> put_flash(:error, gettext("You don't have access to that page."))
      |> redirect(to: ~p"/")
      |> halt()
    end
  end

  defp admin?(%Cinder.Accounts.Scope{user: %{role: :admin}}), do: true
  defp admin?(_), do: false

  @doc """
  Whether the current scope passes every hook `ActivityBeaconLive` mounts with (active admin).
  The root layout gates the sticky `live_render` on this: a child LiveView that redirects
  raises on the dead render.
  """
  def beacon?(scope), do: active?(scope) and admin?(scope)

  # A request event may have changed the pending count: re-read it into the assign the nav badge
  # renders from. Any other message passes through untouched.
  defp pending_requests_badge_hook({event, _payload}, socket)
       when event in [:request_created, :request_approved, :request_denied, :request_deleted] do
    {:cont, Phoenix.Component.assign(socket, :pending_count, Cinder.Requests.count_pending())}
  end

  defp pending_requests_badge_hook(_message, socket), do: {:cont, socket}

  # A movie, series/grab or book target event may have changed the attention count: re-read it
  # into the assign the Activity nav badge renders from. Any other message, such as a book grab's
  # progress tick, passes through untouched.
  defp operator_holds_badge_hook({event, _payload}, socket)
       when event in [
              :movie_updated,
              :movie_created,
              :movie_deleted,
              :series_updated,
              :series_deleted,
              :book_target_updated
            ] do
    {:cont, assign_attention(socket)}
  end

  defp operator_holds_badge_hook(_message, socket), do: {:cont, socket}

  defp assign_attention(socket) do
    counts = Attention.counts()

    Phoenix.Component.assign(socket,
      attention_counts: counts,
      holds_count: Attention.attention_count(counts)
    )
  end

  defp active?(%Cinder.Accounts.Scope{user: %{active: true}}), do: true
  defp active?(_), do: false
end
