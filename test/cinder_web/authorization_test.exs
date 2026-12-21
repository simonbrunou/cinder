defmodule CinderWeb.AuthorizationTest do
  use CinderWeb.ConnCase, async: false
  import Mox
  import Phoenix.LiveViewTest
  import Cinder.AccountsFixtures

  # Mounting `/` fetches the landing rails (async, private-mode Mox reaches it via $callers).
  setup do
    stub(Cinder.Catalog.TMDBMock, :trending, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :popular_movies, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :top_rated_movies, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :now_playing_movies, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :popular_tv, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :top_rated_tv, fn _ -> {:ok, []} end)
    :ok
  end

  for path <- ["/activity", "/settings", "/requests", "/users"] do
    test "anonymous is redirected from #{path}", %{conn: conn} do
      assert {:error, {:redirect, %{to: to}}} = live(conn, unquote(path))
      assert to =~ "/users/log-in"
    end

    test "a non-admin is redirected from #{path}", %{conn: conn} do
      conn = log_in_user(conn, user_fixture())
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, unquote(path))
    end

    test "an admin reaches #{path}", %{conn: conn} do
      conn = log_in_user(conn, admin_fixture())
      assert {:ok, _lv, _html} = live(conn, unquote(path))
    end
  end

  test "/ requires authentication", %{conn: conn} do
    assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/")
    assert to =~ "/users/log-in"
  end

  test "a non-admin reaches /", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert {:ok, _lv, _html} = live(conn, ~p"/")
  end

  test "/my-requests requires authentication", %{conn: conn} do
    assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/my-requests")
    assert to =~ "/users/log-in"
  end

  test "a non-admin reaches /my-requests", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert {:ok, _lv, _html} = live(conn, ~p"/my-requests")
  end

  test "an admin reaches /", %{conn: conn} do
    conn = log_in_user(conn, admin_fixture())
    assert {:ok, _lv, _html} = live(conn, ~p"/")
  end

  test "an admin can navigate between My requests and Activity in one live session", %{conn: conn} do
    conn = log_in_user(conn, admin_fixture())
    {:ok, requests, _} = live(conn, ~p"/my-requests")
    assert {:ok, activity, _} = live_redirect(requests, to: ~p"/activity")
    assert {:ok, _, _} = live_redirect(activity, to: ~p"/my-requests")
  end

  test "a non-admin navigating live from My requests to Activity is sent home", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    {:ok, requests, _} = live(conn, ~p"/my-requests")
    assert {:error, {:redirect, %{to: "/"}}} = live_redirect(requests, to: ~p"/activity")
  end

  # /admin/dashboard (LiveDashboard, admin-only in every env) and /dev/mailbox (dev-only) share
  # the same [:browser, :require_authenticated_user, :require_admin] gate.
  for path <- ["/admin/dashboard", "/dev/mailbox"] do
    test "anonymous gets 302 on #{path}", %{conn: conn} do
      assert redirected_to(get(conn, unquote(path))) =~ "/users/log-in"
    end

    test "a non-admin gets 302 on #{path}", %{conn: conn} do
      conn = log_in_user(conn, user_fixture())
      assert redirected_to(get(conn, unquote(path))) == "/"
    end

    test "an admin reaches #{path}", %{conn: conn} do
      conn = log_in_user(conn, admin_fixture())
      conn = get(conn, unquote(path))
      location = conn |> Plug.Conn.get_resp_header("location") |> List.first()

      # LiveDashboard's root redirects to its own /home page; the mailbox renders 200.
      assert conn.status == 200 or (location && String.starts_with?(location, unquote(path))),
             "admin should reach #{unquote(path)} (got #{conn.status} -> #{inspect(location)})"
    end
  end
end
