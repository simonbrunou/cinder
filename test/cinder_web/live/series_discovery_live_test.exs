defmodule CinderWeb.SeriesDiscoveryLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.ConfigCase, only: [put_media_server_web_url: 1, put_media_server_web_url: 2]
  import Phoenix.LiveViewTest
  import Mox
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Cinder.CatalogFixtures

  alias Cinder.Catalog.MediaServerSeasons

  setup :set_mox_global

  setup do
    stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
      {:ok,
       %{
         tmdb_id: 1399,
         tvdb_id: 1,
         title: "GoT",
         year: 2011,
         poster_path: nil,
         # Season 0 (Specials) + two real seasons — used by Bug B test
         seasons: [%{season_number: 0}, %{season_number: 1}, %{season_number: 2}]
       }}
    end)

    # The "More like this" rail fetches off-process on mount; default it empty so it stays absent
    # unless a test opts in.
    stub(Cinder.Catalog.TMDBMock, :recommended_tv, fn _id, _locale -> {:ok, []} end)

    :ok
  end

  test "renders series metadata (synopsis, genres, rating, air date) and a cast strip", %{
    conn: conn
  } do
    stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
      {:ok,
       %{
         tmdb_id: 1399,
         tvdb_id: 1,
         title: "GoT",
         year: 2011,
         poster_path: nil,
         overview: "Nine noble families fight for control.",
         genres: ["Drama", "Fantasy"],
         vote_average: 8.4,
         first_air_date: ~D[2011-04-17],
         cast: [
           %{tmdb_id: 22_970, name: "Peter Dinklage", character: "Tyrion", profile_path: "/p.jpg"}
         ],
         seasons: [%{season_number: 1}]
       }}
    end)

    conn = log_in_user(conn, Cinder.AccountsFixtures.user_fixture())
    {:ok, lv, html} = live(conn, ~p"/series/tmdb/1399")

    assert html =~ "Nine noble families fight for control."
    assert html =~ "Fantasy"
    assert html =~ "8.4"
    assert html =~ "2011"
    assert html =~ "Peter Dinklage"
    assert has_element?(lv, ~s(a[href="/person/tmdb/22970"]))
  end

  # One test per option, so a server the options list renders here or fails by name.
  for %{value: value, name: name} <- Cinder.Settings.Registry.media_servers() do
    test "names the #{value} server by its option's product name", %{conn: conn} do
      put_media_server_web_url(unquote(value), "https://#{unquote(value)}.example.com")

      series = series_fixture(%{tmdb_id: 1399})
      season = season_fixture(series, %{season_number: 1})
      _episode = episode_fixture(season, %{file_path: "/tv/got-s01e01.mkv"})

      conn = log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())
      {:ok, lv, _html} = live(conn, ~p"/series/tmdb/1399")

      assert has_element?(
               lv,
               ~s(a[href="https://#{unquote(value)}.example.com"]),
               "Open in #{unquote(name)}"
             )
    end
  end

  test "uses the reconciled series deep link instead of the server front door", %{conn: conn} do
    put_media_server_web_url("https://plex.example.com")

    series = series_fixture(%{tmdb_id: 1399})
    season = season_fixture(series, %{season_number: 1})
    _episode = episode_fixture(season, %{file_path: "/tv/got-s01e01.mkv"})

    assert {:ok, [_]} =
             Cinder.Catalog.reconcile_media_server_items(:tv, [
               %{tmdb_id: 1399, id: "plex:machine-1:99"}
             ])

    conn = log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())
    {:ok, lv, _html} = live(conn, ~p"/series/tmdb/1399")

    assert has_element?(
             lv,
             ~s(a[href="https://plex.example.com/web/index.html#!/server/machine-1/details?key=%2Flibrary%2Fmetadata%2F99"]),
             "Open in Plex"
           )
  end

  test "requesting a season carries only a validated profile proposal", %{conn: conn} do
    user = Cinder.AccountsFixtures.user_fixture()
    anime = Enum.find(Cinder.Catalog.list_profiles(:tv), &(&1.handling == :anime))
    conn = log_in_user(conn, user)
    {:ok, lv, _} = live(conn, ~p"/series/tmdb/1399")

    lv
    |> form("#series-profile-form", %{"proposed_profile_id" => to_string(anime.id)})
    |> render_change()

    lv |> element(~s(button[phx-value-season="2"]), "Request") |> render_click()
    render_async(lv)

    assert [%{proposed_profile_id: profile_id, proposed_media_profile: :anime}] =
             Cinder.Requests.list_for_user(user)

    assert profile_id == anime.id

    render_hook(lv, "set_profile", %{"proposed_profile_id" => "forged"})
    assert render(lv) =~ "GoT"
  end

  test "Request all seasons stops at the quota and reports how many were submitted", %{conn: conn} do
    user = Cinder.AccountsFixtures.user_fixture()
    {:ok, user} = user |> Ecto.Changeset.change(request_quota: 1) |> Cinder.Repo.update()
    conn = log_in_user(conn, user)
    {:ok, lv, _} = live(conn, ~p"/series/tmdb/1399")

    lv |> element("button", "Request all seasons") |> render_click()
    html = render_async(lv)

    # Only the first season fit under the quota-of-1; the fan-out halted before the second.
    assert [%{season_number: 1, status: :pending}] = Cinder.Requests.list_for_user(user)
    assert html =~ "Requested 1 season of"
    assert html =~ "Stopped at your request limit"
  end

  defp stub_got(fields) do
    series = got(fields)
    stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 -> {:ok, series} end)
  end

  defp got(fields),
    do:
      Map.merge(%{tmdb_id: 1399, tvdb_id: 1, title: "GoT", year: 2011, poster_path: nil}, fields)

  defp stub_season_episode_counts do
    stub_got(%{
      seasons: [
        %{season_number: 1, episode_count: 10},
        %{season_number: 2, episode_count: 10},
        %{season_number: 3, episode_count: nil}
      ]
    })
  end

  defp server_season(number, count),
    do: %{
      tmdb_id: 1399,
      season_number: number,
      episode_count: count,
      item_id: "plex:machine-1:77"
    }

  test "a season already on the media server reads Available for a show Cinder never added", %{
    conn: conn
  } do
    stub_season_episode_counts()
    put_media_server_web_url("https://plex.example.com")

    {:ok, :replaced} =
      MediaServerSeasons.replace([
        server_season(1, 10),
        server_season(2, 4),
        server_season(3, 6)
      ])

    user = Cinder.AccountsFixtures.user_fixture()
    conn = log_in_user(conn, user)
    {:ok, lv, _html} = live(conn, ~p"/series/tmdb/1399")

    # Every TMDB episode is on the server: Available, no Request button.
    assert has_element?(lv, "#seriesdiscovery-season-status-1", "Available")
    refute has_element?(lv, ~s(button[phx-value-season="1"]))

    # Partly there: the count shows and the season stays requestable.
    assert has_element?(lv, "#seriesdiscovery-season-progress-2", "4 of 10 episodes available")
    assert has_element?(lv, ~s(button[phx-value-season="2"]), "Request")

    # TMDB gives no episode total: the count alone, never Available.
    assert has_element?(lv, "#seriesdiscovery-season-progress-3", "6 episodes available")
    assert has_element?(lv, ~s(button[phx-value-season="3"]), "Request")

    # The server item deep-links even though Cinder has no series row to reconcile.
    assert has_element?(
             lv,
             ~s(a[href="https://plex.example.com/web/index.html#!/server/machine-1/details?key=%2Flibrary%2Fmetadata%2F77"]),
             "Open in Plex"
           )

    lv |> element("button", "Request all seasons") |> render_click()
    render_async(lv)

    assert Cinder.Requests.list_for_user(user) |> Enum.map(& &1.season_number) |> Enum.sort() ==
             [2, 3]
  end

  # Seasons 1 and 2 each list 10 episodes on TMDB, announced ones included. `{season, episode}` of
  # the last and next episodes to air.
  defp stub_airing(last, next), do: stub_got(airing_fields(last, next))

  defp airing_fields({last_season, last_episode}, {next_season, next_episode}) do
    %{
      seasons: [
        %{season_number: 1, episode_count: 10},
        %{season_number: 2, episode_count: 10}
      ],
      last_episode_to_air: %{season_number: last_season, episode_number: last_episode},
      next_episode_to_air: %{season_number: next_season, episode_number: next_episode}
    }
  end

  defp request_season_1(user) do
    {:ok, request} =
      Cinder.Requests.create_request(user, %{
        target_type: "season",
        target_id: 1399,
        season_number: 1,
        title: "GoT",
        year: 2011,
        poster_path: nil
      })

    request
  end

  # Season 1 airs up to E09 with E10 next, and the server holds all 9: "Up to date, airing".
  defp open_airing_page(conn) do
    stub_airing({1, 9}, {1, 10})
    {:ok, :replaced} = MediaServerSeasons.replace([server_season(1, 9)])

    conn = log_in_user(conn, Cinder.AccountsFixtures.user_fixture())
    {:ok, lv, _html} = live(conn, ~p"/series/tmdb/1399")
    assert has_element?(lv, "#seriesdiscovery-season-status-1", "Up to date, airing")
    assert has_element?(lv, ~s(button[phx-value-season="1"]), "Request")
    lv
  end

  # Stubs `get_series` with GoT as `stub_airing/2` builds it, and reports each call the page
  # makes. A call from the test process (a request the test creates reads TMDB too) goes
  # unreported.
  defp stub_counted_airing(last, next) do
    series = got(airing_fields(last, next))
    test = self()

    stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
      if self() != test, do: send(test, :tmdb_series_read)
      {:ok, series}
    end)
  end

  defp failed_read(:raise), do: raise("TMDB stub crash")
  defp failed_read(reply), do: reply

  defp broadcast_series(message), do: Phoenix.PubSub.broadcast(Cinder.PubSub, "series", message)

  test "settings and request broadcasts refresh the page from the held TMDB answer", %{
    conn: conn
  } do
    stub_airing({1, 9}, {1, 10})
    {:ok, :replaced} = MediaServerSeasons.replace([server_season(1, 9)])
    user = Cinder.AccountsFixtures.user_fixture()
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/series/tmdb/1399")
    stub_counted_airing({1, 10}, {2, 1})

    Phoenix.PubSub.broadcast(Cinder.PubSub, "settings", :settings_updated)
    request_season_1(user)
    render_async(lv)

    refute_received :tmdb_series_read
    assert has_element?(lv, "#seriesdiscovery-season-status-1", "Pending")
    assert has_element?(lv, "#seriesdiscovery-season-progress-1", "Every aired episode available")
  end

  test "triggers inside the re-read window wait for it to end, then read TMDB once", %{
    conn: conn
  } do
    lv = open_airing_page(conn)
    stub_counted_airing({1, 9}, {1, 10})

    broadcast_series(:media_server_seasons_updated)
    render_async(lv)
    assert_received :tmdb_series_read

    # The finale airs inside the window: neither trigger reads TMDB yet.
    stub_counted_airing({1, 10}, {2, 1})
    {:ok, :replaced} = MediaServerSeasons.replace([server_season(1, 10)])
    broadcast_series({:series_updated, 1})
    render_async(lv)

    refute_received :tmdb_series_read
    assert has_element?(lv, "#seriesdiscovery-season-status-1", "Up to date, airing")

    send(lv.pid, :tmdb_reread_window_ended)
    render_async(lv)

    assert_received :tmdb_series_read
    refute_received :tmdb_series_read
    assert has_element?(lv, "#seriesdiscovery-season-status-1", "Available")
  end

  for {label, reply} <- [
        {"an error", {:error, :timeout}},
        {"a 404", {:error, {:tmdb_status, 404}}},
        {"a crash", :raise}
      ] do
    test "a re-read that fails with #{label} keeps the page as it was, with no flash", %{
      conn: conn
    } do
      lv = open_airing_page(conn)
      reply = unquote(Macro.escape(reply))
      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 -> failed_read(reply) end)

      log =
        capture_log(fn ->
          {:ok, :replaced} = MediaServerSeasons.replace([server_season(1, 10)])
          render_async(lv)
        end)

      assert log =~ "TMDB re-read of series 1399 failed"
      assert has_element?(lv, "#seriesdiscovery-season-status-1", "Up to date, airing")
      assert has_element?(lv, ~s(button[phx-value-season="1"]), "Request")
      refute has_element?(lv, "#flash-error")
      refute has_element?(lv, "#flash-info")
    end
  end

  # A binary season reaches the in-show check. A NON-binary never gets that far:
  # `Integer.parse/1` is itself `when is_binary`, so it raises inside the clause body — past the
  # point where the module catch-all could ignore the frame — and the LiveView dies.
  test "a forged non-binary season is ignored rather than crashing the view", %{conn: conn} do
    user = Cinder.AccountsFixtures.user_fixture()
    conn = log_in_user(conn, user)
    {:ok, lv, _} = live(conn, ~p"/series/tmdb/1399")

    # Season 1 *is* in the stub, so only the guard can stop these — not the in-show check.
    for forged <- [%{"forged" => true}, 1] do
      assert render_click(lv, "request_season", %{"season" => forged})
    end

    assert Process.alive?(lv.pid)
    assert Cinder.Requests.list_for_user(user) == []
  end

  # #720: the page hides Request on a season the server holds in full; a forged event still
  # reaches `Requests.create_request/2`, which refuses it.
  test "a forged request for a season the server holds in full is refused", %{conn: conn} do
    stub_season_episode_counts()
    {:ok, :replaced} = MediaServerSeasons.replace([server_season(1, 10)])
    user = Cinder.AccountsFixtures.user_fixture()
    {:ok, lv, _} = live(log_in_user(conn, user), ~p"/series/tmdb/1399")
    refute has_element?(lv, ~s(button[phx-value-season="1"]))

    render_click(lv, "request_season", %{"season" => "1"})
    render_async(lv)

    assert has_element?(lv, "#flash-info", "Season 1 is already on the media server.")
    assert Cinder.Requests.list_for_user(user) == []
  end

  # Decorative: a TMDB failure leaves the page without the rail, no error surfaced.
  test "degrades to no rail when TMDB recommendations fail", %{conn: conn} do
    stub(Cinder.Catalog.TMDBMock, :recommended_tv, fn _id, _locale -> {:error, :timeout} end)

    conn = log_in_user(conn, Cinder.AccountsFixtures.user_fixture())
    {:ok, lv, _html} = live(conn, ~p"/series/tmdb/1399")
    html = render_async(lv)

    refute html =~ "More like this"
    refute has_element?(lv, "#series-recommendations")
  end
end
