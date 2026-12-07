defmodule CinderWeb.LocaleTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.AccountsFixtures

  alias CinderWeb.Locale

  describe "Locale plug" do
    test "negotiates Accept-Language when no session locale is stored" do
      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_req_header("accept-language", "fr-CA,fr;q=0.9,en;q=0.8")
        |> Locale.call([])

      assert conn.assigns.locale == "fr"
      # negotiated locale is persisted so it sticks on later requests
      assert get_session(conn, :locale) == "fr"
    end
  end

  describe "GET /locale/:locale" do
    test "persists a supported locale and redirects to the referer path", %{conn: conn} do
      conn =
        conn
        |> Plug.Conn.put_req_header("referer", "http://localhost/users/log-in?foo=1")
        |> get(~p"/locale/fr")

      assert redirected_to(conn) == "/users/log-in?foo=1"
      assert get_session(conn, :locale) == "fr"
    end

    test "persists a supported locale to an authenticated user's account", %{conn: conn} do
      user = user_fixture()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/locale/fr")

      assert get_session(conn, :locale) == "fr"
      assert Cinder.Repo.reload!(user).locale == "fr"
    end

    test "falls back to root for a protocol-relative referer (no open redirect / no 500)", %{
      conn: conn
    } do
      conn =
        conn
        |> Plug.Conn.put_req_header("referer", "http://localhost//evil.com/phish")
        |> get(~p"/locale/fr")

      assert redirected_to(conn) == "/"
    end

    test "ignores an unsupported locale but still redirects to root", %{conn: conn} do
      conn = get(conn, ~p"/locale/zz")

      assert redirected_to(conn) == "/"
      # the unsupported value is not stored; the plug's default stands
      assert get_session(conn, :locale) == "en"
    end
  end
end
