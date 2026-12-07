defmodule CinderWeb.MyRequestsLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.ConfigCase, only: [put_media_server_web_url: 1]

  import Mox
  import Phoenix.LiveViewTest
  import Cinder.CatalogFixtures, only: [seed_movie_state: 2]

  alias Cinder.Accounts.IpRateLimiter
  alias Cinder.Books
  alias Cinder.Books.{BookGrab, Grabs}
  alias Cinder.Requests

  setup do
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, :unavailable} end)
    stub(Cinder.Catalog.TMDBMock, :get_series, fn _ -> {:error, :unavailable} end)
    :ok
  end

  test "an admin's own request for a parked movie keeps the hint that says to open it",
       %{conn: conn} do
    admin = Cinder.AccountsFixtures.admin_fixture()

    # With no movie row for its TMDB id yet, the setup's TMDB stub makes `create_request/2` fail
    # for an admin, so a requester creates each request and the admin takes it over.
    hints =
      for {status, open_it} <- [
            no_match: "Open it to retry or adjust.",
            search_failed: "Open it to retry.",
            import_failed: "Open it to retry."
          ] do
        request = park_requested_movie(Cinder.AccountsFixtures.user_fixture(), status)

        request
        |> Ecto.Changeset.change(user_id: admin.id)
        |> Cinder.Repo.update!()

        {"#request-#{request.id}-hint", open_it}
      end

    {:ok, lv, _html} = live(log_in_user(conn, admin), ~p"/my-requests")

    for {hint, open_it} <- hints do
      assert has_element?(lv, hint, open_it)
      refute has_element?(lv, hint, "An admin can retry it.")
    end
  end

  defp park_requested_movie(user, status) do
    tmdb_id = System.unique_integer([:positive])
    title = "Parked at #{status}"

    {:ok, request} =
      Requests.create_request(user, %{
        target_type: "movie",
        target_id: tmdb_id,
        title: title,
        year: 1972
      })

    {:ok, movie} = Cinder.Catalog.add_movie(%{tmdb_id: tmdb_id, title: title, year: 1972})
    {:ok, _movie} = seed_movie_state(movie, %{status: status})
    request
  end

  test "a requester can cancel their own pending request", %{conn: conn} do
    user = Cinder.AccountsFixtures.user_fixture()

    {:ok, req} =
      Requests.create_request(user, %{target_type: "movie", target_id: 42, title: "Cancel me"})

    conn = log_in_user(conn, user)
    {:ok, lv, _html} = live(conn, ~p"/my-requests")

    lv |> element("#cancel-request-#{req.id}") |> render_click()
    lv |> element("#confirm-cancel-request-#{req.id} button", "Cancel request") |> render_click()

    refute has_element?(lv, "#request-#{req.id}")
    assert Cinder.Repo.get(Cinder.Requests.Request, req.id) == nil
  end

  test "a rate-limited cancel shows a flash and keeps the pending request", %{conn: conn} do
    previous = Application.get_env(:cinder, :ip_rate_limiting)
    Application.put_env(:cinder, :ip_rate_limiting, true)
    IpRateLimiter.reset()

    on_exit(fn ->
      IpRateLimiter.reset()

      if is_nil(previous),
        do: Application.delete_env(:cinder, :ip_rate_limiting),
        else: Application.put_env(:cinder, :ip_rate_limiting, previous)
    end)

    user = Cinder.AccountsFixtures.user_fixture()

    {:ok, req} =
      Requests.create_request(user, %{target_type: "movie", target_id: 42, title: "Keep me"})

    for _ <- 1..10, do: IpRateLimiter.check_and_register(:request_cancel, user.id)

    conn = log_in_user(conn, user)
    {:ok, lv, _html} = live(conn, ~p"/my-requests")

    lv |> element("#cancel-request-#{req.id}") |> render_click()

    html =
      lv
      |> element("#confirm-cancel-request-#{req.id} button", "Cancel request")
      |> render_click()

    assert html =~ "cancelled too many requests"
    assert has_element?(lv, "#request-#{req.id}")
    assert Cinder.Repo.get(Cinder.Requests.Request, req.id)
  end

  # #720: a season the server came to hold in full since its denial is refused on Request again.
  test "Request again on a season the server now holds in full says so and files nothing", %{
    conn: conn
  } do
    user = Cinder.AccountsFixtures.user_fixture()
    admin = Cinder.AccountsFixtures.admin_fixture()

    {:ok, req} =
      Requests.create_request(user, %{
        target_type: "season",
        target_id: 1399,
        season_number: 1,
        title: "GoT"
      })

    {:ok, _} = Requests.deny_request(req, admin, "not now")

    stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
      {:ok,
       %{
         tmdb_id: 1399,
         title: "GoT",
         year: 2011,
         seasons: [%{season_number: 1, episode_count: 10}]
       }}
    end)

    Cinder.Repo.insert!(%Cinder.Catalog.MediaServerSeason{
      tmdb_id: 1399,
      season_number: 1,
      episode_count: 10,
      item_id: "plex:77"
    })

    {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/my-requests")
    lv |> element("#request-again-#{req.id}") |> render_click()
    render_async(lv)

    assert has_element?(lv, "#flash-info", "is already on the media server.")
    assert [%{id: id, status: :denied}] = Requests.list_for_user(user)
    assert id == req.id
  end

  describe "a book row is not a movie row" do
    setup do
      id = Integer.to_string(System.unique_integer([:positive]))

      {:ok, work} =
        Cinder.Books.upsert_work(%{
          title: "Denied Book #{id}",
          identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
        })

      %{work: work}
    end

    test "Request again on a denied book request carries its media kind", %{
      conn: conn,
      work: work
    } do
      user = Cinder.AccountsFixtures.user_fixture()
      admin = Cinder.AccountsFixtures.admin_fixture()

      {:ok, req} =
        Requests.create_request(user, %{
          target_type: "book",
          target_id: work.id,
          media_kind: :ebook
        })

      {:ok, _} = Requests.deny_request(req, admin, "not now")

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      lv |> element("#request-again-#{req.id}") |> render_click()
      render_async(lv)

      assert Enum.any?(
               Requests.list_for_user(user),
               &(&1.status == :pending and &1.target_id == work.id and &1.media_kind == :ebook)
             )
    end
  end

  describe "book target availability and holds (#494)" do
    setup do
      id = Integer.to_string(System.unique_integer([:positive]))

      {:ok, work} =
        Cinder.Books.upsert_work(%{
          title: "Tracked Book #{id}",
          identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
        })

      {:ok, profile} =
        Cinder.Catalog.create_profile(%{name: "Ebooks #{id}", kind: :ebook, handling: :standard})

      %{work: work, profile: profile}
    end

    defp approve_book(user, admin, work, media_kind, profile) do
      {:ok, request} =
        Requests.create_request(user, %{
          target_type: "book",
          target_id: work.id,
          media_kind: media_kind
        })

      {:ok, approved} = Requests.approve_request(request, admin, profile)
      {approved, hd(Books.list_targets(work))}
    end

    # PR #557 review finding: Books.Grabs.track/2 broadcasts {:book_grab_updated, grab} on this
    # same topic on every transfer-metrics tick (normally every five seconds while a book
    # download is active), but this page renders no book-grab metrics. Before the fix the
    # catch-all handle_info/2 re-ran load/1 on every one of those ticks, hitting the DB with a
    # full reload (movies, series, requests, issues, settings, book target states) it could
    # never show anything for.
    test "a book-grab progress broadcast does not trigger a reload", %{
      conn: conn,
      work: work,
      profile: profile
    } do
      user = Cinder.AccountsFixtures.user_fixture()
      admin = Cinder.AccountsFixtures.admin_fixture()

      {_request, target} = approve_book(user, admin, work, :ebook, profile)

      grab =
        %BookGrab{}
        |> BookGrab.changeset(%{
          book_target_id: target.id,
          download_id: "grab-progress-#{target.id}",
          download_protocol: :torrent
        })
        |> Cinder.Repo.insert!()

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      {_result, events} =
        Cinder.TelemetryHelpers.capture([:cinder, :repo, :query], fn ->
          {:ok, _updated} = Grabs.track(grab, %{download_progress: 42})
          render(lv)
        end)

      refute Enum.any?(events, fn {_measurements, metadata} ->
               is_binary(metadata.query) and String.contains?(metadata.query, ~s(FROM "requests"))
             end)
    end
  end

  # A row from before #770, when a target type with no approval adapter could still be filed:
  # Request again would only be refused, so the row doesn't offer it (#770).
  for type <- ["series", "episode"] do
    test "a denied #{type} request offers no Request again action", %{conn: conn} do
      user = Cinder.AccountsFixtures.user_fixture()

      req =
        Cinder.Repo.insert!(%Cinder.Requests.Request{
          user_id: user.id,
          target_type: unquote(type),
          target_id: 1399,
          title: "Legacy #{unquote(type)}",
          status: :denied,
          denial_reason: "not now"
        })

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      assert has_element?(lv, "#request-#{req.id}", "Legacy #{unquote(type)}")
      assert has_element?(lv, "#myrequests-request-status-#{req.id}", "Denied")
      refute has_element?(lv, "#request-again-#{req.id}")

      # A forged event for the hidden action is ignored, not answered with "Try again".
      render_hook(lv, "request_again", %{"id" => to_string(req.id)})
      render_async(lv)

      refute has_element?(lv, "#flash-error")
      assert [%{id: id}] = Requests.list_for_user(user)
      assert id == req.id
    end
  end

  describe "season pipeline progress" do
    test "shows episode progress and a downloading badge while a season is still filling",
         %{conn: conn} do
      user = Cinder.AccountsFixtures.user_fixture()

      series = Cinder.CatalogFixtures.series_fixture(%{title: "Prog Show"})
      season = Cinder.CatalogFixtures.season_fixture(series, %{season_number: 2})

      Cinder.CatalogFixtures.episode_fixture(season, %{
        episode_number: 1,
        file_path: "/lib/Prog Show/Season 02/s02e01.mkv"
      })

      downloading = Cinder.CatalogFixtures.episode_fixture(season, %{episode_number: 2})
      Cinder.CatalogFixtures.episode_fixture(season, %{episode_number: 3})

      # An active grab on episode 2 → the season reads as downloading.
      {:ok, _grab} = Cinder.Catalog.create_grab("season-dl", :torrent, [downloading.id])

      {:ok, req} =
        Requests.create_request(user, %{
          target_type: "season",
          target_id: series.tmdb_id,
          season_number: 2,
          title: "Prog Show",
          year: 2008
        })

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      assert has_element?(
               lv,
               "#request-#{req.id}-season-progress",
               "1 of 3 episodes available"
             )

      assert has_element?(lv, "#request-#{req.id} .badge", "Downloading")
    end
  end

  describe "Open in media server on an available row" do
    test "an available season row links to the media server", %{conn: conn} do
      put_media_server_web_url("https://plex.example.com")
      user = Cinder.AccountsFixtures.user_fixture()

      series = Cinder.CatalogFixtures.series_fixture(%{title: "Done Show"})
      season = Cinder.CatalogFixtures.season_fixture(series, %{season_number: 1})

      Cinder.CatalogFixtures.episode_fixture(season, %{
        episode_number: 1,
        file_path: "/lib/Done Show/Season 01/s01e01.mkv"
      })

      {:ok, _} =
        Requests.create_request(user, %{
          target_type: "season",
          target_id: series.tmdb_id,
          season_number: 1,
          title: "Done Show",
          year: 2008
        })

      conn = log_in_user(conn, user)
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      assert has_element?(lv, ".badge", "Available")
      assert has_element?(lv, ~s(a[href="https://plex.example.com"]), "Open in Plex")
    end
  end

  describe "report an issue" do
    setup %{conn: conn} do
      user = Cinder.AccountsFixtures.user_fixture()
      tmdb_id = System.unique_integer([:positive])

      {:ok, _} =
        Requests.create_request(user, %{target_type: "movie", target_id: tmdb_id, title: "Dune"})

      {:ok, movie} = Cinder.Catalog.add_movie(%{tmdb_id: tmdb_id, title: "Dune"})
      {:ok, _} = seed_movie_state(movie, %{status: :available})

      %{conn: log_in_user(conn, user), tmdb_id: tmdb_id}
    end

    test "an available row offers the action and files a report", %{conn: conn, tmdb_id: tmdb_id} do
      {:ok, lv, _html} = live(conn, ~p"/my-requests")

      request_id = report_request_id(lv)
      assert has_element?(lv, "#report-issue-#{request_id}")

      lv |> element("#report-issue-#{request_id}") |> render_click()

      lv
      |> form("#report-form-#{request_id}", %{"category" => "subtitles", "detail" => "no subs"})
      |> render_submit()

      assert render(lv) =~ "Your report was sent"
      assert [report] = Cinder.Issues.list_open()
      assert report.target_id == tmdb_id
      assert report.category == :subtitles
      assert report.detail == "no subs"

      # Now that a report is open, the action is replaced by the "Reported" pill.
      refute has_element?(lv, "#report-issue-#{request_id}")
      assert render(lv) =~ "Reported"
    end
  end

  defp report_request_id(lv) do
    [_, id] = Regex.run(~r/report-issue-(\d+)/, render(lv))
    id
  end
end
