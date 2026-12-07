defmodule CinderWeb.AppShellTest do
  use CinderWeb.ConnCase, async: true

  import Mox
  import Phoenix.LiveViewTest

  # Mounting `/` fetches the landing rails (async, private-mode Mox reaches it via $callers).
  setup do
    stub(Cinder.Catalog.TMDBMock, :trending, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :popular_movies, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :top_rated_movies, fn _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :now_playing_movies, fn _ -> {:ok, []} end)
    :ok
  end

  describe "as an admin" do
    setup :register_and_log_in_admin

    test "exposes a skip-to-content link and a main landmark", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/")
      assert html =~ ~s(href="#main")
      assert html =~ ~s(id="main")
    end
  end

  describe "Requests nav badge (admin)" do
    setup :register_and_log_in_admin

    setup do
      # A pending request created through the gate looks the title up via TMDB; an
      # unavailable lookup still inserts the pending row (title from the attrs).
      stub(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, :unavailable} end)
      :ok
    end

    test "renders no badge when nothing is pending", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/calendar")
      refute has_element?(lv, ~s(a[href="/requests"] .badge))
    end
  end

  describe "Activity nav badge (admin holds)" do
    setup :register_and_log_in_admin

    test "renders no badge when nothing is held", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/calendar")
      refute has_element?(lv, ~s(a[href="/activity"] .badge))
    end
  end

  describe "as a non-admin user" do
    setup :register_and_log_in_user

    test "non-admins see only the Everyone group", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/")

      assert html =~ "Discover"
      assert html =~ "My requests"
      refute html =~ "Dashboard"
      refute html =~ "Library"
      refute html =~ "Activity"
      refute html =~ "Settings"
    end

    test "non-admins do not get the admin activity beacon", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/")
      refute html =~ ~s(id="activity-beacon-toasts")
    end
  end

  describe "UX-5 a11y hardening" do
    setup :register_and_log_in_admin

    test "the icon-only theme toggle exposes an accessible name per option", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/")

      assert html =~ ~s(aria-label="Use system theme")
      assert html =~ ~s(aria-label="Use light theme")
      assert html =~ ~s(aria-label="Use dark theme")
    end
  end

  describe "auth pages (unauthenticated)" do
    test "render their route titles", %{conn: conn} do
      {:ok, _lv, login} = live(conn, ~p"/users/log-in")
      assert login =~ ">Log in · Cinder</title>"

      {:ok, _lv, register} = live(conn, ~p"/users/register")
      assert register =~ ">Register · Cinder</title>"
    end

    test "use the ember accent token, not the undefined text-brand class", %{conn: conn} do
      {:ok, _lv, login} = live(conn, ~p"/users/log-in")
      refute login =~ "text-brand"
      assert login =~ "text-primary"

      {:ok, _lv, register} = live(conn, ~p"/users/register")
      refute register =~ "text-brand"
      assert register =~ "text-primary"
    end
  end
end
