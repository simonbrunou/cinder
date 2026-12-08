defmodule Cinder.CatalogAdminTest do
  # async: false — sibling tasks in this file exercise Repo.transaction (cancel/delete);
  # the single-connection SQLite Sandbox needs shared mode for nested transactions.
  use Cinder.DataCase, async: false

  import Mox
  import ExUnit.CaptureLog
  import Ecto.Query

  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, MovieLifecycle, Series}
  alias Cinder.Requests.Request

  import Cinder.CatalogFixtures

  describe "cancel_movie/2" do
    setup :verify_on_exit!

    test "writes an admin_audit row for the cancel (in-txn)" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      movie = movie_fixture()
      assert {:ok, _} = MovieLifecycle.cancel(movie, actor)

      audit = Repo.one!(Cinder.Audit.AdminAudit)
      assert audit.action == "cancel_movie"
      assert audit.entity_type == "Movie"
      assert audit.entity_id == movie.id
      assert audit.actor_id == actor.id
    end

    test "a held upgrade cancel fences cleanup and preserves the live library file" do
      movie = verification_held_movie(:upgrade)

      expect(Cinder.Download.ClientMock, :remove, fn "HASH-HELD-upgrade", _opts ->
        {:error, :down}
      end)

      assert {:ok, available} = MovieLifecycle.abort_upgrade(movie, nil)
      assert available.status == :available
      assert available.download_id == nil
      assert available.release_title == nil
      assert available.release_policy_snapshot == nil
      assert available.verification_hold_origin == nil
      assert available.file_path == "/library/Anime Movie.mkv"
      assert available.imported_resolution == "720p"
      assert available.imported_size == 1_234

      assert Repo.get_by!(Cinder.Download.Intent,
               kind: :movie,
               target_id: movie.id
             ).status == :cleanup_pending
    end
  end

  describe "delete_movie/2" do
    setup :verify_on_exit!

    test "writes an admin_audit row for the delete" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      movie = movie_fixture()
      assert {:ok, _} = Catalog.delete_movie(movie, actor)
      assert Repo.one!(Cinder.Audit.AdminAudit).action == "delete_movie"
    end

    test "deleting a held upgrade leaves the live file and preserves failed remote cleanup" do
      movie = verification_held_movie(:upgrade)

      expect(Cinder.Download.ClientMock, :remove, fn "HASH-HELD-upgrade", _opts ->
        {:error, :down}
      end)

      assert {:ok, _deleted} = Catalog.delete_movie(movie, nil)
      refute Repo.get(Movie, movie.id)

      assert Repo.get_by!(Cinder.Download.Intent,
               kind: :movie,
               target_id: movie.id
             ).status == :cleanup_pending
    end

    test "held Retry rejects a stale snapshot without clearing preserved ownership" do
      stale = verification_held_movie(:download)

      assert {:ok, current} = seed_movie_state(stale, %{release_title: "Concurrent"})

      assert {:error, :stale_status} = MovieLifecycle.retry(stale)
      assert Repo.reload!(current).download_id == "HASH-HELD-download"
      assert Repo.reload!(current).verification_hold_origin == :download
    end

    test "delete_files: true still deletes the row when the unlink fails, and the audit says so" do
      movie = movie_fixture(%{title: "Inception", year: 2010})

      {:ok, movie} =
        movie
        |> Ecto.Changeset.change(status: :available, file_path: "/tmp/locked.mkv")
        |> Repo.update()

      expect(Cinder.Library.FilesystemMock, :rm, fn _ -> {:error, :eacces} end)

      log =
        capture_log(fn ->
          assert {:ok, _} = Catalog.delete_movie(movie, nil, delete_files: true)
        end)

      assert log =~ ~s(library file delete failed for "/tmp/locked.mkv": :eacces)
      assert log =~ "file(s) left on disk"
      refute Repo.get(Movie, movie.id)

      # The audit row must NOT lie: the row was deleted, but the file unlink failed, so
      # files_deleted is false (not the caller's delete_files: true intent) and the leftover
      # path is recorded.
      audit = Repo.one!(Cinder.Audit.AdminAudit)
      assert audit.detail["files_deleted"] == false
      assert audit.detail["failed_unlinks"] == ["/tmp/locked.mkv: :eacces"]
    end
  end

  describe "cancel_series/2 and delete_series/2" do
    setup :verify_on_exit!

    alias Cinder.Catalog.{Episode, Season, Series}

    defp series_tree do
      series = series_fixture(%{monitor_strategy: :all})
      season = season_fixture(series)
      ep = episode_fixture(season, %{episode_number: 1})
      {series, season, ep}
    end

    test "cancel_series stops re-grab: wanted_episodes returns nothing afterward" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      {series, _season, _ep} = series_tree()
      # Before: the aired, monitored, file-less, grab-less episode is wanted.
      assert series.id in Enum.map(Catalog.wanted_episodes(), & &1.season.series_id)

      assert {:ok, _} = Catalog.cancel_series(series, actor)
      refute series.id in Enum.map(Catalog.wanted_episodes(), & &1.season.series_id)
    end

    # No `FilesystemMock` expectation is set, so an unlink of the episode's file fails the test.
    test "delete_series writes an admin_audit row and, without delete_files, unlinks no file" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      {series, _season, ep} = series_tree()
      ep |> Ecto.Changeset.change(file_path: "/tmp/show.mkv") |> Repo.update!()

      assert {:ok, _} = Catalog.delete_series(series, actor)
      assert Repo.one!(Cinder.Audit.AdminAudit).action == "delete_series"
    end

    test "deleting an already-deleted series returns {:error, :stale_entry} (no raise)" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      {series, _season, _ep} = series_tree()
      # Another session already deleted the row (cascades the tree).
      Repo.delete!(series)

      assert {:error, :stale_entry} = Catalog.delete_series(series, actor)
    end

    test "delete_files: true still unlinks a part-only survivor of an earlier partial unlink (#521)" do
      series =
        Repo.insert!(%Series{
          tmdb_id: System.unique_integer([:positive]),
          title: "Show",
          year: 2010
        })

      season = Repo.insert!(%Season{series_id: series.id, season_number: 1})

      ep =
        Repo.insert!(%Episode{
          season_id: season.id,
          episode_number: 1,
          monitored: true,
          file_path: "/tmp/ep.mkv",
          part_file_paths: ["/tmp/ep-part-2.mkv"]
        })

      # A prior "delete episode file" unlinked the primary but failed on the part (EACCES) — a
      # supported recovery state: file_path: nil, part_file_paths: [survivor].
      expect(Cinder.Library.FilesystemMock, :rm, 2, fn
        "/tmp/ep.mkv" -> :ok
        "/tmp/ep-part-2.mkv" -> {:error, :eacces}
      end)

      stub(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enotempty} end)

      capture_log(fn -> assert {:error, :eacces} = Catalog.delete_episode_file(ep, nil) end)

      assert Repo.get!(Episode, ep.id).part_file_paths == ["/tmp/ep-part-2.mkv"]

      # A later "delete series and files" must still attempt the surviving part, not silently
      # drop it because the episode's primary file_path is now nil.
      expect(Cinder.Library.FilesystemMock, :rm, fn "/tmp/ep-part-2.mkv" -> :ok end)

      assert {:ok, _} = Catalog.delete_series(series, nil, delete_files: true)

      audit =
        Cinder.Audit.AdminAudit
        |> Repo.all()
        |> Enum.find(&(&1.action == "delete_series"))

      assert audit.detail["files_deleted"] == true
      assert audit.detail["file_paths"] == ["/tmp/ep-part-2.mkv"]
    end
  end

  describe "delete reaps orphaned :approved requests" do
    # A movie/series delete cascades every FK child, but `requests` is a polymorphic soft link
    # (target_id = tmdb_id, no FK), so its :approved rows would orphan and strand the requester on
    # a stale "Approved" badge. Catalog.delete_* reaps them in-transaction; pending/denied survive.
    defp request!(attrs) do
      user = attrs[:user] || Cinder.AccountsFixtures.user_fixture()

      Repo.insert!(%Request{
        user_id: user.id,
        target_type: Map.fetch!(attrs, :target_type),
        target_id: Map.fetch!(attrs, :target_id),
        season_number: attrs[:season_number],
        status: Map.get(attrs, :status, :approved),
        title: "T"
      })
    end

    test "a pending request survives the delete and creates no :requested movie (approval gate)" do
      actor = Cinder.AccountsFixtures.admin_fixture()
      movie = movie_fixture()
      pending = request!(%{target_type: "movie", target_id: movie.tmdb_id, status: :pending})

      assert {:ok, _} = Catalog.delete_movie(movie, actor)

      # The un-adjudicated ask survives untouched...
      assert Repo.get!(Request, pending.id).status == :pending
      # ...and no movie exists for the title until an admin approves (the gate is intact).
      assert Catalog.get_movie_by_tmdb_id(movie.tmdb_id) == nil
    end
  end

  describe "delete_episode_file/3" do
    setup :verify_on_exit!

    defp episode_with_file!(path, part_file_paths \\ []) do
      series =
        Repo.insert!(%Series{
          tmdb_id: System.unique_integer([:positive]),
          title: "Show",
          year: 2010
        })

      season = Repo.insert!(%Cinder.Catalog.Season{series_id: series.id, season_number: 1})

      ep =
        Repo.insert!(%Cinder.Catalog.Episode{
          season_id: season.id,
          episode_number: 1,
          monitored: true,
          file_path: path,
          part_file_paths: part_file_paths
        })

      {series, ep}
    end

    test "unmonitor: true also clears monitored" do
      {_series, ep} = episode_with_file!("/tmp/ep.mkv")
      expect(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enotempty} end)

      assert {:ok, updated} = Catalog.delete_episode_file(ep, nil, unmonitor: true)
      assert is_nil(updated.file_path)
      assert updated.monitored == false
    end

    test "unmonitor: true unmarks a None series once nothing in it is monitored" do
      {series, ep} = episode_with_file!("/tmp/ep.mkv")
      none_series_with_unmonitored_season!(series, ep.season_id)
      expect(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enotempty} end)

      assert {:ok, _updated} = Catalog.delete_episode_file(ep, nil, unmonitor: true)
      refute Repo.get!(Series, series.id).monitored
    end

    test "no file_path returns {:error, :no_file} and makes no FS call" do
      {_series, ep} = episode_with_file!(nil)
      assert {:error, :no_file} = Catalog.delete_episode_file(ep, nil)
    end

    test "a failed unlink surfaces the error and leaves file_path untouched" do
      {_series, ep} = episode_with_file!("/tmp/ep.mkv")
      expect(Cinder.Library.FilesystemMock, :rm, fn _ -> {:error, :eacces} end)

      assert {:error, :eacces} = Catalog.delete_episode_file(ep, nil)
      assert Repo.get(Cinder.Catalog.Episode, ep.id).file_path == "/tmp/ep.mkv"
    end
  end

  describe "delete_season_files/3" do
    setup :verify_on_exit!

    # A series set to "None" that still reads monitored, with its season unmonitored, so only
    # the episodes' own flags keep it monitored.
    defp none_series_with_unmonitored_season!(series, season_id) do
      Repo.update_all(from(s in Series, where: s.id == ^series.id),
        set: [monitored: true, monitor_strategy: :none]
      )

      Repo.update_all(from(s in Cinder.Catalog.Season, where: s.id == ^season_id),
        set: [monitored: false]
      )
    end

    defp season_with_files!(paths) do
      series =
        Repo.insert!(%Series{
          tmdb_id: System.unique_integer([:positive]),
          title: "Show",
          year: 2010
        })

      season = Repo.insert!(%Cinder.Catalog.Season{series_id: series.id, season_number: 1})

      eps =
        for {path, n} <- Enum.with_index(paths, 1) do
          Repo.insert!(%Cinder.Catalog.Episode{
            season_id: season.id,
            episode_number: n,
            monitored: true,
            file_path: path
          })
        end

      {series, season, eps}
    end

    test "clears file_path on every episode with a file, skips fileless ones, one broadcast" do
      {series, season, [e1, e2]} = season_with_files!(["/tmp/e1.mkv", nil])
      expect(Cinder.Library.FilesystemMock, :rm, fn "/tmp/e1.mkv" -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rmdir, fn _ -> {:error, :enotempty} end)
      Catalog.subscribe_series()

      assert {:ok, 1, 0} = Catalog.delete_season_files(season, nil)
      assert is_nil(Repo.get(Cinder.Catalog.Episode, e1.id).file_path)
      assert is_nil(Repo.get(Cinder.Catalog.Episode, e2.id).file_path)
      assert_receive {:series_updated, id}
      assert id == series.id
      refute_received {:series_updated, ^id}
    end

    test "all unlinks fail returns {:ok, 0, 1} and leaves file_path untouched" do
      {_series, season, [e1]} = season_with_files!(["/tmp/bad.mkv"])
      expect(Cinder.Library.FilesystemMock, :rm, fn "/tmp/bad.mkv" -> {:error, :eacces} end)

      log = capture_log(fn -> assert {:ok, 0, 1} = Catalog.delete_season_files(season, nil) end)

      assert log =~ ~s(library file delete failed for "/tmp/bad.mkv": :eacces)
      assert Repo.get(Cinder.Catalog.Episode, e1.id).file_path == "/tmp/bad.mkv"
    end
  end

  defp verification_held_movie(origin) do
    file_path =
      if origin == :upgrade,
        do: "/library/Anime Movie.mkv",
        else: "/downloads/Anime Movie.mkv"

    # A real :download-origin hold has content_path set (the download source); an :upgrade-origin
    # hold's content_path stays nil the whole time (see poller.ex's finish_upgrade).
    content_path = if origin == :download, do: file_path, else: nil

    movie =
      movie_fixture(%{
        title: "Anime Movie",
        status: :import_failed,
        download_id: "HASH-HELD-#{origin}",
        download_protocol: :torrent,
        release_title: "[Group] Anime Movie",
        file_path: file_path,
        content_path: content_path,
        imported_resolution: "720p",
        imported_size: 1_234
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
