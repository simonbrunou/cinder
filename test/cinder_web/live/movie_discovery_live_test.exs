defmodule CinderWeb.MovieDiscoveryLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.ConfigCase, only: [put_media_server_web_url: 1]

  import Phoenix.LiveViewTest
  import Mox
  import Cinder.CatalogFixtures, only: [seed_movie_state: 2]

  alias Cinder.Catalog
  alias Cinder.Requests

  # The LiveView runs in its own process, so the mock must be global (async: false).
  setup :set_mox_global

  # mount/3 fetches the movie, and a successful "add" fetches it a SECOND time to snapshot the
  # title (Requests.snapshot_request/1) — hence stub, not expect.
  setup do
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      {:ok,
       %{
         tmdb_id: id,
         imdb_id: nil,
         title: "Inception",
         year: 2010,
         poster_path: "/p.jpg",
         original_language: "en",
         overview: "A thief who steals corporate secrets.",
         runtime: 148,
         genres: ["Science Fiction", "Action"],
         vote_average: 8.4,
         release_date: ~D[2010-07-16]
       }}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _ -> {:ok, []} end)
    # The "More like this" rail fetches off-process on mount; default it empty so it stays absent
    # unless a test opts in.
    stub(Cinder.Catalog.TMDBMock, :recommended_movies, fn _id, _locale -> {:ok, []} end)

    :ok
  end

  describe "rendering" do
    setup :register_and_log_in_user

    test "renders a cast strip linking to person pages and a collection link", %{conn: conn} do
      stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
        {:ok,
         %{
           tmdb_id: id,
           imdb_id: nil,
           title: "Inception",
           year: 2010,
           poster_path: "/p.jpg",
           original_language: "en",
           overview: "A thief.",
           runtime: 148,
           genres: ["Action"],
           vote_average: 8.4,
           release_date: ~D[2010-07-16],
           cast: [
             %{
               tmdb_id: 6193,
               name: "Leonardo DiCaprio",
               character: "Cobb",
               profile_path: "/l.jpg"
             }
           ],
           collection: %{tmdb_id: 8945, title: "The Inception Collection"}
         }}
      end)

      {:ok, lv, html} = live(conn, ~p"/movie/tmdb/27205")

      assert html =~ "Leonardo DiCaprio"
      assert html =~ "Cobb"
      assert has_element?(lv, ~s(a[href="/person/tmdb/6193"]))
      assert has_element?(lv, ~s(a[href="/collection/tmdb/8945"]), "Part of")
    end

    test "a non-integer tmdb_id redirects to Discover instead of crashing", %{conn: conn} do
      assert {:error, {kind, %{to: "/"}}} = live(conn, ~p"/movie/tmdb/not-a-number")
      assert kind in [:redirect, :live_redirect]
    end

    # An outage must not claim the movie doesn't exist — that sends the user away from a page
    # that loads fine once TMDB is back.
    test "a TMDB outage says outage, not not-found", %{conn: conn} do
      stub(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, :timeout} end)

      assert {:error, {_kind, %{to: "/", flash: flash}}} = live(conn, ~p"/movie/tmdb/27205")
      assert flash["error"] =~ "TMDB"
      refute flash["error"] =~ "not found"
    end
  end

  describe "requesting" do
    setup :register_and_log_in_user

    test "a non-admin add creates a pending request", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")

      lv |> form("#add-form-27205") |> render_submit()
      render_async(lv)

      assert [%{target_type: "movie", target_id: 27_205, status: :pending}] =
               Requests.list_for_user(user)
    end

    # phx-value is client-controlled: a forged id for a DIFFERENT movie must not request the
    # movie this page is showing.
    test "an add for another tmdb_id is ignored", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")

      render_hook(lv, "add", %{"tmdb_id" => "99999"})
      render_async(lv)

      assert Requests.list_for_user(user) == []
    end
  end

  describe "more like this rail" do
    setup :register_and_log_in_user

    defp recommend(movies) do
      stub(Cinder.Catalog.TMDBMock, :recommended_movies, fn _id, _locale -> {:ok, movies} end)
    end

    defp inception_recommendation(tmdb_id) do
      %{
        tmdb_id: tmdb_id,
        title: "Interstellar",
        year: 2014,
        poster_path: "/i.jpg",
        original_language: "en",
        type: :movie
      }
    end

    # A rail movie is added through the SAME request/add flow as the page's own movie.
    test "adding a recommended movie from the rail creates a pending request", %{
      conn: conn,
      user: user
    } do
      recommend([inception_recommendation(157_336)])

      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")
      render_async(lv)

      lv |> form("#add-form-157336") |> render_submit()
      render_async(lv)

      assert [%{target_type: "movie", target_id: 157_336, status: :pending}] =
               Requests.list_for_user(user)
    end

    # Decorative: a TMDB failure leaves the page without the rail, no error surfaced.
    test "degrades to no rail when TMDB recommendations fail", %{conn: conn} do
      stub(Cinder.Catalog.TMDBMock, :recommended_movies, fn _id, _locale -> {:error, :timeout} end)

      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")
      html = render_async(lv)

      refute html =~ "More like this"
      refute has_element?(lv, "#movie-recommendations")
    end
  end

  describe "media server link" do
    setup :register_and_log_in_admin

    defp make_available(tmdb_id) do
      {:ok, movie} =
        Catalog.add_movie(%{tmdb_id: tmdb_id, title: "Inception", year: 2010, status: :requested})

      {:ok, movie} = seed_movie_state(movie, %{status: :available})
      movie
    end

    # Phoenix's <.link> raises on an upper-case scheme, so this also proves the page renders
    # (#1231).
    test "links with a lower-case scheme when the web URL's is upper-case", %{conn: conn} do
      put_media_server_web_url("HTTPS://plex.example.com")
      make_available(27_205)

      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")

      assert has_element?(lv, ~s(a[href="https://plex.example.com"]), "Open in Plex")

      assert {:ok, [_]} =
               Catalog.reconcile_media_server_items(:movies, [
                 %{tmdb_id: 27_205, id: "plex:machine-1:42"}
               ])

      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")

      assert has_element?(
               lv,
               ~s(a[href="https://plex.example.com/web/index.html#!/server/machine-1/details?key=%2Flibrary%2Fmetadata%2F42"]),
               "Open in Plex"
             )
    end

    # An admin switching media server must not leave an open page pointing at the old one.
    # Note there is deliberately NO movie or request event here: the settings write alone has
    # to reach the page, which is what the Settings PubSub topic is for.
    test "an open page stops linking at the old server after a type switch", %{conn: conn} do
      put_media_server_web_url("https://plex.example.com")
      make_available(27_205)

      {:ok, lv, _html} = live(conn, ~p"/movie/tmdb/27205")
      assert has_element?(lv, ~s(a[href="https://plex.example.com"]), "Open in Plex")

      # The admin switches to Jellyfin, which has no web URL configured.
      previous_impl = Application.get_env(:cinder, :media_server)
      on_exit(fn -> Application.put_env(:cinder, :media_server, previous_impl) end)
      Cinder.Settings.put("media_server_type", "jellyfin")

      refute render(lv) =~ "Open in Plex"
    end
  end
end
