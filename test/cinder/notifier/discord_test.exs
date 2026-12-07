defmodule Cinder.Notifier.DiscordTest do
  # async: false — the "webhook unset" tests mutate and restore app env.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Cinder.Accounts.User
  alias Cinder.Notifier.Discord

  # Stub the webhook endpoint and forward the decoded POST body to the test process.
  defp expect_post do
    pid = self()

    Req.Test.stub(Cinder.DiscordStub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(pid, {:posted, Jason.decode!(body)})
      Req.Test.json(conn, %{})
    end)
  end

  defp movie, do: %{title: "Dune", year: 2021, poster_path: "/dune.jpg"}

  # A movie request whose requester has the given (attacker-controlled) Plex username. The email
  # is set to prove it never reaches the payload — display_name/1 renders plex_username, not it.
  defp request_with(plex_username) do
    %{
      title: "Arrival",
      year: 2016,
      poster_path: nil,
      user_id: 3,
      user: %User{id: 3, email: "kim@example.com", plex_username: plex_username},
      target_type: "movie",
      season_number: nil
    }
  end

  test "externally sourced titles and hold reasons cannot render masked links or autolinks" do
    expect_post()

    request = %{request_with("kim") | title: "X [click](https://evil.example)"}

    assert :ok = Discord.notify({:request_created, request})
    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] =~ ~S"X \[click\]\(https:"
    refute embed["description"] =~ "https://"

    target = %{
      work: %{title: "Book"},
      media_kind: :ebook,
      hold_reason: "see [here](https://evil.example) <https://evil.example>"
    }

    assert :ok = Discord.notify({:book_target_held, target})
    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] =~ ~S"see \[here\]\(https:"
    refute embed["description"] =~ "https://"
    assert embed["description"] =~ ~S(\<https:)
  end

  # #913: a blocked file's name now sits inside the sentence, so it goes through the same escape.
  test "a blocked file's name in a book hold cannot render a masked link" do
    expect_post()

    target = %{
      work: %{title: "Book"},
      media_kind: :ebook,
      hold_reason: "blocked_content: download contains [x](https://evil.example).exe"
    }

    assert :ok = Discord.notify({:book_target_held, target})
    assert_receive {:posted, %{"embeds" => [embed]}}

    assert embed["description"] =~
             ~S"The download holds a blocked file \(\[x\]\(https:"

    assert embed["description"] =~ ~S"evil.example\).exe\) and no book."
    refute embed["description"] =~ "https://"
    refute embed["description"] =~ "download contains"
  end

  test "request_approved names a Jellyfin-linked requester by their Jellyfin username" do
    expect_post()

    request = %{
      title: "Arrival",
      year: 2016,
      poster_path: nil,
      user_id: 4,
      user: %User{
        id: 4,
        email: "kim-jf-9@jellyfin.invalid",
        jellyfin_username: "kimjellies"
      },
      target_type: "movie",
      season_number: nil
    }

    assert :ok = Discord.notify({:request_approved, request})

    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] == "Arrival (2016) — for kimjellies"
    refute embed["description"] =~ "jellyfin.invalid"
  end

  test "request_approved for a season names the season, not just the series" do
    expect_post()

    request = %{
      title: "Severance",
      year: 2022,
      poster_path: nil,
      user_id: 3,
      user: %User{id: 3, email: "kim@example.com", plex_username: "kimwatches"},
      target_type: "season",
      season_number: 2
    }

    assert :ok = Discord.notify({:request_approved, request})

    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] == "Severance (2022) — Season 2 — for kimwatches"
    refute embed["description"] =~ "kim@example.com"
  end

  test "request_approved for a book names the format, not just the work" do
    expect_post()

    request = %{
      title: "Dune",
      year: 1965,
      poster_path: nil,
      user_id: 3,
      user: %User{id: 3, email: "kim@example.com", plex_username: "kimwatches"},
      target_type: "book",
      season_number: nil,
      media_kind: :audiobook
    }

    assert :ok = Discord.notify({:request_approved, request})

    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] == "Dune (1965) — audiobook — for kimwatches"
  end

  test "request_denied omits the parenthetical when no reason was given" do
    expect_post()

    assert :ok = Discord.notify({:request_denied, request_with("kimwatches"), ""})

    assert_receive {:posted, %{"embeds" => [embed]}}
    assert embed["description"] == "Arrival (2016) — for kimwatches"
  end

  # A plex_username is externally sourced (from the linked Plex account) and Discord renders embed
  # text as markdown, so both of Discord's link syntaxes must die: the masked `[x](url)` form and
  # the bare `<url>` auto-link form. Dropping `:` and `/` is what makes this hold for any syntax,
  # rather than the ones we happened to think of.
  test "an attacker-chosen plex username cannot put a link in the admin's channel" do
    for evil <- [
          "[click](https://evil.tld)x",
          "<https://evil.tld>x",
          "`x`",
          "**x**"
        ] do
      expect_post()
      assert :ok = Discord.notify({:request_created, request_with(evil)})

      assert_receive {:posted, %{"embeds" => [embed]}}
      # Assert on the requester portion only — the title's "Arrival (2016)" has its own parens.
      [_title, name] = String.split(embed["description"], " — from ", parts: 2)

      refute name =~ "https://", "a URL scheme survived for #{inspect(evil)}"

      for char <- ["[", "]", "(", ")", "<", ">", "`", "*"] do
        refute String.contains?(name, char),
               "#{inspect(char)} survived for #{inspect(evil)}"
      end
    end
  end

  # A plex_username like "@everyone" survives the whitelist. It is inert in an embed only because
  # Discord does not resolve mentions there — the zero-width space keeps it inert if the text is
  # ever moved into `content`.
  test "a mention-shaped plex username cannot become a channel ping" do
    for {username, banned} <- [{"@everyone", "@everyone"}, {"@here", "@here"}] do
      expect_post()
      assert :ok = Discord.notify({:request_created, request_with(username)})

      assert_receive {:posted, %{"embeds" => [embed]}}
      refute embed["description"] =~ banned
    end
  end

  test "with no webhook configured it returns :ok and never posts" do
    original = Application.get_env(:cinder, Cinder.Notifier.Discord)
    on_exit(fn -> Application.put_env(:cinder, Cinder.Notifier.Discord, original) end)
    Application.put_env(:cinder, Cinder.Notifier.Discord, [])

    Req.Test.stub(Cinder.DiscordStub, fn _ -> flunk("should not POST with no webhook") end)

    assert :ok = Discord.notify({:movie_available, movie()})
    refute_receive {:posted, _}
  end

  test "a non-2xx response is swallowed (returns :ok, no raise)" do
    Req.Test.stub(Cinder.DiscordStub, fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end)
    capture_log(fn -> assert :ok = Discord.notify({:movie_available, movie()}) end)
  end

  test "health/0 returns {:error, :not_configured} with no webhook" do
    original = Application.get_env(:cinder, Cinder.Notifier.Discord)
    on_exit(fn -> Application.put_env(:cinder, Cinder.Notifier.Discord, original) end)
    Application.put_env(:cinder, Cinder.Notifier.Discord, [])

    assert {:error, :not_configured} = Discord.health()
  end

  # A refused user whose Plex username is the given (attacker-controlled) text. The email is set
  # to prove it never reaches the payload.
  defp refused(plex_username, step \\ :server_access),
    do:
      {:sign_in_refused, %User{id: 9, email: "kim@example.com", plex_username: plex_username},
       step}

  describe "sign_in_refused" do
    test "posts a red embed naming the user and the step in words, never the email" do
      expect_post()
      assert :ok = Discord.notify(refused("kim"))

      assert_receive {:posted, %{"embeds" => [embed], "allowed_mentions" => %{"parse" => []}}}
      assert embed["title"] == "🔒 Plex sign-in refused"

      assert embed["description"] ==
               "kim — their Plex account has no access to the household Plex server " <>
                 "(step server\\_access)"

      assert embed["color"] == 0xE74C3C
      refute Jason.encode!(embed) =~ "kim@example.com"
    end

    test "every step after the PIN check reads in words" do
      expect_post()

      for {step, words} <- [
            account: "plex.tv did not return their Plex account",
            server_machine_id: "Cinder could not read the household Plex server's id",
            owner_account:
              "Cinder could not read the Plex account that owns the household server",
            server_shares: "Cinder could not read who the household Plex server is shared with",
            server_access: "their Plex account has no access to the household Plex server",
            account_write: "Cinder could not save their account",
            later_step: "a sign-in step refused them"
          ] do
        assert :ok = Discord.notify(refused("kim", step))
        assert_receive {:posted, %{"embeds" => [embed]}}
        assert embed["description"] =~ "kim — #{words} (step ", inspect(step)
      end
    end
  end

  describe "health check events" do
    test "a failing Plex sign-in check posts a red embed with the reason in words" do
      expect_post()

      for {reason, words} <- [
            {:token_rejected, "plex.tv rejected the configured Plex token"},
            {:timeout, ":timeout"},
            {{:server_shares, {:plex_tv_status, 503}},
             "{:server\\_shares, {:plex\\_tv\\_status, 503}}"}
          ] do
        assert :ok = Discord.notify({:health_check_failed, :plex_signin, reason})
        assert_receive {:posted, %{"embeds" => [embed]}}
        assert embed["title"] == "🔴 Health check failing"
        assert embed["description"] == "Plex sign-in (owner account) — #{words}"
        assert embed["color"] == 0xE74C3C
      end
    end

    test "a recovered Plex sign-in check posts a green embed" do
      expect_post()
      assert :ok = Discord.notify({:health_check_recovered, :plex_signin})
      assert_receive {:posted, %{"embeds" => [embed]}}
      assert embed["title"] == "Health check passes again"
      assert embed["description"] == "Plex sign-in (owner account)"
      assert embed["color"] == 0x2ECC71
    end
  end
end
