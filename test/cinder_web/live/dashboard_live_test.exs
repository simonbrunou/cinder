defmodule CinderWeb.DashboardLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.BoundedWalkHelpers
  import Cinder.ConfigCase, only: [put_env: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Mox

  alias Cinder.{Accounts, Catalog, Health, Requests}
  alias Cinder.Accounts.Scope
  alias Cinder.Catalog.MovieLifecycle
  alias Cinder.Library.BoundedWalk

  import Cinder.CatalogFixtures

  setup :set_mox_global
  setup :verify_on_exit!

  # Each worker's poll stamps last-run into process-global :persistent_term (PollerSkeleton's
  # `status/0`); erase all four so a run triggered here can't bleed into another test/suite.
  setup do
    on_exit(fn ->
      :persistent_term.erase({Cinder.Download.Poller, :last_run})
      :persistent_term.erase({Cinder.Download.TvPoller, :last_run})
      :persistent_term.erase({Cinder.Catalog.Refresher, :last_run})
      :persistent_term.erase({Cinder.Subtitles.Sweeper, :last_run})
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

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  describe "as an admin" do
    setup :register_and_log_in_admin

    test "shows the six maintenance actions with plain-language labels", %{conn: conn} do
      {:ok, lv, html} = live(conn, ~p"/dashboard")

      for id <-
            ~w(movie-pipeline tv-pipeline series-refresh subtitle-backfill scan-movies scan-tv) do
        assert html =~ ~s(id="maintenance-#{id}")
      end

      assert has_element?(lv, "p.font-medium", "Check monitored series for updates")
      assert has_element?(lv, "p", "Check TMDB for changes to monitored series and episodes.")

      assert has_element?(
               lv,
               ~s|#maintenance-series-refresh[aria-label="Run now: Check monitored series for updates"]|
             )

      assert has_element?(lv, "p.font-medium", "Find missing subtitles")
      assert has_element?(lv, "p", "Find missing subtitles for imported movies and episodes.")

      assert has_element?(
               lv,
               ~s|#maintenance-subtitle-backfill[aria-label="Run now: Find missing subtitles"]|
             )

      refute has_element?(lv, "p.font-medium", "Monitored series refresh")
      refute has_element?(lv, "p.font-medium", "Subtitle backfill")
    end

    test "renders an interpolated maintenance aria-label in French", %{
      conn: conn,
      user: admin
    } do
      assert {:ok, _admin} = Accounts.update_user_locale(admin, %{locale: "fr"})
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      assert has_element?(
               lv,
               ~s|#maintenance-subtitle-backfill[aria-label="Exécuter maintenant : Rechercher les sous-titres manquants"]|
             )
    end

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

    test "movie and TV scan actions pass the intended library kind", %{conn: conn} do
      expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
      expect(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      lv |> element("#maintenance-scan-movies") |> render_click()
      render_async(lv)
      assert has_element?(lv, "#maintenance-result-scan-movies", "Completed")

      lv |> element("#maintenance-scan-tv") |> render_click()
      render_async(lv)
      assert has_element?(lv, "#maintenance-result-scan-tv", "Completed")
    end

    test "a completed maintenance action emits one completion notification", %{conn: conn} do
      Cinder.TestNotifier.subscribe()
      expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      lv |> element("#maintenance-scan-movies") |> render_click()
      render_async(lv)

      assert_receive {:notify, {:maintenance_completed, :scan_movies}}
      refute_receive {:notify, _}
    end

    test "only the running action is disabled", %{conn: conn} do
      parent = self()

      expect(Cinder.Library.MediaServerMock, :scan, fn :movies ->
        send(parent, {:scan_started, self()})

        receive do
          :finish_scan -> :ok
        end
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      lv |> element("#maintenance-scan-movies") |> render_click()
      assert_receive {:scan_started, task}

      assert has_element?(lv, "#maintenance-scan-movies[disabled]")

      assert has_element?(
               lv,
               ~s(#maintenance-scan-movies[aria-label="Running: Movie library scan"])
             )

      refute has_element?(lv, "#maintenance-scan-tv[disabled]")

      send(task, :finish_scan)
      render_async(lv)
      assert has_element?(lv, "#maintenance-result-scan-movies", "Completed")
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

    test "a returned scan error produces a failure result and logs the reason", %{conn: conn} do
      Cinder.TestNotifier.subscribe()
      expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> {:error, :unavailable} end)
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      log =
        capture_log(fn ->
          lv |> element("#maintenance-scan-movies") |> render_click()
          render_async(lv)
        end)

      assert has_element?(lv, "#maintenance-result-scan-movies", "Failed")
      refute has_element?(lv, "#maintenance-scan-movies[disabled]")
      assert log =~ "maintenance scan_movies failed: :unavailable"
      assert_receive {:notify, {:maintenance_failed, :scan_movies, :unavailable}}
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

    test "shows stats, the health panel, and recent activity", %{conn: conn} do
      {:ok, _} = Catalog.add_movie(%{tmdb_id: 1, title: "Arrival", year: 2016})

      {:ok, lv, html} = live(conn, ~p"/dashboard")
      assert html =~ "Dashboard"
      assert html =~ "Recent activity"
      assert html =~ "Arrival"
      # health resolves asynchronously
      assert render_async(lv) =~ "OK"
    end

    test "health rows carry the probe target's id and label, and name a chosen adapter", %{
      conn: conn
    } do
      stub(Cinder.Download.ClientMock, :health, fn -> {:error, :econnrefused} end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      assert has_element?(lv, "#dash-health-status-tmdb")
      assert has_element?(lv, "#dashboard-health li:has(#dash-health-status-indexer)", "Indexers")
      assert has_element?(lv, "#dashboard-health li", "Open Library")
      assert has_element?(lv, "#dashboard-health li", "Movies library")

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-torrent)",
               "ClientMock"
             )

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-torrent)",
               "Unreachable"
             )

      refute has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-indexer)",
               "IndexerMock"
             )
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

    test "shows a reachable SABnzbd configuration warning in amber", %{conn: conn} do
      stub(Cinder.Download.SabnzbdClientMock, :health, fn ->
        {:warning, {:sabnzbd_config, [{:folder_max_length, 60}]}}
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      assert has_element?(lv, "#dashboard-health .badge-warning", "Warning")
      assert has_element?(lv, "#dashboard-health p.text-warning", "Folder name limit is 60")
    end

    test "renders recent movie download progress", %{conn: conn} do
      movie = movie_fixture(%{status: :downloading})

      {:ok, _} =
        MovieLifecycle.track(movie, %{
          download_progress: 0.42,
          download_speed: 1_500_000,
          download_eta: 90
        })

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      assert render(lv) =~ "42%"
    end

    test "shows a movie paused by its download client", %{conn: conn} do
      movie = movie_fixture(%{status: :downloading})
      {:ok, _} = MovieLifecycle.track(movie, %{client_paused: true})

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      assert has_element?(lv, "#dash-movie-status-#{movie.id}", "Paused by download client")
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

    # A pending row from before #770: the dashboard queue says why, like `/requests` does.
    test "approving a request no approval can create says it isn't supported", %{conn: conn} do
      req =
        Cinder.Repo.insert!(%Cinder.Requests.Request{
          user_id: Cinder.AccountsFixtures.user_fixture().id,
          target_type: "series",
          target_id: 1399,
          title: "Legacy series",
          status: :pending
        })

      tv = Enum.find(Catalog.list_profiles(:tv), &(&1.handling == :standard))
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      # The row offers no approve form (#883): a forged event still reaches the domain refusal.
      render_submit(lv, "approve", %{"_id" => to_string(req.id), "profile_id" => to_string(tv.id)})

      render_async(lv)

      assert has_element?(lv, "#flash-error", "This kind of request isn't supported yet.")
      assert Cinder.Repo.get(Cinder.Requests.Request, req.id).status == :pending
    end

    # The dashboard used to fall through to its generic message here (#810): retrying cannot
    # succeed until someone signs in as a live admin, so it says so, as `/requests` does.
    test "approving after the admin's account was deleted says to sign in again", %{
      conn: conn,
      user: admin
    } do
      req = pending_movie_request(Cinder.AccountsFixtures.user_fixture())
      standard = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :standard))
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      other_admin = Cinder.AccountsFixtures.admin_fixture()
      assert {:ok, _, _} = Accounts.delete_user(other_admin, admin)

      lv
      |> form("#dashboard-approval-form-#{req.id}", %{
        "_id" => to_string(req.id),
        "profile_id" => to_string(standard.id)
      })
      |> render_submit()

      render_async(lv)

      assert has_element?(
               lv,
               "#flash-error",
               "Your admin account was deleted. Sign in again to approve requests."
             )

      assert Cinder.Repo.get(Cinder.Requests.Request, req.id).status == :pending
    end

    # Any other refusal reads as `/requests` reads it, "try again" included (#810).
    test "an approval that fails for another reason asks to try again", %{conn: conn} do
      req = pending_movie_request(Cinder.AccountsFixtures.user_fixture())
      standard = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :standard))
      stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _ -> {:error, :timeout} end)
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      lv
      |> form("#dashboard-approval-form-#{req.id}", %{
        "_id" => to_string(req.id),
        "profile_id" => to_string(standard.id)
      })
      |> render_submit()

      render_async(lv)

      assert has_element?(
               lv,
               "#flash-error",
               "Couldn't approve that request. Please try again."
             )

      assert Cinder.Repo.get(Cinder.Requests.Request, req.id).status == :pending
    end

    # A row from before #770 that no approval can create still lists so the admin can deny it,
    # but offers no approve form that only fails (#883).
    for type <- ["series", "episode"] do
      test "a pending #{type} request offers no approve form, only Deny", %{conn: conn} do
        req =
          Cinder.Repo.insert!(%Cinder.Requests.Request{
            user_id: Cinder.AccountsFixtures.user_fixture().id,
            target_type: unquote(type),
            target_id: 1399,
            title: "Legacy #{unquote(type)}",
            status: :pending
          })

        {:ok, lv, _html} = live(conn, ~p"/dashboard")

        assert has_element?(lv, "#pending-#{req.id}", "Legacy #{unquote(type)}")
        refute has_element?(lv, "#dashboard-approval-form-#{req.id}")
        assert has_element?(lv, "#pending-#{req.id} button[phx-click='start_deny']")
      end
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

    test "shows an Anime proposal and lets the admin confirm Standard instead", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      anime = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :anime))
      standard = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :standard))

      req =
        pending_movie_request(requester, %{
          proposed_profile_id: anime.id,
          proposed_media_profile: :anime
        })

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      selector = "#dashboard-approval-profile-#{req.id}"
      form = "#dashboard-approval-form-#{req.id}"
      assert has_element?(lv, "#{selector} option[value='#{anime.id}'][selected]")

      lv
      |> form(form, %{"_id" => to_string(req.id), "profile_id" => to_string(standard.id)})
      |> render_submit()

      render_async(lv)

      assert Catalog.get_movie_by_tmdb_id(req.target_id).media_profile == :standard
    end

    test "explicitly confirms an Anime proposal from the dashboard", %{conn: conn} do
      requester = Cinder.AccountsFixtures.user_fixture()
      anime = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :anime))

      req =
        pending_movie_request(requester, %{
          proposed_profile_id: anime.id,
          proposed_media_profile: :anime
        })

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      lv
      |> form("#dashboard-approval-form-#{req.id}", %{
        "_id" => to_string(req.id),
        "profile_id" => to_string(anime.id)
      })
      |> render_submit()

      render_async(lv)

      assert Catalog.get_movie_by_tmdb_id(req.target_id).media_profile == :anime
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

    test "an :upgrading movie counts as in-pipeline", %{conn: conn} do
      {:ok, movie} =
        Catalog.add_movie(%{
          tmdb_id: System.unique_integer([:positive]),
          title: "Blade Runner"
        })

      {:ok, _} = seed_movie_state(movie, %{status: :upgrading})
      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      # With exactly one movie — the :upgrading one — the in-pipeline stat must read 1.
      # Assert the count on the "In pipeline" stat card, not the static label (which is
      # always present): if :upgrading weren't in @pipeline this would render 0.
      assert lv |> element("div.items-baseline", "In pipeline") |> render() =~
               ~r{tabular-nums">\s*1\s*</span>}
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

    test "shows the pending accounts count linking to /users", %{conn: conn} do
      Cinder.AccountsFixtures.user_fixture()
      |> Ecto.Changeset.change(active: false)
      |> Cinder.Repo.update!()

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      assert lv |> element("div.items-baseline", "Pending accounts") |> render() =~
               ~r{tabular-nums">\s*1\s*</span>}

      assert has_element?(lv, ~s|a[href="/users"]|, "Pending accounts")
    end

    test "the pending accounts count live-updates when an admin activates a waiting account", %{
      conn: conn,
      user: admin
    } do
      pending =
        Cinder.AccountsFixtures.user_fixture()
        |> Ecto.Changeset.change(active: false)
        |> Cinder.Repo.update!()

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      assert lv |> element("div.items-baseline", "Pending accounts") |> render() =~
               ~r{tabular-nums">\s*1\s*</span>}

      {:ok, _} = Cinder.Accounts.activate_user(admin, pending)

      assert lv |> element("div.items-baseline", "Pending accounts") |> render() =~
               ~r{tabular-nums">\s*0\s*</span>}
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

    test "a download folder with a stuck walk has a row naming it until the walk returns and " <>
           "Recheck runs",
         %{conn: conn, downloads: downloads} do
      walk = wedge_walks_under(downloads)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      row = "#dashboard-health li:has(#dash-health-status-stuck_walk_1)"
      assert has_element?(lv, row, "Folder read still running")
      assert has_element?(lv, "#{row} p.text-warning", downloads)

      assert has_element?(
               lv,
               "#{row} p.text-warning",
               "Cinder can refuse new reads of this folder, imports from it included."
             )

      assert has_element?(lv, "#{row} .badge-warning", "Warning")
      assert has_element?(lv, "#dash-health-status-tmdb")
      refute has_element?(lv, "#dash-health-status-stuck_walk_2")
      refute has_element?(lv, "#dash-health-status-stuck_walk_cap")

      release_walk(walk)
      lv |> element("button[phx-click=recheck_health]") |> render_click()
      render_async(lv)

      assert has_element?(lv, "#dash-health-status-tmdb")
      refute has_element?(lv, "#dash-health-status-stuck_walk_1")
      refute has_element?(lv, "#dashboard-health li", downloads)
    end

    test "Recheck reads a walk that got stuck after the panel loaded", %{
      conn: conn,
      downloads: downloads
    } do
      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)
      refute has_element?(lv, "#dash-health-status-stuck_walk_1")

      wedge_walks_under(downloads)
      lv |> element("button[phx-click=recheck_health]") |> render_click()
      render_async(lv)

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-stuck_walk_1) p.text-warning",
               downloads
             )
    end

    test "a stuck walk under a folder that is not a download folder names it, and says Cinder " <>
           "can refuse new reads of it, not imports",
         %{conn: conn} do
      library = "/tmp/cinder-948-library-#{System.unique_integer([:positive])}"
      wedge_walks_under(library)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      row = "#dashboard-health li:has(#dash-health-status-stuck_walk_1)"
      assert has_element?(lv, "#{row} p.text-warning", library)

      assert has_element?(
               lv,
               "#{row} p.text-warning",
               "Cinder can refuse new reads of this folder."
             )

      refute has_element?(lv, row, "imports")
    end

    test "two walks stuck under one folder have a row each, and reach the cap", %{
      conn: conn,
      downloads: downloads
    } do
      test = self()

      # Both walks start before either counts as stuck; each counts once its caller dies (#1168).
      callers =
        for _caller <- 1..2 do
          start_supervised!(
            {Task,
             fn -> BoundedWalk.run(downloads, fn -> hang_walk(test) end, timeout_ms: 10_000) end},
            id: make_ref()
          )
        end

      for _walk <- 1..2 do
        assert_receive {:walking, walk}
        release_walk_on_exit(walk)
      end

      capture_log(fn ->
        Enum.each(callers, &kill/1)
        :sys.get_state(BoundedWalk)
      end)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")
      render_async(lv)

      for n <- 1..2 do
        assert has_element?(
                 lv,
                 "#dashboard-health li:has(#dash-health-status-stuck_walk_#{n}) p.text-warning",
                 downloads
               )
      end

      refute has_element?(lv, "#dash-health-status-stuck_walk_3")
      assert has_element?(lv, "#dash-health-status-stuck_walk_cap")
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

    test "a guard that does not answer leaves the other health rows and adds no stuck-walk row",
         %{conn: conn, downloads: downloads} do
      wedge_walks_under(downloads)
      guard = Process.whereis(BoundedWalk)
      # Registered after the walk's release, so it runs first: the release waits on the guard.
      on_exit(fn -> :sys.resume(guard) end)
      :sys.suspend(guard)

      log =
        capture_log(fn ->
          {:ok, lv, _html} = live(conn, ~p"/dashboard")
          render_async(lv, 5_000)

          assert has_element?(lv, "#dash-health-status-tmdb")
          refute has_element?(lv, "#dash-health-status-health_check")
          refute has_element?(lv, "#dash-health-status-stuck_walk_1")
        end)

      assert log =~ "could not read the stuck directory walks"
    end

    test "a stuck walk adds no probe target, so no /settings Test button and no /setup gate", %{
      downloads: downloads
    } do
      wedge_walks_under(downloads)

      refute Enum.any?(Health.targets(), &String.starts_with?(&1.id, "stuck_walk"))
      refute Enum.any?(Health.check_all(), &String.starts_with?(&1.id, "stuck_walk"))
    end
  end

  describe "disk space (as an admin)" do
    setup :register_and_log_in_admin
    setup :reset_cinder_env

    test "shows free/total space for a configured, readable root", %{conn: conn} do
      dir =
        Path.join(
          System.tmp_dir!(),
          "cinder-dashboard-disk-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      Application.put_env(:cinder, :movies_library_path, dir)
      Application.delete_env(:cinder, :tv_library_path)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      # Disk stats resolve asynchronously (a slow/hung `df` must not block render).
      assert render_async(lv) =~ "Disk space"
      assert has_element?(lv, "#disk-movies", "free of")
    end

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

    test "always shows a Database row for the DB volume", %{conn: conn} do
      Application.put_env(:cinder, :movies_library_path, System.tmp_dir!())
      Application.delete_env(:cinder, :tv_library_path)

      {:ok, lv, _html} = live(conn, ~p"/dashboard")

      render_async(lv)
      assert has_element?(lv, "#disk-database", "Database")
    end
  end

  test "non-admins are redirected away from /dashboard", %{conn: _conn} do
    conn = build_conn() |> log_in_user(Cinder.AccountsFixtures.user_fixture())
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/dashboard")
  end

  test "signed_in_path is /dashboard for admins, / for users" do
    admin = Scope.for_user(Cinder.AccountsFixtures.admin_fixture())
    user = Scope.for_user(Cinder.AccountsFixtures.user_fixture())

    assert CinderWeb.UserAuth.signed_in_path(%{assigns: %{current_scope: admin}}) == "/dashboard"
    assert CinderWeb.UserAuth.signed_in_path(%{assigns: %{current_scope: user}}) == "/"
    assert CinderWeb.UserAuth.signed_in_path(%{assigns: %{}}) == "/"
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

    test "the source row reads Indexers and names the source by its option label", %{conn: conn} do
      lv = rows(conn)
      assert has_element?(lv, "#dashboard-health li:has(#dash-health-status-indexer)", "Indexers")

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-indexer)",
               "(Built-in)"
             )

      Req.Test.stub(Cinder.ProwlarrStub, &Plug.Conn.send_resp(&1, 200, "[]"))
      put_env(:indexer_source, Prowlarr)
      lv = rows(conn)

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-indexer)",
               "(Prowlarr)"
             )

      put_env(:indexer_source, Cinder.Acquisition.IndexerMock)
      lv = rows(conn)
      assert has_element?(lv, "#dashboard-health li:has(#dash-health-status-indexer)", "Indexers")
      refute has_element?(lv, "#dashboard-health li:has(#dash-health-status-indexer)", "(")
    end

    test "with no indexer added, the source row is red and says so", %{conn: conn} do
      lv = rows(conn)
      row = "#dashboard-health li:has(#dash-health-status-indexer)"
      assert has_element?(lv, row <> " p.text-error", "No indexer added")
      assert has_element?(lv, "#dash-health-status-indexer.badge-error")
    end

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

    test "the French page words a Test that got a query error", %{conn: conn, user: admin} do
      assert {:ok, _admin} = Accounts.update_user_locale(admin, %{locale: "fr"})
      refused = indexer!("Refused")
      query_error_test!(refused)

      lv = rows(conn)

      assert has_element?(
               lv,
               indexer_row(refused) <> " p.text-warning",
               "Pas encore de réponse. Dernier test à 12:00 : Requête refusée (code 201)"
             )
    end

    test "every line counts its wait from the instant the check judged the states",
         %{conn: conn} do
      limited = indexer!("Limited")
      :written = IndexerStatus.record(limited, {:limit, at(1_500)}, @now)
      # One usable indexer makes the source row a warning that lists the limited one.
      :written = "Usable" |> indexer!() |> IndexerStatus.record(:success, @now)

      # The check reads the clock first and gets 12:00; any later read, such as one at render,
      # gets 13:00, past the limit's end.
      reads = :counters.new(1, [])

      put_env(Native,
        clock: fn ->
          :counters.add(reads, 1, 1)
          if :counters.get(reads, 1) == 1, do: @now, else: at(3_600)
        end
      )

      lv = rows(conn)
      waiting = "Limit reached: searching again at 12:25 (in 25 min)"
      assert has_element?(lv, indexer_row(limited) <> " p.text-warning", waiting)

      assert has_element?(
               lv,
               "#dashboard-health li:has(#dash-health-status-indexer) p.text-warning",
               "Limited: " <> waiting
             )

      assert :counters.get(reads, 1) == 1
    end

    test "a backoff that ended says the next search asks the indexer again", %{conn: conn} do
      due = indexer!("Due")
      :written = IndexerStatus.record(due, :timeout, at(-120))
      ended = indexer!("Ended")
      :written = IndexerStatus.record(ended, :timeout, at(-7_200))
      :written = IndexerStatus.record(ended, {:limit, at(-3_000)}, at(-3_600))

      lv = rows(conn)

      assert has_element?(
               lv,
               indexer_row(due) <> " p.text-warning",
               "Backoff ended at 11:59: Timed out, 1 failure in a row. The next search asks it again"
             )

      assert has_element?(
               lv,
               indexer_row(ended) <> " p.text-warning",
               "Limit ended at 11:10, after 1 failure in a row: the next search asks it again"
             )
    end

    test "a failure backoff after HTTP 410 or 404 names its Prowlarr cause", %{conn: conn} do
      gone = indexer!("Gone")
      :written = IndexerStatus.record(gone, {:http_status, 410}, @now)
      missing = indexer!("Missing")
      :written = IndexerStatus.record(missing, {:http_status, 404}, @now)
      other = indexer!("Other")
      :written = IndexerStatus.record(other, {:http_status, 503}, @now)

      lv = rows(conn)
      assert has_element?(lv, indexer_row(gone), "Disabled in Prowlarr, 1 failure in a row")
      assert has_element?(lv, indexer_row(missing), "Not found in Prowlarr, 1 failure in a row")
      assert has_element?(lv, indexer_row(other), "HTTP 503, 1 failure in a row")
    end

    test "times show in the household's zone, with the date when not today", %{conn: conn} do
      put_env(:household_timezone, "Asia/Tokyo")
      today = indexer!("Today")
      :written = IndexerStatus.record(today, :success, at(-3_600))
      earlier = indexer!("Earlier")
      :written = IndexerStatus.record(earlier, :success, at(-86_400))

      lv = rows(conn)
      assert has_element?(lv, indexer_row(today), "Last answered at 20:00")
      assert has_element?(lv, indexer_row(earlier), "Last answered on Nov 25 at 21:00")
    end

    test "a disabled indexer gets no row", %{conn: conn} do
      on = indexer!("On")
      off = indexer!("Off")
      {:ok, _off} = Cinder.Indexers.set_enabled(nil, off.id, off.lock_version, false)

      lv = rows(conn)
      assert has_element?(lv, "#dash-health-status-indexer-#{on.id}")
      refute has_element?(lv, "#dash-health-status-indexer-#{off.id}")
    end

    test "the French page translates the source label and keeps the indexer's name", %{
      conn: conn,
      user: admin
    } do
      assert {:ok, _admin} = Accounts.update_user_locale(admin, %{locale: "fr"})
      movies = indexer!("Movies")
      :written = IndexerStatus.record(movies, :success, at(-3_600))
      indexer!("Shows")

      lv = rows(conn)
      source = "#dashboard-health li:has(#dash-health-status-indexer)"
      assert has_element?(lv, source, "Indexeurs")
      assert has_element?(lv, source, "(Intégré)")

      assert has_element?(
               lv,
               source <> " p.text-warning",
               "Shows : Pas encore vérifié : appuyez sur Tester dans les Paramètres"
             )

      assert has_element?(lv, indexer_row(movies), "Movies")
      refute has_element?(lv, indexer_row(movies), "Films")
      assert has_element?(lv, indexer_row(movies), "Dernière réponse à 11:00")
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
