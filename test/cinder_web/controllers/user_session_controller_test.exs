defmodule CinderWeb.UserSessionControllerTest do
  use CinderWeb.ConnCase

  import Cinder.AccountsFixtures

  alias Cinder.Accounts.IpRateLimiter

  setup do
    %{user: user_fixture()}
  end

  describe "POST /users/log-in - email and password" do
    test "malformed credentials get the generic response and count against the IP limit" do
      previous = Application.get_env(:cinder, :ip_rate_limiting)
      Application.put_env(:cinder, :ip_rate_limiting, true)
      IpRateLimiter.reset()

      on_exit(fn ->
        IpRateLimiter.reset()

        if is_nil(previous),
          do: Application.delete_env(:cinder, :ip_rate_limiting),
          else: Application.put_env(:cinder, :ip_rate_limiting, previous)
      end)

      for params <- [%{}, %{"user" => %{}}, %{"user" => %{"email" => "missing-password"}}] do
        conn = post(build_conn(), ~p"/users/log-in", params)
        assert redirected_to(conn) == ~p"/users/log-in"
        assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
      end

      assert [{{:login, "127.0.0.1"}, 3, _started}] =
               :ets.lookup(:cinder_ip_attempts, {:login, "127.0.0.1"})
    end

    test "counts all concurrent pair attempts atomically" do
      pair = {"203.0.113.9", "race@example.com"}
      IpRateLimiter.reset()
      parent = self()

      runner =
        Task.async(fn ->
          1..100
          |> Task.async_stream(
            fn _ ->
              send(parent, {:ready, self()})
              receive do: (:go -> IpRateLimiter.check_and_register(:login_pair, pair))
            end,
            max_concurrency: 100,
            ordered: false
          )
          |> Enum.map(fn {:ok, verdict} -> verdict end)
        end)

      tasks = for _ <- 1..100, do: receive(do: ({:ready, pid} -> pid))
      Enum.each(tasks, &send(&1, :go))
      results = Task.await(runner)

      assert [{{:login_pair, ^pair}, 100, _started}] =
               :ets.lookup(:cinder_ip_attempts, {:login_pair, pair})

      # Exactly the budget succeeds; a non-atomic check-then-register would let more through.
      assert Enum.count(results, &(&1 == :ok)) == 10
      assert Enum.count(results, &(&1 == :blocked)) == 90
    end

    test "logs the user in", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/"

      # Now do a logged in request and assert on the menu
      conn = get(conn, ~p"/")
      response = html_response(conn, 200)
      assert response =~ user.email
      assert response =~ ~p"/users/settings"
      assert response =~ ~p"/users/log-out"
    end

    test "logs the user in with remember me", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password(),
            "remember_me" => "true"
          }
        })

      assert conn.resp_cookies["_cinder_web_user_remember_me"]
      assert redirected_to(conn) == ~p"/"
    end

    test "sets Secure on the production-configured remember-me cookie", %{
      conn: conn,
      user: user
    } do
      previous = Application.get_env(:cinder, :secure_cookies)
      Application.put_env(:cinder, :secure_cookies, true)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:cinder, :secure_cookies),
          else: Application.put_env(:cinder, :secure_cookies, previous)
      end)

      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password(),
            "remember_me" => "true"
          }
        })

      assert Enum.any?(get_resp_header(conn, "set-cookie"), fn header ->
               header =~ "_cinder_web_user_remember_me=" and header =~ "; secure"
             end)
    end

    test "sets Secure on the production-configured session cookie", %{conn: conn, user: user} do
      previous = Application.get_env(:cinder, :secure_cookies)
      Application.put_env(:cinder, :secure_cookies, true)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:cinder, :secure_cookies),
          else: Application.put_env(:cinder, :secure_cookies, previous)
      end)

      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert Enum.any?(get_resp_header(conn, "set-cookie"), fn header ->
               header =~ "_cinder_key=" and header =~ "; secure"
             end)
    end

    test "a per-IP floor blocks even a correct login after rotated-email attempts", %{
      conn: conn,
      user: user
    } do
      previous = Application.get_env(:cinder, :ip_rate_limiting)
      Application.put_env(:cinder, :ip_rate_limiting, true)
      IpRateLimiter.reset()

      on_exit(fn ->
        IpRateLimiter.reset()

        if is_nil(previous),
          do: Application.delete_env(:cinder, :ip_rate_limiting),
          else: Application.put_env(:cinder, :ip_rate_limiting, previous)
      end)

      user = set_password(user)

      # 10 failures across DISTINCT emails from the same IP: the {ip, email} limiter never
      # trips (10 separate pairs, one attempt each), but the per-IP floor reaches its budget.
      for i <- 1..10 do
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => "rotate#{i}@example.com", "password" => "wrong_password"}
        })
      end

      # The real user's CORRECT password is now refused — only the IP floor can explain this.
      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
    end

    test "addresses in one IPv6 /64 share the {ip, email} brute-force budget", %{
      conn: conn,
      user: user
    } do
      IpRateLimiter.reset()
      on_exit(&IpRateLimiter.reset/0)
      user = set_password(user)

      for i <- 1..10 do
        post(%{conn | remote_ip: {0x2001, 0xDB8, 0, 1, 0, 0, 0, i}}, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => "wrong_password"}
        })
      end

      # A fresh address in the same /64 is already throttled: even the correct password fails.
      conn =
        post(%{conn | remote_ip: {0x2001, 0xDB8, 0, 1, 0, 0, 0, 99}}, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
    end

    test "an admin returns to a protected library link or lands in the inbox", %{conn: conn} do
      admin = admin_fixture() |> set_password()
      params = %{"user" => %{"email" => admin.email, "password" => valid_user_password()}}

      for {entry, destination} <- [
            {~p"/library?type=movie", ~p"/library?type=movie"},
            {~p"/", ~p"/dashboard"}
          ] do
        signed_out = get(conn, entry)
        assert redirected_to(signed_out) == ~p"/users/log-in"
        signed_in = signed_out |> recycle() |> post(~p"/users/log-in", params)
        assert redirected_to(signed_in) == destination
      end
    end

    test "logs the user in with return to", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        conn
        |> init_test_session(user_return_to: "/foo/bar")
        |> post(~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert redirected_to(conn) == "/foo/bar"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Welcome back!"
    end

    test "preserves a session locale chosen before login across the session renewal", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      conn =
        conn
        |> init_test_session(locale: "fr")
        |> put_req_header("accept-language", "en-US,en;q=0.9")
        |> post(~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert get_session(conn, :user_token)
      # The session is renewed (fixation protection), but the locale the visitor
      # picked on the login page must survive — otherwise the post-login redirect
      # re-negotiates from Accept-Language and the language flips back.
      assert get_session(conn, :locale) == "fr"
    end

    test "redirects to login page with invalid credentials", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log-in?mode=password", %{
          "user" => %{"email" => user.email, "password" => "invalid_password"}
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
      assert redirected_to(conn) == ~p"/users/log-in"
    end

    test "locks the {ip, email} pair after repeated failures — even with the right password", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      # Case-rotating the email must not evade the pair guard — the key downcases, so all
      # 10 failures land in the same bucket as the correct-case login below.
      for _ <- 1..10 do
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => String.upcase(user.email), "password" => "wrong_password"}
        })
      end

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      # Same generic response as bad credentials — the limiter is not a lockout oracle.
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
      assert redirected_to(conn) == ~p"/users/log-in"
    end

    test "a successful login clears the pair's failure budget", %{conn: conn, user: user} do
      user = set_password(user)

      for _ <- 1..9 do
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => "wrong_password"}
        })
      end

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert get_session(conn, :user_token)
    end

    test "an authenticated password change is never blocked by a locked login pair", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      # Lock the {ip, email} pair (e.g. an attacker hammering the login form).
      for _ <- 1..10 do
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => "wrong_password"}
        })
      end

      # update_password expires every session token and signs the user straight back in — a
      # blocked pair must not lock them out of the password they JUST set.
      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{
            "email" => user.email,
            "password" => "brand new pass phrase!",
            "password_confirmation" => "brand new pass phrase!"
          }
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/settings"
    end

    test "a password change does not reset the address's IP-only login floor", %{
      conn: conn,
      user: user
    } do
      enable_ip_rate_limiting()

      user = set_password(user)
      ip = "127.0.0.1"
      for _ <- 1..10, do: IpRateLimiter.check_and_register(:login, ip)

      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{
            "password" => "brand new pass phrase!",
            "password_confirmation" => "brand new pass phrase!"
          }
        })

      # The floor is still full, yet the user who just changed their password stays signed in.
      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/users/settings"
      assert IpRateLimiter.check_and_register(:login, ip) == :blocked
    end

    test "update-password is throttled per user before any password work", %{
      conn: conn,
      user: user
    } do
      enable_ip_rate_limiting()
      user = set_password(user)
      conn = log_in_user(conn, user)

      for _ <- 1..10 do
        post(conn, ~p"/users/update-password", %{
          "user" => %{"password" => "short", "password_confirmation" => "short"}
        })
      end

      conn =
        post(conn, ~p"/users/update-password", %{
          "user" => %{
            "password" => "brand new pass phrase!",
            "password_confirmation" => "brand new pass phrase!"
          }
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Password update failed."
      assert Cinder.Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    end

    test "update-password redirects to reauth instead of crashing when sudo has expired", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      conn =
        conn
        |> log_in_user(user,
          token_authenticated_at: DateTime.add(DateTime.utc_now(:second), -11, :minute)
        )
        |> post(~p"/users/update-password", %{
          "user" => %{
            "email" => user.email,
            "password" => "brand new pass phrase!",
            "password_confirmation" => "brand new pass phrase!"
          }
        })

      assert redirected_to(conn) == ~p"/users/log-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "re-authenticate"
    end

    test "handles invalid password during update-password gracefully", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)
      original_hashed = user.hashed_password

      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{
            "password" => "short",
            "password_confirmation" => "short"
          }
        })

      # Should not crash with 500, should redirect back to settings
      assert redirected_to(conn) == ~p"/users/settings"
      # The flash must name the actual reason ("too short"), not a generic pointer to a
      # settings form that never renders these errors (see PR #531 review finding).
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "should be at least 12 character"
      # Session should still be valid
      assert get_session(conn, :user_token)
      # Password should not have changed
      fresh_user = Cinder.Repo.get(Cinder.Accounts.User, user.id)
      assert fresh_user.hashed_password == original_hashed
    end

    test "names a confirmation mismatch, not just the length constraint", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{
            "password" => "brand new pass phrase!",
            "password_confirmation" => "does not match!"
          }
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "does not match password"
    end

    test "the invalid-password flash is fully translated under the FR locale, not a mix of French and raw English validation text",
         %{conn: conn, user: user} do
      # The router's CinderWeb.Locale plug resolves the active locale from the authenticated
      # user's saved preference (current_user_locale/1) on every request, overriding any
      # process-level Gettext.put_locale/2 done ahead of time in this test process.
      user =
        user
        |> set_password()
        |> Ecto.Changeset.change(locale: "fr")
        |> Cinder.Repo.update!()

      too_short =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{"password" => "short", "password_confirmation" => "short"}
        })

      too_short_flash = Phoenix.Flash.get(too_short.assigns.flash, :error)
      assert too_short_flash =~ "Échec de la mise à jour du mot de passe."
      assert too_short_flash =~ "doit comporter au moins 12 caractères"
      refute too_short_flash =~ "should be at least"

      mismatch =
        conn
        |> log_in_user(user)
        |> post(~p"/users/update-password", %{
          "user" => %{
            "password" => "brand new pass phrase!",
            "password_confirmation" => "does not match!"
          }
        })

      mismatch_flash = Phoenix.Flash.get(mismatch.assigns.flash, :error)
      assert mismatch_flash =~ "ne correspond pas au mot de passe"
      refute mismatch_flash =~ "does not match password"
    after
      Gettext.put_locale(CinderWeb.Gettext, "en")
    end
  end

  describe "POST /users/delete-account" do
    test "deletes the caller's own account and logs them out", %{conn: conn} do
      _admin = admin_fixture()
      user = user_fixture() |> set_password()

      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/delete-account", %{
          "delete_account" => %{"password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "permanently deleted"
      refute Cinder.Repo.get(Cinder.Accounts.User, user.id)
    end

    test "disconnects the user's other open sessions", %{conn: conn} do
      _admin = admin_fixture()
      user = user_fixture() |> set_password()

      other_token = Cinder.Accounts.generate_user_session_token(user)
      topic = "users_sessions:#{Base.url_encode64(other_token)}"
      CinderWeb.Endpoint.subscribe(topic)

      conn
      |> log_in_user(user)
      |> post(~p"/users/delete-account", %{
        "delete_account" => %{"password" => valid_user_password()}
      })

      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic}
    end

    test "a wrong password does not delete the account", %{conn: conn} do
      _admin = admin_fixture()
      user = user_fixture() |> set_password()

      conn =
        conn
        |> log_in_user(user)
        |> post(~p"/users/delete-account", %{
          "delete_account" => %{"password" => "wrong-password!!"}
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "incorrect"
      assert Cinder.Repo.get(Cinder.Accounts.User, user.id)
    end

    test "delete-account is throttled per user: even the right password is refused after 10 tries",
         %{conn: conn} do
      enable_ip_rate_limiting()
      _admin = admin_fixture()
      user = user_fixture() |> set_password()
      conn = log_in_user(conn, user)

      for _ <- 1..10 do
        post(conn, ~p"/users/delete-account", %{
          "delete_account" => %{"password" => "wrong-password!!"}
        })
      end

      conn =
        post(conn, ~p"/users/delete-account", %{
          "delete_account" => %{"password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "incorrect"
      assert Cinder.Repo.get(Cinder.Accounts.User, user.id)
    end

    test "the last admin cannot self-delete", %{conn: conn} do
      admin = admin_fixture() |> set_password()

      conn =
        conn
        |> log_in_user(admin)
        |> post(~p"/users/delete-account", %{
          "delete_account" => %{"password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/users/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "last admin"
      assert Cinder.Repo.get(Cinder.Accounts.User, admin.id)
    end

    test "redirects to reauth when sudo has expired", %{conn: conn} do
      _admin = admin_fixture()
      user = user_fixture() |> set_password()

      conn =
        conn
        |> log_in_user(user,
          token_authenticated_at: DateTime.add(DateTime.utc_now(:second), -11, :minute)
        )
        |> post(~p"/users/delete-account", %{
          "delete_account" => %{"password" => valid_user_password()}
        })

      assert redirected_to(conn) == ~p"/users/log-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "re-authenticate"
      assert Cinder.Repo.get(Cinder.Accounts.User, user.id)
    end
  end

  describe "DELETE /users/log-out" do
    test "logs the user out", %{conn: conn, user: user} do
      conn = conn |> log_in_user(user) |> delete(~p"/users/log-out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Logged out successfully"
    end

    test "succeeds even if the user is not logged in", %{conn: conn} do
      conn = delete(conn, ~p"/users/log-out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Logged out successfully"
    end
  end

  # The IP-keyed and per-user buckets are off in the test env (see IpRateLimiter's moduledoc).
  defp enable_ip_rate_limiting do
    previous = Application.get_env(:cinder, :ip_rate_limiting)
    Application.put_env(:cinder, :ip_rate_limiting, true)
    IpRateLimiter.reset()

    on_exit(fn ->
      IpRateLimiter.reset()

      if is_nil(previous),
        do: Application.delete_env(:cinder, :ip_rate_limiting),
        else: Application.put_env(:cinder, :ip_rate_limiting, previous)
    end)
  end
end
