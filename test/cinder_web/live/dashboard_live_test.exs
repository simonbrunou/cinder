defmodule CinderWeb.DashboardLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.BoundedWalkHelpers
  import Cinder.ConfigCase, only: [put_env: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Mox

  alias Cinder.{Catalog, Requests}
  alias Cinder.Library.BoundedWalk

  setup :set_mox_global
  setup :verify_on_exit!

  # Each worker's poll stamps last-run, and the subtitle sweeper's start stamps next-run, into
  # process-global :persistent_term (PollerSkeleton's `status/0`); erase them all so a run
  # triggered here can't bleed into another test/suite.
  setup do
    on_exit(fn ->
      :persistent_term.erase({Cinder.Download.Poller, :last_run})
      :persistent_term.erase({Cinder.Download.TvPoller, :last_run})
      :persistent_term.erase({Cinder.Catalog.Refresher, :last_run})
      :persistent_term.erase({Cinder.Subtitles.Sweeper, :last_run})
      :persistent_term.erase({Cinder.Subtitles.Sweeper, :next_run})
    end)

    :ok
  end

  setup do
    # Dashboard runs Health.check_all/0 in a start_async task (separate process) → global mocks.
    stub(Cinder.Acquisition.IndexerMock, :health, fn -> :ok end)
    stub(Cinder.Books.PrimaryMetadataMock, :provider, fn -> :openlibrary end)
    stub(Cinder.Books.SecondaryMetadataMock, :provider, fn -> :hardcover end)
    stub(Cinder.Books.PrimaryMetadataMock, :health, fn -> :ok end)
    stub(Cinder.Books.SecondaryMetadataMock, :health, fn -> :ok end)
    stub(Cinder.Download.ClientMock, :health, fn -> :ok end)
    stub(Cinder.Download.SabnzbdClientMock, :health, fn -> :ok end)
    stub(Cinder.Library.MediaServerMock, :health, fn -> :ok end)
    stub(Cinder.Library.AudiobookServerMock, :health, fn -> :ok end)
    stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)
    # config/test.exs configures Plex, so the Plex sign-in row runs its probe.
    stub(Cinder.Accounts.PlexAuthMock, :account, fn _token, _opts -> {:ok, %{id: 1}} end)
    stub(Cinder.Accounts.PlexAuthMock, :server_machine_id, fn _opts -> {:ok, "machine-1"} end)

    stub(Cinder.Accounts.PlexAuthMock, :server_share_ids, fn _token, _id, _opts -> {:ok, []} end)

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      {:ok,
       %{
         tmdb_id: id,
         imdb_id: nil,
         title: "Dune",
         year: 2021,
         poster_path: nil,
         original_language: "en"
       }}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _ -> {:ok, []} end)
    :ok
  end

  defp pending_movie_request(requester, attrs \\ %{}) do
    {:ok, req} =
      Requests.create_request(
        requester,
        Map.merge(
          %{
            target_type: "movie",
            target_id: System.unique_integer([:positive]),
            title: "Dune",
            year: 2021
          },
          attrs
        )
      )

    req
  end

  describe "as an admin" do
    setup :register_and_log_in_admin

    for {id, worker} <- [
          {"movie-pipeline", Cinder.Download.Poller},
          {"tv-pipeline", Cinder.Download.TvPoller},
          {"series-refresh", Cinder.Catalog.Refresher},
          {"subtitle-backfill", Cinder.Subtitles.Sweeper}
        ] do
      @tag worker: worker
      test "#{id} runs its supervised worker once", %{conn: conn, worker: worker} do
        start_supervised!({worker, interval: 60_000})
        {:ok, lv, _html} = live(conn, ~p"/dashboard")

        lv |> element("#maintenance-#{unquote(id)}") |> render_click()

        render_async(lv)
        assert has_element?(lv, "#maintenance-result-#{unquote(id)}", "Completed")
      end
    end

    test "concurrent actions retain independent results", %{conn: conn} do
      stub(Cinder.Library.MediaServerMock, :scan, fn
        :movies -> :ok
        :tv -> {:error, :unavailable}
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      log =
        capture_log(fn ->
          lv |> element("#maintenance-scan-movies") |> render_click()
          lv |> element("#maintenance-scan-tv") |> render_click()
          render_async(lv)
        end)

      assert has_element?(lv, "#maintenance-result-scan-movies", "Completed")
      assert has_element?(lv, "#maintenance-result-scan-tv", "Failed")
      assert log =~ "maintenance scan_tv failed: :unavailable"
    end

    test "a forged duplicate event does not start or notify twice", %{conn: conn} do
      parent = self()
      Cinder.TestNotifier.subscribe()

      stub(Cinder.Library.MediaServerMock, :scan, fn :movies ->
        send(parent, {:scan_started, self()})

        receive do
          :finish_scan -> :ok
        end
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      lv |> element("#maintenance-scan-movies") |> render_click()
      assert_receive {:scan_started, task}
      refute_receive {:notify, _}

      render_click(lv, "run_maintenance", %{"action" => "scan-movies"})
      refute_receive {:scan_started, _other_task}, 100
      refute_receive {:notify, _}

      send(task, :finish_scan)
      render_async(lv)
      assert_receive {:notify, {:maintenance_completed, :scan_movies}}
      refute_receive {:notify, _}
    end

    test "a missing worker produces a failure result", %{conn: conn} do
      Cinder.TestNotifier.subscribe()
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      log =
        capture_log(fn ->
          lv |> element("#maintenance-movie-pipeline") |> render_click()
          render_async(lv)
        end)

      assert has_element?(lv, "#maintenance-result-movie-pipeline", "Failed")
      refute has_element?(lv, "#maintenance-movie-pipeline[disabled]")
      assert log =~ "maintenance movie_pipeline failed:"
      assert log =~ ":noproc"
      assert_receive {:notify, {:maintenance_failed, :movie_pipeline, _reason}}
      refute_receive {:notify, _}
    end

    test "the Plex sign-in row says what it checks, and why it fails", %{conn: conn} do
      stub(Cinder.Accounts.PlexAuthMock, :server_share_ids, fn _token, _id, _opts ->
        {:error, {:plex_tv_status, 401}}
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      row = "#dashboard-health li:has(#dash-health-status-plex_signin)"
      assert has_element?(lv, row, "Plex sign-in (owner account)")

      assert has_element?(
               lv,
               "#dash-health-help-plex_signin",
               "Checks that plex.tv returns the owner's account and who the household server " <>
                 "is shared with, for the owner's Plex token."
             )

      assert has_element?(
               lv,
               row <> " .text-error",
               "plex.tv rejected the Plex token"
             )

      refute has_element?(lv, "#dash-health-help-media_server")
    end

    test "a held book target says so on the dashboard too", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      id = Integer.to_string(System.unique_integer([:positive]))

      {:ok, profile} =
        Catalog.create_profile(%{name: "Ebooks #{id}", kind: :ebook, handling: :standard})

      {:ok, work} =
        Cinder.Books.upsert_work(%{
          title: "Held Book #{id}",
          identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
        })

      {:ok, req} =
        Cinder.Requests.create_request(requester, %{
          target_type: "book",
          target_id: work.id,
          media_kind: :ebook
        })

      {:ok, target} = Cinder.Books.ensure_target(work, :ebook)

      {:ok, _} =
        Cinder.Books.transition_target(target, %{status: :held, hold_reason: "identity conflict"},
          expect: :unmonitored
        )

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      lv
      |> form("#dashboard-approval-form-#{req.id}", %{
        "_id" => to_string(req.id),
        "profile_id" => to_string(profile.id)
      })
      |> render_submit()

      render_async(lv)

      assert render(lv) =~ "on hold"
      assert Cinder.Repo.get(Cinder.Requests.Request, req.id).status == :pending
    end

    test "approving from the dashboard behaves identically to /requests", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      req = pending_movie_request(requester)
      standard = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :standard))

      {:ok, lv, html} = live(conn, ~p"/dashboard")
      assert html =~ "Dune"

      lv
      |> form("#dashboard-approval-form-#{req.id}", %{
        "_id" => to_string(req.id),
        "profile_id" => to_string(standard.id)
      })
      |> render_submit()

      render_async(lv)

      refute has_element?(lv, "#flash-error")
      assert Cinder.Repo.get(Cinder.Requests.Request, req.id).status == :approved
      movie = Catalog.get_movie_by_tmdb_id(req.target_id)
      assert movie.status == :requested
      assert movie.media_profile == :standard
    end

    test "denying from the dashboard records the reason", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      req = pending_movie_request(requester)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      lv |> element("#pending-#{req.id} button", "Deny") |> render_click()

      lv
      |> form("#pending-#{req.id} form[phx-submit='deny']", %{reason: "Already own it"})
      |> render_submit()

      render(lv)

      reloaded = Cinder.Repo.get(Cinder.Requests.Request, req.id)
      assert reloaded.status == :denied
      assert reloaded.denial_reason == "Already own it"
    end

    # The tile reads the same phases as the beacon pill: an anime hold is not in flight, and only
    # the operator clears it, so it needs attention (#772).
    test "an anime-held movie is not in the pipeline and needs attention", %{conn: conn} do
      {:ok, movie} =
        Catalog.add_movie(%{tmdb_id: System.unique_integer([:positive]), title: "Akira"})

      {:ok, _held} = Catalog.set_anime_hold(movie, "subtitle_language_required")
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      tile = lv |> element("div.items-baseline", "In pipeline") |> render()
      assert tile =~ ~r{tabular-nums">\s*0\s*</span>}
      assert tile =~ "1 movie needs attention"
      refute tile =~ "parked"
    end

    test "shows an empty pending state when there is nothing to approve", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/dashboard")
      assert html =~ "Nothing to approve"
    end

    test "the pending queue shows a non-default Audio pick, but not the default", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      pending_movie_request(requester, %{preferred_language: "dual"})
      pending_movie_request(requester, %{preferred_language: "original"})

      {:ok, _lv, html} = live(conn, ~p"/dashboard")

      assert html =~ "Audio: French + original"
      refute html =~ "Audio: Original"
    end
  end

  # The app's guard is global, so these tests wedge walks in it from this `async: false` module.
  describe "stuck folder reads (#948)" do
    setup :register_and_log_in_admin

    setup do
      downloads = "/tmp/cinder-948-downloads-#{System.unique_integer([:positive])}"
      # A trailing slash: the guard keys a walk by the expanded path, which has none.
      put_env(:import_roots, [downloads <> "/"])
      %{downloads: downloads}
    end

    test "with two walks stuck, the panel also says Cinder can refuse any new folder read", %{
      conn: conn,
      downloads: downloads
    } do
      library = "/tmp/cinder-948-library-#{System.unique_integer([:positive])}"
      wedge_walks_under(downloads)
      wedge_walks_under(library)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      assert has_element?(lv, "#dashboard-health li", downloads)
      assert has_element?(lv, "#dashboard-health li", library)
      assert has_element?(lv, "#dash-health-status-stuck_walk_2")

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-stuck_walk_cap) p.text-warning",
               "until fewer than two remain, Cinder can refuse any new folder read, imports from " <>
                 "every download folder included"
             )
    end

    test "a walk a restarted guard took over has a row with no path until it returns", %{
      conn: conn,
      downloads: downloads
    } do
      walk = wedge_walks_under(downloads)
      # Registered after the walk's release, so it runs first: the release waits on the guard.
      on_exit(fn -> Supervisor.restart_child(Cinder.Supervisor, BoundedWalk) end)
      :ok = Supervisor.terminate_child(Cinder.Supervisor, BoundedWalk)
      {:ok, _guard} = Supervisor.restart_child(Cinder.Supervisor, BoundedWalk)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      row = "#dashboard-health li:has(#dash-health-status-stuck_walk_1)"

      assert has_element?(
               lv,
               "#{row} p.text-warning",
               "running when Cinder's folder-read guard restarted"
             )

      refute has_element?(lv, "#dashboard-health li", downloads)

      release_walk(walk)
      lv |> element("button[phx-click=recheck_health]") |> render_click()
      render_async(lv)

      refute has_element?(lv, "#dash-health-status-stuck_walk_1")
    end
  end

  describe "disk space (as an admin)" do
    setup :register_and_log_in_admin
    setup :reset_cinder_env

    test "degrades to an Unavailable row for a configured but unreadable root", %{conn: conn} do
      path = "/nonexistent/cinder-dashboard-disk-#{System.unique_integer([:positive])}"
      Application.put_env(:cinder, :movies_library_path, path)
      Application.delete_env(:cinder, :tv_library_path)

      Application.put_env(:cinder, :disk_stats_stub, fn
        ^path -> {:error, :enoent}
        _other -> {:ok, %{free_bytes: 1_000, total_bytes: 2_000}}
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      render_async(lv)
      assert has_element?(lv, "#disk-movies", "Unavailable")
      refute has_element?(lv, "#disk-movies", "free of")
    end

    test "shows the no-library-path hint but still the Database row when none configured", %{
      conn: conn
    } do
      Application.delete_env(:cinder, :movies_library_path)
      Application.delete_env(:cinder, :tv_library_path)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      assert render_async(lv) =~ "No library paths configured"
      # The database volume is always monitored, so its row shows even with no library paths set.
      assert has_element?(lv, "#disk-database", "Database")
    end
  end

  test "non-admins are redirected away from /dashboard", %{conn: _conn} do
    conn = build_conn() |> log_in_user(Cinder.AccountsFixtures.user_fixture())
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/dashboard")
  end

  describe "native indexer rows (#1657)" do
    alias Cinder.Acquisition.IndexerSource.{Native, Prowlarr}
    alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus

    setup :register_and_log_in_admin

    @now ~U[2026-11-26 12:00:00Z]

    setup do
      put_env(Native, clock: fn -> @now end)
      put_env(:indexer_source, Native)
      :ok
    end

    defp indexer!(name, overrides \\ %{}) do
      host = name |> String.downcase() |> String.replace(" ", "-")

      Cinder.NewznabFixtures.indexer!(
        :newznab,
        "#{host}.example",
        Map.put(overrides, :name, name)
      )
    end

    defp at(seconds), do: DateTime.add(@now, seconds, :second)

    defp rows(conn) do
      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)
      lv
    end

    defp indexer_row(indexer),
      do: "#dashboard-health li:has(#dash-health-status-indexer-#{indexer.id})"

    test "each state shows its detail line and colour, in the household's zone", %{conn: conn} do
      # 12:00 UTC is 21:00 in Tokyo, so an until-time from 15:00 UTC falls on Nov 27 there.
      put_env(:household_timezone, "Asia/Tokyo")
      usable = indexer!("Usable")
      :written = IndexerStatus.record(usable, :success, at(-3_600))
      fresh = indexer!("Fresh")
      failing = indexer!("Failing")
      # Level 1 ends at 11:54:20; the second failure climbs to level 2, 5 minutes from 11:59:30.
      :written = IndexerStatus.record(failing, :timeout, at(-400))
      :written = IndexerStatus.record(failing, :timeout, at(-30))
      limited = indexer!("Limited")
      :written = IndexerStatus.record(limited, {:limit, at(6_720)}, @now)
      tomorrow = indexer!("Tomorrow")
      :written = IndexerStatus.record(tomorrow, {:limit, at(43_200)}, @now)
      rejected = indexer!("Rejected")
      :written = IndexerStatus.record(rejected, {:rejected_credentials, {:code, 101}}, @now)
      unauthorized = indexer!("Unauthorized")

      :written =
        IndexerStatus.record(unauthorized, {:rejected_credentials, {:http_status, 401}}, @now)

      # A Cardigann login that met its image captcha records this (#1681).
      captcha = indexer!("Captcha")

      :written =
        IndexerStatus.record(captcha, {:rejected_credentials, :captcha_required}, @now)

      flare = indexer!("Flare", %{flaresolverr: true})
      locked = indexer!("Locked")
      :ok = Cinder.NewznabFixtures.undecryptable!(locked)

      lv = rows(conn)

      for {indexer, class, text} <- [
            {usable, "text-success", "Last answered at 20:00"},
            {fresh, "text-warning", "Not checked yet: press Test in Settings"},
            {failing, "text-warning",
             "Backing off until 21:04 (in 4 min): Timed out, 2 failures in a row"},
            {limited, "text-warning", "Limit reached: searching again at 22:52 (in 1 h 52 min)"},
            {tomorrow, "text-warning",
             "Limit reached: searching again on Nov 27 at 09:00 (in 12 h)"},
            {rejected, "text-error", "API key rejected (code 101): update it in Settings"},
            {unauthorized, "text-error", "API key rejected (HTTP 401): update it in Settings"},
            {captcha, "text-error", "Login needs a captcha: solve it in Settings"},
            {flare, "text-error", "Not supported: FlareSolverr"},
            {locked, "text-error", "Credentials can't be decrypted: re-enter them"}
          ] do
        assert has_element?(lv, indexer_row(indexer), indexer.name)
        assert has_element?(lv, indexer_row(indexer) <> " p.#{class}", text)
      end

      assert has_element?(lv, "#dash-health-status-indexer-#{usable.id}.badge-success")
      assert has_element?(lv, "#dash-health-status-indexer-#{fresh.id}.badge-warning")

      for indexer <- [fresh, failing, limited, tomorrow],
          do: assert(has_element?(lv, "#dash-health-status-indexer-#{indexer.id}.badge-warning"))

      for indexer <- [rejected, unauthorized, captcha, flare, locked],
          do: assert(has_element?(lv, "#dash-health-status-indexer-#{indexer.id}.badge-error"))
    end

    # Cinder reached an indexer that rejected its API key, so its row's badge reads as the
    # indexers table in /settings does (#1799); the Indexers row keeps Unreachable under either
    # source.
    test "a red indexer row reads Needs attention, not Unreachable", %{conn: conn} do
      rejected = indexer!("Rejected")
      :written = IndexerStatus.record(rejected, {:rejected_credentials, {:code, 101}}, @now)
      badge = "#dash-health-status-indexer-#{rejected.id}"

      lv = rows(conn)
      assert has_element?(lv, badge, "Needs attention")
      refute has_element?(lv, badge, "Unreachable")
      assert has_element?(lv, badge <> ".badge-error")
      assert has_element?(lv, badge <> ~s([data-kindle="badge-error|Needs attention"]))
      assert has_element?(lv, badge <> " .hero-exclamation-circle")
      refute has_element?(lv, badge <> " .hero-exclamation-triangle")

      assert has_element?(
               lv,
               badge <> ~s{[title="API key rejected (code 101): update it in Settings"]}
             )

      assert has_element?(lv, "#dash-health-status-indexer.badge-error", "Unreachable")

      Req.Test.stub(Cinder.ProwlarrStub, &Plug.Conn.send_resp(&1, 500, ""))
      put_env(:indexer_source, Prowlarr)
      lv = rows(conn)
      assert has_element?(lv, ~s(#dash-health-status-indexer[title="HTTP 500"]), "Unreachable")
    end

    # A Test answered with a query error leaves the status never checked (#1779): the row names
    # that Test instead of asking for one.
    defp query_error_test!(indexer) do
      Cinder.NewznabFixtures.refuse_queries(URI.parse(indexer.base_url).host)
      assert Native.test_indexer(indexer.id) == {:ok, %{outcome: {:query_error, 201}, at: @now}}
    end

    test "an indexer whose Test got a query error names that Test, in yellow", %{conn: conn} do
      put_env(:household_timezone, "Asia/Tokyo")
      refused = indexer!("Refused")
      query_error_test!(refused)
      fresh = indexer!("Fresh")

      lv = rows(conn)
      line = "Not answered yet. Last Test at 21:00: Query refused (code 201)"
      assert has_element?(lv, indexer_row(refused) <> " p.text-warning", line)
      assert has_element?(lv, "#dash-health-status-indexer-#{refused.id}.badge-warning")

      assert has_element?(
               lv,
               indexer_row(fresh) <> " p.text-warning",
               "Not checked yet: press Test in Settings"
             )

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-indexer) p.text-error",
               "Refused: " <> line
             )
    end

    # #1791: a held indexer that backs off names the backoff, then the hold, on its own line.
    test "a held indexer in a failure backoff shows the backoff and the hold", %{conn: conn} do
      alias Cinder.DefinitionFixtures

      put_env(:indexer_adapters, %{
        newznab: Cinder.Acquisition.Indexer.Newznab,
        cardigann: Cinder.Acquisition.Indexer.Cardigann
      })

      base = DefinitionFixtures.definition()
      DefinitionFixtures.mirror!(base)
      held = DefinitionFixtures.cardigann!(base, %{"password" => "x"})
      :written = IndexerStatus.record(held, :success, @now)
      :written = IndexerStatus.record(held, :timeout, @now)
      usable = DefinitionFixtures.cardigann!(base, %{"password" => "x"})
      :written = IndexerStatus.record(usable, :success, @now)

      DefinitionFixtures.mirror!(
        DefinitionFixtures.definition("tracker", %{"description" => "https://new.invalid/"})
      )

      lv = rows(conn)
      hold = "Definition update held: it would send credentials to new hosts"

      assert has_element?(
               lv,
               indexer_row(held) <> " p.text-warning",
               "Backing off until 12:01 (in 1 min): Timed out, 1 failure in a row"
             )

      assert has_element?(lv, "#dash-health-definition-indexer-#{held.id}.text-warning", hold)

      # A usable held indexer words the hold in its one reason line, with no second line.
      assert has_element?(lv, indexer_row(usable) <> " p.text-warning", hold)
      refute has_element?(lv, "#dash-health-definition-indexer-#{usable.id}")
    end
  end
end
