defmodule CinderWeb.MovieDetailLiveTest do
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox
  import Cinder.CatalogFixtures

  alias Cinder.Acquisition.IndexerSource
  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, TitleAlias}
  alias Cinder.Repo

  @moduletag :capture_log

  setup :register_and_log_in_admin
  # Global: the enrich backfill runs in a start_async task (separate process).
  setup :set_mox_global

  setup do
    # Action tests don't care about the enrich backfill (their movies have no TMDB stub);
    # a graceful {:error} keeps the async task from raising an unstubbed-call error. The
    # metadata tests below re-stub get_movie with the specific id, which wins.
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn _ -> {:error, :nofetch} end)
    # cancel_movie / delete_movie may remove an active download via the client.
    stub(Cinder.Download.ClientMock, :remove, fn _id, _opts -> :ok end)
    stub(Cinder.Download.SabnzbdClientMock, :remove, fn _id, _opts -> :ok end)
    :ok
  end

  defp available_movie!(file_path) do
    movie = movie_fixture(%{title: "M", year: 2010})

    {:ok, movie} =
      movie
      |> Ecto.Changeset.change(status: :available, file_path: file_path)
      |> Repo.update()

    movie
  end

  defp stub_details(tmdb_id) do
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn ^tmdb_id ->
      {:ok,
       %{
         tmdb_id: tmdb_id,
         title: "Inception",
         year: 2010,
         poster_path: "/p.jpg",
         imdb_id: "tt1375666",
         original_language: "en",
         overview: "A thief who steals corporate secrets through dream-sharing.",
         runtime: 148,
         genres: ["Action", "Science Fiction"],
         vote_average: 8.4,
         release_date: ~D[2010-07-16]
       }}
    end)
  end

  # A connected detail mount always starts :enrich. Drain it before returning so its DB work cannot
  # outlive the SQL sandbox owner at the end of the test.
  defp live_movie(conn, movie, drain? \\ true) do
    {:ok, view, html} = live(conn, ~p"/movies/#{movie.id}")
    on_exit(fn -> stop_live_view(view) end)

    if drain? do
      render_async(view)
      {:ok, view, render(view)}
    else
      {:ok, view, html}
    end
  end

  defp stop_live_view(view) do
    if Process.alive?(view.pid), do: GenServer.stop(view.pid)
  catch
    :exit, _reason -> :ok
  end

  # #942: a held Anime search leaves the movie searching, and its profile may still change.
  test "a searching movie on an anime hold switches to Standard and loses its hold",
       %{conn: conn} do
    [anime, standard] =
      for handling <- [:anime, :standard],
          do: Enum.find(Catalog.list_profiles(:movies), &(&1.handling == handling))

    {:ok, movie} = Catalog.assign_profile(movie_fixture(), anime)
    {:ok, movie} = seed_movie_state(movie, %{status: :searching})
    movie = anime_hold_fixture(movie, "subtitle_language_required")
    {:ok, view, _} = live_movie(conn, movie)

    view
    |> form("#movie-profile-form", %{"profile_id" => to_string(standard.id)})
    |> render_change()

    refute has_element?(view, "#flash-error")
    assert %Movie{profile_id: profile_id, anime_hold_reason: nil} = Repo.reload(movie)
    assert profile_id == standard.id
  end

  test "a profile change refused while a download is in progress says so", %{conn: conn} do
    {:ok, movie} = seed_movie_state(movie_fixture(), %{status: :downloading})
    anime = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :anime))
    {:ok, view, _} = live_movie(conn, movie)

    view
    |> form("#movie-profile-form", %{"profile_id" => to_string(anime.id)})
    |> render_change()

    assert has_element?(
             view,
             "#flash-error",
             "The profile can't change while a download is in progress."
           )

    assert Repo.reload(movie).profile_id == nil
  end

  test "admin changes a movie profile and manages a manual alias", %{conn: conn} do
    movie = movie_fixture()
    anime = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :anime))
    {:ok, view, _} = live_movie(conn, movie)

    assert has_element?(view, "#movie-profile-form")
    assert has_element?(view, "#movie-profile-form option[value='auto'][selected]", "Auto")
    assert has_element?(view, "#movie-profile-form option[value='#{anime.id}']", anime.name)

    view
    |> form("#movie-profile-form", %{"profile_id" => to_string(anime.id)})
    |> render_change()

    assert Repo.reload(movie).media_profile == :anime
    assert Repo.reload(movie).profile_id == anime.id

    view
    |> form("#movie-alias-form", %{
      "alias" => %{
        "title" => "Kimi no Na wa.",
        "kind" => "romaji",
        "country_code" => "JP",
        "language_code" => "ja"
      }
    })
    |> render_submit()

    assert has_element?(view, "#movie-title-aliases [data-alias='Kimi no Na wa.']")
    assert [alias_record] = Catalog.list_title_aliases(movie)

    refute has_element?(view, "#movie-alias-edit-status")
    refute has_element?(view, "#edit-movie-alias-#{alias_record.id}[phx-click*='focus']")
    assert has_element?(view, "#edit-movie-alias-#{alias_record.id}[phx-click*='push']")

    view
    |> element("#edit-movie-alias-#{alias_record.id}")
    |> render_click()

    assert has_element?(
             view,
             "#movie-alias-edit-status[role='status'][phx-mounted*='focus'][phx-mounted*='#movie-alias-title']",
             "Editing alias Kimi no Na wa."
           )

    view
    |> form("#movie-alias-form", %{
      "alias" => %{
        "id" => alias_record.id,
        "title" => "Your Name.",
        "kind" => "licensed",
        "country_code" => "US",
        "language_code" => "en"
      }
    })
    |> render_submit()

    assert has_element?(view, "#movie-title-aliases [data-alias='Your Name.']")

    view
    |> element("#delete-movie-alias-#{alias_record.id}")
    |> render_click()

    assert Catalog.list_title_aliases(movie) == []
    assert has_element?(view, "#movie-aliases-empty")
  end

  test "the Audio pick offers all four options and drives the Anime audio mode", %{conn: conn} do
    movie = movie_fixture(%{media_profile: :anime})
    {:ok, view, _} = live_movie(conn, movie)

    assert has_element?(view, "#movie-language-form option[value='dual']", "French + original")

    view
    |> form("#movie-language-form", %{"preferred_language" => "dual"})
    |> render_change()

    assert Repo.reload(movie).preferred_language == "dual"
    assert has_element?(view, "#movie-language-form option[value='dual'][selected]")
  end

  test "movie profile and alias events reject forged values and provider aliases are read-only",
       %{
         conn: conn
       } do
    movie = movie_fixture()
    other = movie_fixture()
    {:ok, manual} = Catalog.save_manual_alias(other, %{title: "Other owner"})

    provider =
      %TitleAlias{movie_id: movie.id}
      |> TitleAlias.changeset(%{
        title: "Provider title",
        kind: :alternative,
        source: "tmdb",
        namespace: "alternative_titles",
        precedence: :curated
      })
      |> Repo.insert!()

    {:ok, view, _} = live_movie(conn, movie)

    render_hook(view, "set_media_profile", %{"media_profile" => "forged"})
    # Only an acquisition in progress gets its own flash.
    assert has_element?(view, "#flash-error", "Couldn't update the profile.")

    render_hook(view, "save_alias", %{
      "alias" => %{"id" => "not-an-id", "title" => "Forged create"}
    })

    render_hook(view, "edit_alias", %{"id" => provider.id})
    render_hook(view, "delete_alias", %{"id" => provider.id})
    render_hook(view, "delete_alias", %{"id" => manual.id})

    assert Repo.reload(movie).media_profile == :auto
    assert Repo.reload(provider).title == "Provider title"
    assert Repo.reload(manual).title == "Other owner"
    refute Enum.any?(Catalog.list_title_aliases(movie), &(&1.title == "Forged create"))
    assert has_element?(view, "[data-alias='Provider title'][data-source='tmdb']")
    refute has_element?(view, "#edit-movie-alias-#{provider.id}")
    refute has_element?(view, "#delete-movie-alias-#{provider.id}")
  end

  test "movie Auto profile shows effective Standard and evidence after metadata enrichment", %{
    conn: conn
  } do
    movie =
      movie_fixture(%{title: "Anime film", media_profile: :auto, original_language: "ja"})

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn tmdb_id ->
      {:ok,
       %{
         tmdb_id: tmdb_id,
         title: "Anime film",
         year: 2020,
         poster_path: nil,
         imdb_id: nil,
         original_language: "ja",
         overview: nil,
         runtime: 100,
         genres: ["Animation"],
         vote_average: 7.0,
         release_date: ~D[2020-01-01]
       }}
    end)

    {:ok, view, _} = live_movie(conn, movie, false)
    render_async(view)

    assert Repo.reload(movie).media_profile == :auto

    assert has_element?(
             view,
             "#movie-profile-summary[data-selected='auto'][data-effective='standard']"
           )

    assert has_element?(view, "#movie-profile-summary", "Japanese animation")
  end

  test "renders the downloaded-file panel from the imported_* fields", %{conn: conn} do
    movie =
      movie_fixture(%{
        title: "Inception",
        status: :available,
        file_path: "/library/Inception (2010)/Inception (2010).mkv",
        imported_resolution: "1080p",
        # 2 GiB → "2.0 GB"
        imported_size: 2_147_483_648,
        imported_source: "BluRay",
        imported_language: "en",
        release_title: "Inception.2010.1080p.BluRay.x264-GRP"
      })

    stub_details(movie.tmdb_id)

    {:ok, lv, _html} = live_movie(conn, movie, false)
    html = render_async(lv)

    assert html =~ "Downloaded file"
    assert html =~ "1080p"
    assert html =~ "2.0 GB"
    assert html =~ "BluRay"
    assert html =~ "Inception.2010.1080p.BluRay.x264-GRP"
  end

  test "shows audio + subtitle languages when present", %{conn: conn} do
    movie =
      movie_fixture(%{
        status: :available,
        file_path: "/l/M/M.mkv",
        imported_audio_languages: ["en", "fr"],
        imported_embedded_subtitles: ["en"],
        imported_sidecar_subtitles: ["fr"]
      })

    stub_details(movie.tmdb_id)

    {:ok, lv, html} = live_movie(conn, movie)
    # Scoped to the imported-media-info row (`dt`), not the per-title Audio picker's aria-label.
    assert has_element?(lv, "dt", "Audio")
    assert html =~ "en"
    assert html =~ "fr"
    assert html =~ "embedded"
    assert html =~ "sidecar"
  end

  test "warns when the wanted audio is in the file but isn't the default track", %{conn: conn} do
    movie =
      movie_fixture(%{
        status: :available,
        file_path: "/l/M/M.mkv",
        preferred_language: "original",
        original_language: "en",
        # Issue #197: English is in the file, but the default-disposition track is Turkish.
        imported_audio_languages: ["tur", "eng"],
        imported_default_audio_language: "tur"
      })

    stub_details(movie.tmdb_id)

    {:ok, lv, html} = live_movie(conn, movie)
    assert has_element?(lv, "dt", "Audio")
    assert html =~ "Plays as tur by default"
  end

  # The bug that motivated the column: an untagged default track may itself BE the wanted language,
  # so naming the first tagged track as what plays would state the opposite of the fact. Same row
  # shape as a pre-backfill import, which is also nil here.
  test "stays quiet when the default track's language was never established", %{conn: conn} do
    movie =
      movie_fixture(%{
        status: :available,
        file_path: "/l/M/M.mkv",
        preferred_language: "original",
        original_language: "en",
        imported_audio_languages: ["fre", "eng"],
        imported_default_audio_language: nil
      })

    stub_details(movie.tmdb_id)

    {:ok, lv, html} = live_movie(conn, movie)
    assert has_element?(lv, "dt", "Audio")
    refute html =~ "by default"
  end

  # --- console: cancel / delete (relocated from /library) ---

  test "cancels an active movie through the confirm step", %{conn: conn} do
    movie = movie_fixture(%{title: "Tenet"})
    {:ok, lv, _html} = live_movie(conn, movie)

    lv |> element("button", "Cancel") |> render_click()
    lv |> element("#confirm-cancel-movie button", "Cancel movie") |> render_click()

    assert Catalog.get_movie_by_id(movie.id).status == :cancelled
  end

  test "deleting a movie with the delete-files box ticked unlinks the file", %{conn: conn} do
    movie = available_movie!("/tmp/cinder-test-library/M (2010)/M (2010).mkv")

    expect(
      Cinder.Library.FilesystemMock,
      :rm,
      fn "/tmp/cinder-test-library/M (2010)/M (2010).mkv" -> :ok end
    )

    stub(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enotempty} end)

    {:ok, lv, _html} = live_movie(conn, movie)

    lv |> element("button", "Delete") |> render_click()
    lv |> element("input[phx-click=toggle_delete_files]") |> render_click()
    lv |> element("#confirm-delete-movie button", "Delete") |> render_click()

    refute Repo.get(Cinder.Catalog.Movie, movie.id)
  end

  # --- console: retry / better-match / cancel-upgrade / language (relocated from /activity) ---

  test "a parked movie shows Retry that re-queues it to :requested", %{conn: conn} do
    movie = movie_fixture(%{title: "Tenet"})
    {:ok, _} = seed_movie_state(movie, %{status: :no_match})

    {:ok, lv, _html} = live_movie(conn, movie)
    lv |> element("button", "Retry") |> render_click()

    assert Catalog.get_movie_by_id(movie.id).status == :requested
  end

  test "a held normal verification failure retries preserved content instead of search", %{
    conn: conn
  } do
    movie = verification_held_movie!(:download)
    {:ok, lv, _html} = live_movie(conn, movie)

    assert has_element?(lv, "span.badge-warning", "Needs verification")
    assert has_element?(lv, "button", "Retry verification")
    assert has_element?(lv, "button", "Cancel")

    lv |> element("button", "Retry verification") |> render_click()

    assert %Movie{
             status: :downloaded,
             import_attempts: 0,
             verification_hold_origin: nil,
             download_id: "HASH-HELD-download",
             file_path: "/downloads/Anime Movie.mkv"
           } = Catalog.get_movie_by_id(movie.id)
  end

  test "a held upgrade exposes Retry and safe Cancel upgrade while preserving the live file", %{
    conn: conn
  } do
    movie = verification_held_movie!(:upgrade)
    {:ok, lv, _html} = live_movie(conn, movie)

    assert has_element?(lv, "span.badge-warning", "Needs verification")
    assert has_element?(lv, "button", "Retry verification")
    assert has_element?(lv, "button", "Cancel upgrade")

    lv |> element("button", "Cancel upgrade") |> render_click()

    assert %Movie{
             status: :available,
             verification_hold_origin: nil,
             download_id: nil,
             file_path: "/library/Anime Movie.mkv",
             imported_resolution: "720p"
           } = Catalog.get_movie_by_id(movie.id)
  end

  test "Find a better match opens the panel; grabbing transitions the movie to :upgrading",
       %{conn: conn} do
    movie =
      movie_fixture(%{
        title: "Metropolis",
        status: :available,
        imdb_id: "tt1",
        file_path: "/lib/Metropolis (1927)/Metropolis (1927).mkv"
      })

    stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _imdb, _query, _opts ->
      {:ok,
       [%{title: "Better 1080p", size: 5_000_000_000, protocol: :torrent, download_url: "u"}]}
    end)

    stub(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "dl-x"} end)
    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)

    {:ok, lv, _html} = live_movie(conn, movie)

    lv |> element("button", "Find a better match") |> render_click()
    assert render_async(lv) =~ "Better 1080p"

    # An :available movie routes through the replace confirm before the grab.
    lv |> element("#ms-movie-#{movie.id} button", "Grab") |> render_click()
    lv |> element("button", "Replace file") |> render_click()

    assert render(lv) =~ "Grabbing the selected release"
    assert Catalog.get_movie_by_id(movie.id).status == :upgrading
  end

  # #1656: a native result from configured indexer 424242, which does not exist, is dropped as
  # `:indexer_changed` before the client's add/2; a client whose fetch the indexer refused answers
  # `:indexer_auth_failed`.
  for {reason, source, flash} <- [
        {:indexer_changed, "native",
         "This release's indexer changed after the search. Search again."},
        {:indexer_auth_failed, "prowlarr",
         "The indexer rejected Cinder's credentials. Update them in Settings."}
      ] do
    @source source
    @flash flash

    test "a manual grab that fails with #{reason} shows its own flash line", %{conn: conn} do
      movie =
        movie_fixture(%{
          title: "Metropolis",
          status: :available,
          imdb_id: "tt1",
          file_path: "/lib/Metropolis (1927)/Metropolis (1927).mkv"
        })

      stub(Cinder.Acquisition.IndexerMock, :search_movie, fn _imdb, _query, _opts ->
        {:ok,
         [
           %{
             title: "Better 1080p",
             size: 5_000_000_000,
             protocol: :torrent,
             download_url: "u",
             indexer_source: @source,
             indexer_id: 424_242,
             credentials_version: 1
           }
         ]}
      end)

      stub(Cinder.Download.ClientMock, :add, fn _release, _opts ->
        {:error, :indexer_auth_failed}
      end)

      stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)

      {:ok, lv, _html} = live_movie(conn, movie)

      lv |> element("button", "Find a better match") |> render_click()
      render_async(lv)
      assert has_element?(lv, "#ms-movie-#{movie.id}", "Better 1080p")
      lv |> element("#ms-movie-#{movie.id} button", "Grab") |> render_click()
      lv |> element("button", "Replace file") |> render_click()

      assert has_element?(lv, "#flash-error", @flash)
      refute has_element?(lv, "#flash-error", "Couldn't grab that release.")
    end
  end

  # The anime movie panel renders the release judge's rows. The anime policy judges audio from
  # release evidence, so no row carries a language badge.
  test "an anime movie's panel lists its releases as rows", %{conn: conn} do
    movie =
      movie_fixture(%{
        title: "Perfect Blue",
        year: 1997,
        status: :available,
        imdb_id: "tt3",
        media_profile: :anime,
        file_path: "/lib/Perfect Blue (1997)/Perfect Blue (1997).mkv"
      })

    stub(Cinder.Acquisition.IndexerMock, :search, fn "tt3" ->
      {:ok,
       [
         %{
           title: "[Group] Perfect Blue (1997) [1080p]",
           size: 5_000_000_000,
           protocol: :torrent,
           download_url: "u"
         }
       ]}
    end)

    stub(Cinder.Acquisition.IndexerMock, :search_movie_query, fn _query, _opts -> {:ok, []} end)

    {:ok, lv, _html} = live_movie(conn, movie)

    lv |> element("button", "Find a better match") |> render_click()
    html = render_async(lv)

    assert html =~ "[Group] Perfect Blue (1997) [1080p]"
    assert has_element?(lv, "#ms-movie-#{movie.id} button", "Grab")
    refute html =~ "audio pick"
  end

  test "the manual-search panel searches as interactive", %{conn: conn} do
    movie =
      movie_fixture(%{
        title: "Metropolis",
        status: :available,
        imdb_id: "tt1",
        file_path: "/lib/Metropolis (1927)/Metropolis (1927).mkv"
      })

    test_pid = self()

    stub(Cinder.Acquisition.IndexerMock, :search_movie, fn "tt1", _query, _opts ->
      send(test_pid, {:priority, IndexerSource.priority()})
      {:ok, []}
    end)

    {:ok, lv, _html} = live_movie(conn, movie)
    lv |> element("button", "Find a better match") |> render_click()
    render_async(lv)

    assert_received {:priority, :interactive}
    refute_received {:priority, :background}
  end

  describe "the manual-search panel reads the search's report (#1648)" do
    test "an anime movie whose preferences cannot resolve says the search failed", %{conn: conn} do
      # "dual" needs the title's original language, and this movie has none.
      movie =
        movie_fixture(%{
          title: "Perfect Blue",
          year: 1997,
          status: :available,
          imdb_id: "tt3",
          media_profile: :anime,
          preferred_language: "dual",
          original_language: nil,
          file_path: "/lib/Perfect Blue (1997)/Perfect Blue (1997).mkv"
        })

      {:ok, lv, _html} = live_movie(conn, movie)
      lv |> element("button", "Find a better match") |> render_click()
      render_async(lv)

      assert has_element?(lv, "#ms-movie-#{movie.id}-error", "The search failed. Try again.")
    end
  end

  test "Cancel upgrade against a concurrently-deleted movie flashes instead of crashing (#522)",
       %{conn: conn} do
    movie =
      movie_fixture(%{
        title: "Nosferatu",
        status: :upgrading,
        imdb_id: "tt3",
        download_id: "h-up-2",
        download_protocol: :torrent,
        file_path: "/lib/Nosferatu (1922)/Nosferatu (1922).mkv"
      })

    {:ok, lv, _html} = live_movie(conn, movie)

    # Another admin deletes the row before this stale-assigned view handles the cancel event —
    # the view's own socket.assigns.movie is the pre-delete struct, exactly what abort_upgrade/2
    # receives.
    Repo.delete!(movie)

    html = render_click(lv, "cancel_upgrade", %{})

    assert html =~ "cancel: that upgrade has already moved on."
    assert Process.alive?(lv.pid)
  end

  defp verification_held_movie!(origin) do
    file_path =
      if origin == :upgrade,
        do: "/library/Anime Movie.mkv",
        else: "/downloads/Anime Movie.mkv"

    movie =
      movie_fixture(%{
        title: "Anime Movie",
        status: :import_failed,
        download_id: "HASH-HELD-#{origin}",
        download_protocol: :torrent,
        release_title: "[Group] Anime Movie",
        file_path: file_path,
        imported_resolution: "720p"
      })

    {:ok, held} =
      seed_movie_state(movie, %{
        status: :import_failed,
        import_attempts: 10,
        verification_hold_origin: origin,
        release_policy_snapshot: %{
          "version" => 1,
          "required_audio_languages" => ["ja", "fr"],
          "required_embedded_subtitle_languages" => [],
          "release_group" => "group",
          "release_title" => movie.release_title
        }
      })

    Repo.reload!(held)
  end
end
