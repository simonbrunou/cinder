defmodule CinderWeb.SettingsLiveTest do
  # async: false — saving mutates global Application env via load_into_env/0, and the
  # LiveView process needs the shared sandbox connection.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Cinder.CatalogFixtures
  import Mox

  alias Cinder.Settings

  setup :register_and_log_in_admin

  setup do
    keys = [Cinder.Subtitles.Provider.OpenSubtitles, :anime_preferences]
    original = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    on_exit(fn ->
      assert Map.new(keys, &{&1, Application.get_env(:cinder, &1)}) == original
    end)

    :ok
  end

  setup :reset_cinder_env
  setup :set_mox_global

  test "the library visibility report is empty when nothing lives under a dot-folder", %{
    conn: conn
  } do
    movie_fixture(%{
      title: "Clean",
      status: :available,
      file_path: "/lib/Clean (2020) {tmdb-1}/x.mkv"
    })

    {:ok, _lv, html} = live(conn, ~p"/settings")

    assert html =~ "Library visibility"
    assert html =~ "None found."
  end

  # #399: read-only report, computed from the stored file_path columns.
  test "the library visibility report lists a movie already living under a dot-folder", %{
    conn: conn
  } do
    movie_fixture(%{
      title: ".hack//Legend of the Twilight",
      status: :available,
      file_path: "/lib/.hackLegend of the Twilight (2003) {tmdb-1}/x.mkv"
    })

    {:ok, lv, html} = live(conn, ~p"/settings")

    assert html =~ "Library visibility"
    assert html =~ "1 file is hidden from your media server"
    assert has_element?(lv, "li", ".hack//Legend of the Twilight")
    assert html =~ "/lib/.hackLegend of the Twilight (2003) {tmdb-1}/x.mkv"
  end

  test "warns loudly when a stored secret cannot be decrypted, naming the field", %{conn: conn} do
    # No undecryptable secret yet → no alert.
    {:ok, _lv, html} = live(conn, ~p"/settings")
    refute html =~ "could not be decrypted"

    # A secret encrypted under a different SECRET_KEY_BASE can't be decrypted (here: not even
    # base64, the simplest undecryptable shape).
    Cinder.Repo.insert!(%Cinder.Settings.Setting{
      key: "tmdb_token",
      value: "@@@not-base64@@@",
      is_secret: true
    })

    {:ok, _lv, html} = live(conn, ~p"/settings")
    assert html =~ "undecryptable-secrets-alert"
    assert html =~ "could not be decrypted"
    # Names the affected setting by its label, not the raw key — and never the ciphertext.
    assert html =~ "TMDB API read token (v4 bearer)"
    refute html =~ "@@@not-base64@@@"
  end

  test "validates and saves the household timezone", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    html =
      lv
      |> form("#settings-form", %{
        "household_timezone" => "Not/A_Zone",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert html =~ "Enter a valid IANA timezone"
    assert has_element?(lv, "#household_timezone[aria-invalid=true]")

    # A generic field with help text points at both its help and its error.
    assert has_element?(
             lv,
             ~s|#household_timezone[aria-describedby="household_timezone-help household_timezone-error"]|
           )

    assert has_element?(lv, "#household_timezone-help", "IANA name used to decide")

    lv
    |> form("#settings-form", %{
      "household_timezone" => "Europe/Paris",
      "media_server_type" => "jellyfin"
    })
    |> render_submit()

    assert Settings.household_timezone() == "Europe/Paris"
  end

  # #772: /activity links an anime hold on subtitle languages here, with that group open.
  test "?group= opens the named group, and an unknown name opens nothing extra", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")
    refute has_element?(lv, "#settings-group-subtitles[open]")

    {:ok, lv, _html} = live(conn, ~p"/settings?group=subtitles")
    assert has_element?(lv, "#settings-group-subtitles[open]")
    refute has_element?(lv, "#settings-group-notifications[open]")

    {:ok, lv, _html} = live(conn, ~p"/settings?group=no_such_group")
    refute has_element?(lv, "#settings-group-subtitles[open]")
  end

  test "renders Anime defaults in display units and preserves safe values on validation", %{
    conn: conn
  } do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    assert has_element?(lv, "#anime-settings > summary", "Anime releases")
    assert has_element?(lv, "#anime_embedded_subtitle_mode option[value=require]")
    assert has_element?(lv, ~s|#anime_group_fallback_delay[type="number"][min="0"]|)

    html =
      lv
      |> form("#settings-form", %{
        "anime_embedded_subtitle_mode" => "prefer",
        "anime_preferred_groups" => "SubsPlease",
        "anime_blocked_groups" => "BadGroup",
        "anime_group_fallback_delay" => "-1",
        "subtitle_languages" => "en",
        "tmdb_token" => "must-never-echo",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert has_element?(lv, "#anime_embedded_subtitle_mode option[value=prefer][selected]")

    assert has_element?(
             lv,
             "#anime_group_fallback_delay[value='-1'][aria-invalid=true]"
           )

    refute html =~ "must-never-echo"
  end

  test "saving Anime defaults persists them and flashes success", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    html =
      lv
      |> form("#settings-form", %{
        "anime_embedded_subtitle_mode" => "require",
        "anime_preferred_groups" => "SubsPlease, Erai-Raws",
        "anime_blocked_groups" => "BadGroup",
        "anime_group_fallback_delay" => "12",
        "subtitle_languages" => "fr,en",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert html =~ "Settings saved."
    assert Settings.anime_defaults().group_fallback_delay == 43_200
    assert has_element?(lv, "#anime_group_fallback_delay[value='12']")
  end

  test "service patches preserve the form revision while a successful save resets it", %{
    conn: conn
  } do
    stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)
    {:ok, lv, _html} = live(conn, ~p"/settings")

    assert has_element?(lv, ~s|#settings-form[phx-hook="FormState"][data-form-revision="0"]|)
    lv |> element("button", "Test TMDB") |> render_click()
    assert has_element?(lv, ~s|#settings-form[data-form-revision="0"]|)

    lv
    |> form("#settings-form", %{"media_server_type" => "jellyfin"})
    |> render_submit()

    assert has_element?(lv, ~s|#settings-form[data-form-revision="1"]|)
  end

  test "tests both saved migration-source connections", %{conn: conn} do
    stub(Cinder.Library.RadarrMigrationSourceMock, :health, fn -> :ok end)
    stub(Cinder.Library.SonarrMigrationSourceMock, :health, fn -> {:error, :down} end)

    {:ok, lv, _html} = live(conn, ~p"/settings")

    lv |> element("button", "Test Radarr") |> render_click()
    lv |> element("button", "Test Sonarr") |> render_click()

    assert has_element?(lv, "#settings-group-migration", "OK")
    assert has_element?(lv, "#settings-group-migration", "Unreachable")
  end

  test "a Test button whose probe outlasts the budget reads Timed out and the page answers again",
       %{conn: conn} do
    # The indexer alone gets the shrunk budget, which `reset_cinder_env` restores. Waited out, it
    # would read OK.
    Application.put_env(:cinder, :health_probe_timeout_ms, %{"indexer" => 200})

    stub(Cinder.Acquisition.IndexerMock, :health, fn ->
      Process.sleep(5_000)
      :ok
    end)

    stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)

    {:ok, lv, _html} = live(conn, ~p"/settings")

    assert has_element?(lv, "#test-target-indexer", "Test Indexers")
    lv |> element("#test-target-indexer") |> render_click()
    # The badge reads Unreachable and names the reason in its title, and the reason shows as text.
    assert has_element?(lv, ~s|#settings-group-indexer .badge-error[title="Timed out"]|)

    assert has_element?(
             lv,
             "#settings-group-indexer #test-reason-indexer.text-error",
             "Timed out"
           )

    lv |> element("button", "Test TMDB") |> render_click()
    assert has_element?(lv, "#settings-group-tmdb .badge-success", "OK")
    refute has_element?(lv, "#test-reason-tmdb")
  end

  test "a Test event for an id no probe target has changes nothing", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")
    before = render(lv)

    for forged <- ["nope", "check_all", %{"x" => 1}, ["tmdb"]] do
      render_hook(lv, "test", %{"target" => forged})
      assert render(lv) == before
    end
  end

  test "shows a reachable SABnzbd configuration warning", %{conn: conn} do
    stub(Cinder.Download.SabnzbdClientMock, :health, fn ->
      {:warning, {:sabnzbd_config, [{:duplicate_handling, :series, 2}]}}
    end)

    {:ok, lv, _html} = live(conn, ~p"/settings")
    lv |> element("button", "Test Usenet client") |> render_click()

    assert has_element?(lv, "#settings-group-download .badge-warning", "Warning")

    assert has_element?(
             lv,
             ~s|#settings-group-download [title*="Series duplicate detection is enabled"]|
           )

    refute has_element?(lv, "#settings-group-download", "Unreachable")
  end

  test "invalid saves preserve safe values and expose the exact field error", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    html =
      lv
      |> form("#settings-form", %{
        "prowlarr_url" => "http://typed:9696",
        "movies_min_size" => "not-a-size",
        "torrent_client" => "qbittorrent",
        "clear_tmdb_token" => "on",
        "tmdb_token" => "must-never-echo",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert has_element?(lv, ~s|#prowlarr_url[value="http://typed:9696"]|)
    assert has_element?(lv, ~s|#movies_min_size[value="not-a-size"][aria-invalid="true"]|)
    assert has_element?(lv, "#movies_min_size[aria-describedby=movies_min_size-error]")

    assert has_element?(
             lv,
             "#movies_min_size-error",
             "Enter a number of GB (0 = no limit), or leave blank for the default."
           )

    assert has_element?(lv, ~s(option[value="qbittorrent"][selected]))
    assert has_element?(lv, ~s(input[name="clear_tmdb_token"][checked]))
    refute html =~ "must-never-echo"
    flash = lv |> element("#flash-error") |> render()
    refute flash =~ "movies_min_size"
    assert flash =~ "Movies: Min size (GB)"
    assert_push_event(lv, "focus-invalid", %{id: "movies_min_size"})
  end

  test "an unlisted upgrade cutoff preserves the choice and explains the error", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    lv
    |> form("#settings-form", %{
      "movies_preferred_resolutions" => "1080p, 720p",
      "movies_upgrade_cutoff" => "2160p",
      "media_server_type" => "jellyfin"
    })
    |> render_submit()

    assert has_element?(lv, "#movies_upgrade_cutoff[aria-invalid=true]")
    assert has_element?(lv, ~s|#movies_upgrade_cutoff option[value="2160p"][selected]|)
    assert has_element?(lv, "#movies_upgrade_cutoff-error", "Choose a cutoff included")
    assert_push_event(lv, "focus-invalid", %{id: "movies_upgrade_cutoff"})
  end

  test "rejects the top-level folder as an import boundary", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    lv
    |> form("#settings-form", %{
      "import_roots" => "/",
      "media_server_type" => "jellyfin"
    })
    |> render_submit()

    assert has_element?(
             lv,
             "#import_roots-error",
             "The top-level folder (/) is not allowed."
           )

    assert has_element?(
             lv,
             ~s|#import_roots[aria-describedby="import_roots-help import_roots-error"]|
           )

    assert Settings.get("import_roots") == nil
  end

  test "saving an Anime destination overlays it and rejects the filesystem root", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    lv
    |> form("#settings-form", %{
      "movies_anime_library_path" => "/srv/anime",
      "media_server_type" => "jellyfin"
    })
    |> render_submit()

    assert Settings.get("movies_anime_library_path") == "/srv/anime"
    assert Application.fetch_env!(:cinder, :movies_anime_library_path) == "/srv/anime"

    lv
    |> form("#settings-form", %{
      "movies_anime_library_path" => "/",
      "media_server_type" => "jellyfin"
    })
    |> render_submit()

    assert has_element?(lv, "#movies_anime_library_path-error", "top-level folder")

    assert has_element?(
             lv,
             ~s|#movies_anime_library_path[aria-describedby="movies_anime_library_path-help movies_anime_library_path-error"]|
           )

    assert Settings.get("movies_anime_library_path") == "/srv/anime"
  end

  test "never echoes a stored secret back to the client", %{conn: conn} do
    Settings.put("tmdb_token", "super-secret-token")

    {:ok, _lv, html} = live(conn, ~p"/settings")

    refute html =~ "super-secret-token"
    # The redacted placeholder signals it's set without revealing the value.
    assert html =~ "saved"
  end

  test "saves SMTP settings and never echoes the password back", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    html =
      lv
      |> form("#settings-form", %{
        "smtp_host" => "smtp.example.com",
        "smtp_port" => "587",
        "smtp_username" => "cinder",
        "smtp_password" => "super-secret-password",
        "smtp_from" => "cinder@example.com",
        "smtp_ssl" => "true",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert html =~ "Settings saved."
    refute html =~ "super-secret-password"

    assert Settings.get("smtp_host") == "smtp.example.com"
    assert Application.get_env(:cinder, Cinder.Mailer)[:relay] == "smtp.example.com"
    assert Application.get_env(:cinder, Cinder.Mailer)[:adapter] == Swoosh.Adapters.SMTP
    assert Application.get_env(:cinder, Cinder.Mailer)[:ssl] == true

    {:ok, _lv, html} = live(conn, ~p"/settings")
    refute html =~ "super-secret-password"
    assert html =~ "saved"
  end

  test "saves the generic webhook and never echoes its auth header back", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/settings")

    assert html =~ ~s(name="webhook_url")
    assert html =~ ~s(name="webhook_auth_header")

    html =
      lv
      |> form("#settings-form", %{
        "webhook_url" => "https://ntfy.example.com/cinder",
        "webhook_auth_header" => "Bearer must-never-echo",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert html =~ "Settings saved."
    refute html =~ "must-never-echo"

    assert Settings.get("webhook_url") == "https://ntfy.example.com/cinder"

    assert Application.get_env(:cinder, Cinder.Notifier.Webhook)[:url] ==
             "https://ntfy.example.com/cinder"

    assert Application.get_env(:cinder, Cinder.Notifier.Webhook)[:auth_header] ==
             "Bearer must-never-echo"

    {:ok, _lv, html} = live(conn, ~p"/settings")
    refute html =~ "must-never-echo"
  end

  # The standalone toggles save outside the main form, each through its own `Settings.put/2` call
  # that spells its key by hand. Every `save: :direct` definition with an input must write its own
  # key when its toggle flips on and off, so a renamed key whose put/2 call stayed behind fails.
  test "every standalone toggle writes its own definition's key", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")

    toggles =
      for %{save: :direct, render: render, key: key} <- Settings.definitions(),
          render != :none,
          do: key

    assert toggles != []

    for key <- toggles do
      form = element(lv, "form:has(input[name=#{key}])")
      [event] = form |> render() |> LazyHTML.from_fragment() |> LazyHTML.attribute("phx-change")

      render_change(form, %{key => "on"})
      assert Settings.get(key) == "true", "#{key}: toggling on did not write it"

      # Unticked, the browser sends the frame without the checkbox at all.
      render_change(lv, event, %{})
      assert Settings.get(key) == "false", "#{key}: toggling off did not write it"
    end
  end

  test "generating an API key shows it exactly once and never echoes it back", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/settings")

    assert html =~ "Generate API key"
    refute has_element?(lv, "#new-api-key")

    html = lv |> element("button", "Generate API key") |> render_click()

    assert html =~ "Copy this key now."
    assert [_, key] = Regex.run(~r|<code[^>]*>([A-Za-z0-9_-]{40,})</code>|, html)
    assert Cinder.ApiKey.valid?(key)

    # Re-mounting must not disclose it again: only the hash was persisted.
    {:ok, lv, html} = live(conn, ~p"/settings")
    refute html =~ key
    refute has_element?(lv, "#new-api-key")
    assert html =~ "Regenerate API key"
  end

  test "revoking an API key clears it", %{conn: conn} do
    Cinder.ApiKey.generate()
    {:ok, lv, _html} = live(conn, ~p"/settings")

    lv |> element("button", "Revoke API key") |> render_click()

    refute Cinder.ApiKey.configured?()
    refute has_element?(lv, "button", "Revoke API key")
  end

  # Both handlers took a bare `params` and indexed straight into it — `save_form/1` via `Access`
  # (ArgumentError), `toggle_auto_approve` via `Map.get/2` (BadMapError). A forged frame carrying
  # a list matched the clause, so the module catch-all could not ignore it, and the admin lost the
  # LiveView (and any unsaved form input) to a reconnect.
  test "a forged non-map payload is ignored rather than crashing the view", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings")
    auto_approve_before = Settings.auto_approve_all?()

    assert render_hook(lv, "save", ["forged"])
    assert render_hook(lv, "toggle_auto_approve", ["forged"])

    # A map container is not enough: save_form/1 reaches into the VALUES with String.trim/1 and
    # String.split/2, which raise on a non-binary just as Access does on a non-map.
    tv_max_before = Settings.get("tv_max_size")
    qbit_before = Settings.get("qbittorrent_enabled")

    for forged <- [%{"forged" => true}, ["x"], 7] do
      assert render_hook(lv, "save", %{"tv_max_size" => forged})
      assert render_hook(lv, "save", %{"import_roots" => forged})
      assert render_hook(lv, "save", %{"movies_upgrade_cutoff" => forged})
    end

    assert Process.alive?(lv.pid)
    assert Settings.auto_approve_all?() == auto_approve_before
    assert Settings.get("tv_max_size") == tv_max_before
    # The frame is dropped whole, not filtered: plan/1 reads an absent key as an unchecked box,
    # so a filtering implementation would have switched this toggle off instead of crashing.
    assert Settings.get("qbittorrent_enabled") == qbit_before
  end
end
