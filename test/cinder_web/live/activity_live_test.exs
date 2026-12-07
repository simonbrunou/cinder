defmodule CinderWeb.ActivityLiveTest do
  use CinderWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Mox

  alias Cinder.Catalog
  alias Cinder.Catalog.{Attention, Episode, Grab, GrabFile}
  alias Cinder.Download.Intent
  alias Cinder.Download.TvPoller
  alias Cinder.Library.ImportStage
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  setup :register_and_log_in_admin
  # The panel's async indexer search runs in a spawned Task, and the LiveView in its own
  # process, so the mocks must be visible across processes — global mode (the module is async: false).
  setup :set_mox_global

  defp grab! do
    series =
      Repo.insert!(%Cinder.Catalog.Series{
        tmdb_id: System.unique_integer([:positive]),
        title: "Severance",
        monitor_strategy: :all
      })

    season = Repo.insert!(%Cinder.Catalog.Season{series_id: series.id, season_number: 1})

    episode =
      Repo.insert!(%Cinder.Catalog.Episode{
        season_id: season.id,
        episode_number: 1,
        monitored: true
      })

    {:ok, grab} = Catalog.create_grab("abc123", :torrent, [episode.id])
    grab
  end

  defp verification_grab! do
    grab = grab!()

    grab
    |> Ecto.Changeset.change(%{
      content_path: "/downloads/Severance.S01E01.mkv",
      download_attempts: 10,
      mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => []},
      release_policy_snapshot: %{
        "version" => 1,
        "required_audio_languages" => ["ja"],
        "required_embedded_subtitle_languages" => [],
        "release_group" => "group",
        "release_title" => "[Group] Severance S01E01"
      },
      mapping_status: :verification_blocked
    })
    |> Repo.update!()
    |> Repo.preload(:episodes)
  end

  # Which state offers which action is pinned by `Cinder.Catalog.AttentionTest`; this pins only
  # that /activity renders a control for exactly the actions each row's classification offers.
  test "every movie and grab renders a control for exactly its offered actions", %{conn: conn} do
    for status <- [:downloading, :no_match, :import_failed] do
      movie_fixture(status: status, download_id: "m-#{status}")
    end

    {:ok, _anime} = Catalog.set_anime_hold(movie_fixture(), "subtitle_language_required")

    for mapping_status <- [:resolved, :needs_mapping, :verification_blocked] do
      Repo.insert!(%Grab{
        download_id: "g-#{mapping_status}",
        download_protocol: :torrent,
        mapping_status: mapping_status
      })
    end

    residual = Repo.insert!(%Grab{download_id: "g-res", download_protocol: :usenet})

    Repo.insert!(%GrabFile{
      grab_id: residual.id,
      relative_path: "x.mkv",
      size: 1,
      device: 1,
      inode: 1
    })

    {:ok, lv, _html} = live(conn, ~p"/activity")

    for movie <- Catalog.list_movies() do
      assert has_element?(lv, "#retry-movie-#{movie.id}") ==
               Attention.offers?(movie, :retry),
             "movie #{movie.status}"
    end

    for grab <- Catalog.list_grabs() do
      controls = %{
        retry_mapping: "#retry-mapping-grab-#{grab.id}",
        discard: "#ask-cancel-mapping-grab-#{grab.id}",
        retry_verification: "#retry-verification-grab-#{grab.id}",
        import_anyway: "#import-anyway-grab-#{grab.id}",
        cancel: ~s(#grab-#{grab.id} button[phx-click="ask_delete"])
      }

      for {action, selector} <- controls do
        assert has_element?(lv, selector) == Attention.offers?(grab, action),
               "grab #{grab.download_id} × #{action}"
      end
    end
  end

  test "renders the movie pipeline and live-updates on transition", %{conn: conn} do
    movie = movie_fixture(%{title: "Dune", year: 2021})

    {:ok, lv, html} = live(conn, ~p"/activity")
    assert html =~ "Dune"
    assert html =~ "Movie pipeline"
    # Management moved to the detail page — the row links there.
    assert has_element?(lv, ~s|#movie-#{movie.id} a[href="/movies/#{movie.id}"]|)

    {:ok, movie} = seed_movie_state(movie, %{status: :downloading})
    assert render(lv) =~ "progress-info"

    # Reaching a terminal-done state drops the row off the live pipeline (it's in /library now).
    {:ok, movie} = seed_movie_state(movie, %{status: :downloaded})
    {:ok, _} = seed_movie_state(movie, %{status: :available})
    refute has_element?(lv, "#movie-#{movie.id}")
  end

  test "a searching movie shows the attempt-count hint", %{conn: conn} do
    movie =
      %{title: "Dune", status: :searching}
      |> movie_fixture()
      |> Ecto.Changeset.change(search_attempts: 2)
      |> Repo.update!()

    {:ok, lv, _html} = live(conn, ~p"/activity")
    assert has_element?(lv, "#movie-#{movie.id}-hint", "Searching indexers (attempt 3)")
  end

  test "a parked movie surfaces the download client's preserved failure reason", %{conn: conn} do
    # The poller persists the client's reason (SABnzbd's paused state / fail_message) as
    # failure_reason; /activity shows it verbatim instead of the generic import-failed hint.
    movie =
      %{title: "Akira", status: :import_failed}
      |> movie_fixture()
      |> Ecto.Changeset.change(failure_reason: "Unpacking failed, write error or disk full?")
      |> Repo.update!()

    {:ok, lv, _html} = live(conn, ~p"/activity")

    assert has_element?(
             lv,
             "#movie-#{movie.id}-hint",
             "Unpacking failed, write error or disk full?"
           )
  end

  test "renders grabs and deletes one through the confirm step", %{conn: conn} do
    grab = grab!()

    # Deleting the grab must also remove the tracked client download — a bare row
    # delete leaves it running and colliding with the freed episodes' re-grab.
    expect(Cinder.Download.ClientMock, :remove, fn download_id, _opts ->
      assert download_id == grab.download_id
      :ok
    end)

    {:ok, lv, html} = live(conn, ~p"/activity")
    assert html =~ "Severance"
    assert html =~ "Downloads"

    lv |> element("#grab-#{grab.id} button", "Delete") |> render_click()
    lv |> element("#confirm-delete-grab-#{grab.id} button", "Delete") |> render_click()

    refute has_element?(lv, "#grab-#{grab.id}")
    assert Catalog.list_grabs() == []
  end

  test "a held grab shows Needs mapping, its reason, and Retry import/Discard actions", %{
    conn: conn
  } do
    grab = grab!()

    held =
      grab
      |> Ecto.Changeset.change(%{
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => []},
        mapping_status: :needs_mapping,
        mapping_issue: %{
          "version" => 1,
          "reason" => "unresolved_file",
          "relative_paths" => ["Severance - 01.mkv"],
          "candidate_episode_ids" => []
        }
      })
      |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert has_element?(view, "#grab-#{held.id}", "Needs mapping")
    assert has_element?(view, "#grab-#{held.id}-mapping-reason", "Severance - 01.mkv")
    assert has_element?(view, "#retry-mapping-grab-#{held.id}", "Retry import")
    assert has_element?(view, "#ask-cancel-mapping-grab-#{held.id}", "Discard")
  end

  test "a standard residual grab shows explicit Fold, Part, and Hold actions with no selection",
       %{
         conn: conn
       } do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")
    episode = Repo.get_by!(Episode, grab_id: grab.id)

    for {path, inode} <- [{"part-2.mkv", 11}, {"part-3.mkv", 12}] do
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: path,
        size: 10,
        device: 1,
        inode: inode
      })
    end

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert has_element?(view, "#grab-#{grab.id}", "Needs mapping")

    assert has_element?(
             view,
             "#grab-#{grab.id}-file-reason",
             "2 unmatched videos were kept in the download source for review."
           )

    refute has_element?(view, "#grab-#{grab.id}", "Retry import")
    refute has_element?(view, "#retry-mapping-grab-#{grab.id}")
    refute has_element?(view, "#ask-cancel-mapping-grab-#{grab.id}")

    for file <- Repo.all(from f in GrabFile, where: f.grab_id == ^grab.id) do
      assert has_element?(view, "#grab-file-#{file.id}", file.relative_path)
      assert has_element?(view, "#grab-file-#{file.id} button[value=fold]", "Fold")
      assert has_element?(view, "#grab-file-#{file.id} button[value=part]", "Keep as part")
      assert has_element?(view, "#grab-file-#{file.id} button", "Hold")
      assert has_element?(view, "#grab-file-#{file.id} button", "Discard")

      refute has_element?(
               view,
               "#grab-file-#{file.id}-episode option[value=\"#{episode.id}\"][selected]"
             )
    end

    first = Repo.one!(from f in GrabFile, where: f.grab_id == ^grab.id, order_by: f.id, limit: 1)
    view |> element("#grab-file-#{first.id} button", "Hold") |> render_click()

    assert Repo.get!(GrabFile, first.id).decision == nil
    assert Repo.get(Grab, grab.id)
    assert has_element?(view, "#grab-file-#{first.id}")
  end

  test "Discard resolves one residual file and Discard all decides the rest, closing the grab", %{
    conn: conn
  } do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")
    episode = Repo.get_by!(Episode, grab_id: grab.id)

    for {path, inode} <- [{"part-2.mkv", 11}, {"part-3.mkv", 12}, {"part-4.mkv", 13}] do
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: path,
        size: 10,
        device: 1,
        inode: inode
      })
    end

    first = Repo.one!(from f in GrabFile, where: f.grab_id == ^grab.id, order_by: f.id, limit: 1)

    {:ok, view, _html} = live(conn, ~p"/activity")

    # Discard is irreversible, so the first click only asks — nothing is decided yet.
    view |> element("#grab-file-#{first.id} button", "Discard") |> render_click()

    assert has_element?(view, "#confirm-discard-grab-file-#{first.id}")
    assert %GrabFile{decision: nil} = Repo.get!(GrabFile, first.id)

    view |> element("#confirm-discard-grab-file-#{first.id} button", "Discard") |> render_click()

    assert %GrabFile{decision: :discard, episode_id: nil, destination: nil, import_stage_id: nil} =
             Repo.get!(GrabFile, first.id)

    # One decision short of a close: the grab, its hold row, and the other files remain.
    assert Repo.get(Grab, grab.id)
    refute has_element?(view, "#grab-file-#{first.id}")
    assert has_element?(view, "#grab-#{grab.id}-file-reason")

    view |> element("#discard-grab-files-#{grab.id}") |> render_click()

    # Same for the bulk action: asking leaves every remaining row undecided — all of them, not
    # just one, or a bulk ask that decided some would slip through.
    assert has_element?(view, "#confirm-discard-grab-files-#{grab.id}")

    assert 2 ==
             Repo.aggregate(
               from(f in GrabFile, where: f.grab_id == ^grab.id and is_nil(f.decision)),
               :count
             )

    view
    |> element("#confirm-discard-grab-files-#{grab.id} button", "Discard all")
    |> render_click()

    # close_grab/1 rolls back while any row is still undecided, so a deleted grab is proof the
    # bulk click decided every remaining file — their rows cascade away with it.
    refute Repo.get(Grab, grab.id)
    refute Repo.exists?(from f in GrabFile, where: f.grab_id == ^grab.id)
    refute has_element?(view, "#grab-#{grab.id}")

    # Nothing was bound to the grab's own episode along the way.
    assert %Episode{file_path: nil, part_file_paths: []} = Repo.reload!(episode)
    refute Repo.exists?(ImportStage)
  end

  test "a forged id on any confirm-key event is ignored rather than crashing the view", %{
    conn: conn
  } do
    grab = grab!()
    {:ok, _grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")

    Repo.insert!(%GrabFile{
      grab_id: grab.id,
      relative_path: "part-2.mkv",
      size: 10,
      device: 1,
      inode: 11
    })

    {:ok, view, _html} = live(conn, ~p"/activity")

    # Every handler that builds a `confirming` key by interpolation must reject a non-binary id.
    # Without the guard the interpolation raises inside the clause body, and the catch-all can't
    # help because the clause has already matched — the LiveView dies and the tab reconnects.
    for event <- ~w(ask_cancel_mapping ask_discard_file ask_discard_files) do
      assert render_click(view, event, %{"id" => %{"forged" => true}})
      assert render_click(view, event, %{"id" => 7})
    end

    # Still alive, no confirmation opened on a forged key, and nothing decided at all.
    assert has_element?(view, "#grab-#{grab.id}")
    refute has_element?(view, "#confirm-cancel-mapping-grab-#{grab.id}")

    refute Repo.exists?(
             from f in GrabFile, where: f.grab_id == ^grab.id and not is_nil(f.decision)
           )
  end

  test "cancelling a Discard confirmation decides nothing", %{conn: conn} do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")

    file =
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: "part-2.mkv",
        size: 10,
        device: 1,
        inode: 11
      })

    {:ok, view, _html} = live(conn, ~p"/activity")

    view |> element("#grab-file-#{file.id} button", "Discard") |> render_click()
    assert has_element?(view, "#confirm-discard-grab-file-#{file.id}")

    view |> element("#confirm-discard-grab-file-#{file.id} button", "Cancel") |> render_click()

    refute has_element?(view, "#confirm-discard-grab-file-#{file.id}")
    assert %GrabFile{decision: nil} = Repo.get!(GrabFile, file.id)
    assert Repo.get(Grab, grab.id)
  end

  test "the no-eligible-episode fallback also asks before discarding", %{conn: conn} do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")

    file =
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: "part-2.mkv",
        size: 10,
        device: 1,
        inode: 11
      })

    # With no episode left to fold onto, this branch renders its own Discard button.
    Repo.delete_all(from e in Episode, where: e.grab_id == ^grab.id)

    {:ok, view, _html} = live(conn, ~p"/activity")

    assert render(view) =~ "No eligible TMDB episode remains"

    view |> element("#grab-file-#{file.id} button", "Discard") |> render_click()

    assert has_element?(view, "#confirm-discard-grab-file-#{file.id}")
    assert %GrabFile{decision: nil} = Repo.get!(GrabFile, file.id)

    view |> element("#confirm-discard-grab-file-#{file.id} button", "Discard") |> render_click()

    # It was the grab's only file, so deciding it closes the grab and cascades the row away —
    # close_grab/1 rolls back while anything is still undecided, so this is proof it was decided.
    refute Repo.get(Grab, grab.id)
    refute Repo.get(GrabFile, file.id)
  end

  test "a Discard confirmation whose row was decided meanwhile does not report a discard", %{
    conn: conn
  } do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")

    for {path, inode} <- [{"part-2.mkv", 11}, {"part-3.mkv", 12}] do
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: path,
        size: 10,
        device: 1,
        inode: inode
      })
    end

    first = Repo.one!(from f in GrabFile, where: f.grab_id == ^grab.id, order_by: f.id, limit: 1)

    {:ok, view, _html} = live(conn, ~p"/activity")

    view |> element("#grab-file-#{first.id} button", "Discard") |> render_click()
    assert has_element?(view, "#confirm-discard-grab-file-#{first.id}")

    # The confirmation sits open while the row is decided out from under it — another operator,
    # or the poller. The grab survives (a sibling file is still undecided), so the LiveView's
    # snapshot still offers this id and the handler really does dispatch on a decided row.
    assert {:ok, :decided, _} = TvPoller.discard_grab_file(first.id)

    html = render_click(view, "confirm_discard_file", %{"id" => to_string(first.id)})

    # It decided nothing, so it must not say it saved a decision.
    refute html =~ "File decision saved."
    assert html =~ "already decided"
    assert Repo.get(Grab, grab.id)
  end

  test "a Part staging failure stays on its row and leaves every write unresolved", %{conn: conn} do
    grab = grab!()
    {:ok, grab} = Catalog.mark_grab_downloaded(grab, "/downloads/Severance")
    episode = Repo.get_by!(Episode, grab_id: grab.id)
    {:ok, episode} = Catalog.transition_episode(episode, %{file_path: "/tv/Severance.S01E01.mkv"})

    file =
      Repo.insert!(%GrabFile{
        grab_id: grab.id,
        relative_path: "part-2.mkv",
        size: 10,
        device: 1,
        inode: 11
      })

    stub(Cinder.Library.FilesystemMock, :dir?, fn _path -> true end)

    stub(Cinder.Library.FilesystemMock, :lstat, fn _path ->
      {:ok, %File.Stat{size: 10, major_device: 1, inode: 11, type: :regular}}
    end)

    stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _path -> {:error, :eacces} end)

    {:ok, view, _html} = live(conn, ~p"/activity")

    view
    |> element("#grab-file-#{file.id}-resolution-form")
    |> render_submit(%{
      "resolution" => %{
        "grab_file_id" => to_string(file.id),
        "episode_id" => to_string(episode.id),
        "decision" => "part"
      }
    })

    assert has_element?(
             view,
             "#grab-file-#{file.id}-error",
             "The file could not be resolved and remains held."
           )

    assert %GrabFile{decision: nil, destination: nil, import_stage_id: nil} =
             Repo.get!(GrabFile, file.id)

    assert Repo.reload!(episode).part_file_paths == []
    refute Repo.exists?(ImportStage)
  end

  test "Retry import releases a held grab back to resolved", %{conn: conn} do
    grab = grab!()

    held =
      grab
      |> Ecto.Changeset.change(%{
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => []},
        mapping_status: :needs_mapping,
        mapping_issue: %{"version" => 1, "reason" => "unresolved_file"}
      })
      |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/activity")
    view |> element("#retry-mapping-grab-#{held.id}") |> render_click()

    assert Repo.get!(Grab, held.id).mapping_status == :resolved
    refute has_element?(view, "#retry-mapping-grab-#{held.id}")
  end

  test "Discard removes a held grab and frees its episode", %{conn: conn} do
    grab = grab!() |> Repo.preload(:episodes)
    [episode] = grab.episodes

    held =
      grab
      |> Ecto.Changeset.change(%{
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => [episode.id]},
        mapping_status: :needs_mapping,
        mapping_issue: %{"version" => 1, "reason" => "unresolved_file"}
      })
      |> Repo.update!()

    expect(Cinder.Download.ClientMock, :remove, fn remote_id, delete_files: true ->
      assert remote_id == held.download_id
      :ok
    end)

    {:ok, view, _html} = live(conn, ~p"/activity")
    view |> element("#ask-cancel-mapping-grab-#{held.id}") |> render_click()
    view |> element("#confirm-cancel-mapping-grab-#{held.id} button", "Discard") |> render_click()

    refute has_element?(view, "#grab-#{held.id}")
    refute Repo.get(Grab, held.id)
    assert Repo.get!(Episode, episode.id).grab_id == nil
  end

  test "retry verification resets only the hold and counter without service I/O", %{conn: conn} do
    held = verification_grab!()
    saved_media_info = Application.get_env(:cinder, :media_info)
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)

    on_exit(fn ->
      if saved_media_info,
        do: Application.put_env(:cinder, :media_info, saved_media_info),
        else: Application.delete_env(:cinder, :media_info)
    end)

    calls = start_supervised!({Agent, fn -> %{filesystem: 0, media_info: 0, client: 0} end})

    stub(Cinder.Library.FilesystemMock, :dir?, fn _path ->
      Agent.update(calls, &Map.update!(&1, :filesystem, fn count -> count + 1 end))
      false
    end)

    stub(Cinder.Library.MediaInfoMock, :probe_policy, fn _path ->
      Agent.update(calls, &Map.update!(&1, :media_info, fn count -> count + 1 end))
      {:error, :unexpected}
    end)

    stub(Cinder.Download.ClientMock, :remove, fn _remote_id, _opts ->
      Agent.update(calls, &Map.update!(&1, :client, fn count -> count + 1 end))
      :ok
    end)

    {:ok, view, _html} = live(conn, ~p"/activity")
    view |> element("#retry-verification-grab-#{held.id}") |> render_click()

    assert %Grab{mapping_status: :resolved, download_attempts: 0} =
             retried =
             Repo.get!(Grab, held.id)

    assert retried.content_path == held.content_path
    assert retried.mapping_snapshot == held.mapping_snapshot
    assert retried.release_policy_snapshot == held.release_policy_snapshot
    assert Agent.get(calls, & &1) == %{filesystem: 0, media_info: 0, client: 0}
  end

  test "cancel verification keeps the existing durable cleanup fence", %{conn: conn} do
    held = verification_grab!()
    [episode] = held.episodes

    expect(Cinder.Download.ClientMock, :remove, fn remote_id, delete_files: true ->
      assert remote_id == held.download_id
      {:error, :client_down}
    end)

    {:ok, view, _html} = live(conn, ~p"/activity")
    view |> element("#cancel-verification-grab-#{held.id}") |> render_click()
    assert has_element?(view, "#confirm-delete-grab-#{held.id}", "will not be picked again")

    view
    |> element("#confirm-delete-grab-#{held.id} button", "Cancel download")
    |> render_click()

    refute Repo.get(Grab, held.id)
    assert Repo.get!(Episode, episode.id).grab_id == nil

    remote_id = held.download_id

    assert Repo.exists?(
             from i in Intent,
               where: i.remote_id == ^remote_id and i.status == :cleanup_pending
           )
  end

  test "an admin can Import anyway on a verification hold, after a confirm, and it is audited", %{
    conn: conn,
    user: admin
  } do
    held =
      verification_grab!()
      |> Ecto.Changeset.change(release_title: "[Group] Severance S01E01")
      |> Repo.update!()

    plain = grab!()

    {:ok, view, _html} = live(conn, ~p"/activity")
    assert has_element?(view, "#import-anyway-grab-#{held.id}", "Import anyway")
    refute has_element?(view, "#import-anyway-grab-#{plain.id}")

    # Nothing is written until the confirm.
    view |> element("#import-anyway-grab-#{held.id}") |> render_click()
    assert has_element?(view, "#confirm-import-anyway-grab-#{held.id}")
    assert %Grab{mapping_status: :verification_blocked} = Repo.get!(Grab, held.id)

    view
    |> element("#confirm-import-anyway-grab-#{held.id} button", "Import anyway")
    |> render_click()

    assert %Grab{mapping_status: :resolved, verification_waived: true} = Repo.get!(Grab, held.id)
    refute has_element?(view, "#import-anyway-grab-#{held.id}")
    refute has_element?(view, "#confirm-import-anyway-grab-#{held.id}")
    assert render(view) =~ "Import will run shortly"

    assert %{actor_id: actor_id, detail: detail} =
             Repo.get_by!(Cinder.Audit.AdminAudit,
               action: "import_grab_anyway",
               entity_id: held.id
             )

    assert actor_id == admin.id
    assert detail["release_title"] == held.release_title
  end

  # #772: an anime hold needs attention, so its row links to the page where the operator clears it.
  test "each anime hold links to the fix for its reason", %{conn: conn} do
    hold = fn title, reason ->
      {:ok, held} = Catalog.set_anime_hold(title, reason)
      held
    end

    audio = hold.(movie_fixture(%{title: "Your Name"}), :original_language_required)
    subtitles = hold.(movie_fixture(%{title: "Akira"}), :subtitle_language_required)
    series_audio = hold.(series_fixture(%{title: "Re:Zero"}), :original_language_required)
    series_subtitles = hold.(series_fixture(%{title: "Frieren"}), :subtitle_language_required)
    parked = movie_fixture(%{title: "Dune", status: :no_match})

    # No sweep visits a cancelled series again, so cancelling lifts its hold.
    {:ok, cancelled} =
      series_fixture(%{title: "Bleach"})
      |> hold.(:subtitle_language_required)
      |> Catalog.cancel_series(Cinder.AccountsFixtures.admin_fixture())

    {:ok, lv, _html} = live(conn, ~p"/activity")

    settings = "/settings?group=subtitles#settings-group-subtitles"

    assert has_element?(
             lv,
             ~s|#movie-#{audio.id}-fix[href="/movies/#{audio.id}#movie-language-form"]|,
             "Fix on detail page"
           )

    assert has_element?(
             lv,
             ~s|#movie-#{subtitles.id}-fix[href="#{settings}"][aria-label="Fix in Settings: Akira"]|,
             "Fix in Settings"
           )

    assert has_element?(
             lv,
             ~s|#held-series-#{series_audio.id}-fix[href="/series/#{series_audio.id}#series-detail-language-form"]|,
             "Fix on detail page"
           )

    assert has_element?(lv, ~s|#held-series-#{series_subtitles.id}-fix[href="#{settings}"]|)
    refute has_element?(lv, "#movie-#{parked.id}-fix")
    refute has_element?(lv, "#held-series-#{cancelled.id}")
  end

  test "non-admins are redirected away from /activity", %{conn: _conn} do
    conn = build_conn() |> log_in_user(Cinder.AccountsFixtures.user_fixture())
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/activity")
  end

  test "/status and /grabs redirect to /activity", %{conn: conn} do
    assert redirected_to(get(conn, ~p"/status")) == "/activity"
    assert redirected_to(get(conn, ~p"/grabs")) == "/activity"
  end
end
