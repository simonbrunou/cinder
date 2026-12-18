defmodule Cinder.Download.ReleasePolicyCleanupTest do
  use Cinder.DataCase, async: false

  import Mox

  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, Episode, Grab, Movie, MovieLifecycle}
  alias Cinder.Download.Intent
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  setup :set_mox_global
  setup :verify_on_exit!

  test "rejecting an upgrade preserves the library path and imported quality" do
    for stored <- [:policy, nil, "null"] do
      movie = policy_movie(:upgrading, "hash-upgrade-#{inspect(stored)}", stored)
      expect_cleanup_failure(movie.download_id)

      assert {:ok, available} = MovieLifecycle.reject(movie, rejection_evidence(movie))

      assert %Movie{
               status: :available,
               download_id: nil,
               download_protocol: nil,
               release_title: nil,
               release_policy_snapshot: nil,
               file_path: "/library/Anime Movie.mkv",
               imported_resolution: "720p",
               imported_size: 1_234,
               imported_audio_languages: ["ja"],
               search_attempts: 4,
               import_attempts: 3
             } = available

      assert Catalog.blocked_release_titles(available) == [movie.release_title]
      assert cleanup_pending_for?(movie.download_id)
    end
  end

  test "a changed movie status, release title, policy or download ID prevents rejection" do
    changes = [
      status: :requested,
      release_title: "Changed.Release",
      release_policy_snapshot: policy_snapshot("Changed.Release"),
      download_id: "replacement"
    ]

    for stored <- [:policy, "null"] do
      movie = policy_movie(:downloaded, "hash-stale-#{stored}", stored)
      row = from m in Movie, where: m.id == ^movie.id
      intents = Repo.all(Intent)

      for {field, value} <- changes do
        {1, _} = Repo.update_all(row, set: [{field, value}])
        changed = Repo.reload!(movie)
        assert Map.fetch!(changed, field) == value
        assert {:error, :stale_release} = MovieLifecycle.reject(movie, rejection_evidence(movie))
        assert Repo.reload!(movie) == changed
        assert Catalog.blocked_release_titles(movie) == []
        assert Repo.all(Intent) == intents
        {1, _} = Repo.update_all(row, set: [{field, Map.fetch!(movie, field)}])
      end

      expect_cleanup_failure(movie.download_id)

      assert {:ok, %{status: :requested}} =
               MovieLifecycle.reject(movie, rejection_evidence(movie))

      assert Catalog.blocked_release_titles(movie) == [movie.release_title]
      assert cleanup_pending_for?(movie.download_id)
    end
  end

  test "deleted grab rolls back its blocklist and cleanup fence" do
    {_series, _season, [episode | _]} = episode_tree()
    grab = policy_grab([episode], "hash-deleted-grab", "[Group] Show S01E01")
    Repo.delete!(Repo.get!(Grab, grab.id))

    assert {:error, :stale_release} = Catalog.reject_grab_release(grab, mismatch_evidence())
    assert Repo.aggregate(BlockedRelease, :count, :id) == 0
    refute cleanup_pending_for?(grab.download_id)
  end

  test "a TV grab still needs a policy to reject it when SQLite holds JSON null" do
    {_series, _season, [episode | _]} = episode_tree()
    grab = policy_grab([episode], "hash-no-policy", "[Group] Show S01E01")
    Repo.query!("UPDATE grabs SET release_policy_snapshot = 'null' WHERE id = ?", [grab.id])
    missing = Repo.reload!(grab) |> Repo.preload(:episodes)

    assert {:error, :stale_release} = Catalog.reject_grab_release(missing, mismatch_evidence())
    assert Repo.reload!(episode).grab_id == grab.id
    assert Repo.all(BlockedRelease) == []
    assert Repo.all(Intent) == []

    Repo.update_all(from(g in Grab, where: g.id == ^grab.id),
      set: [release_policy_snapshot: grab.release_policy_snapshot]
    )

    expect_cleanup_failure(grab.download_id)
    assert {:ok, _deleted} = Catalog.reject_grab_release(grab, mismatch_evidence())
    assert [%BlockedRelease{release_title: "[Group] Show S01E01"}] = Repo.all(BlockedRelease)
    assert cleanup_pending_for?(grab.download_id)
  end

  test "changed grab ownership rolls back its blocklist, cleanup fence, and delete" do
    {_series, _season, [first, second, unrelated]} = episode_tree()
    grab = policy_grab([first, second], "hash-stale-owner", "[Group] Show S01E01-E02")
    {:ok, other_grab} = Catalog.create_grab("hash-new-owner", :torrent, [unrelated.id])

    Repo.update_all(from(e in Episode, where: e.id == ^second.id),
      set: [grab_id: other_grab.id]
    )

    assert {:error, :stale_release} = Catalog.reject_grab_release(grab, mismatch_evidence())
    assert Repo.get!(Grab, grab.id)
    assert Repo.reload!(first).grab_id == grab.id
    assert Repo.reload!(second).grab_id == other_grab.id
    assert Repo.aggregate(BlockedRelease, :count, :id) == 0
    refute cleanup_pending_for?(grab.download_id)
  end

  test "changed grab mapping status, title, or policy snapshot rolls back every rejection write" do
    mutations = [
      mapping_status: [mapping_status: :needs_mapping],
      release_title: [release_title: "Changed.Show.Release"],
      policy_snapshot: [release_policy_snapshot: policy_snapshot("Changed.Show.Release")]
    ]

    for {case_name, updates} <- mutations do
      {_series, _season, [episode | _]} = episode_tree()
      download_id = "hash-stale-grab-#{case_name}"
      grab = policy_grab([episode], download_id, "[Group] Show #{case_name}")
      Repo.update_all(from(g in Grab, where: g.id == ^grab.id), set: updates)

      assert {:error, :stale_release} = Catalog.reject_grab_release(grab, mismatch_evidence())
      persisted = Repo.get!(Grab, grab.id)

      for {field, value} <- updates do
        assert Map.fetch!(persisted, field) == value
      end

      assert Repo.reload!(episode).grab_id == grab.id
      assert Repo.aggregate(BlockedRelease, :count, :id) == 0
      refute cleanup_pending_for?(download_id)
    end
  end

  test "a grab linked across series rolls back blocklist, cleanup fence, and delete" do
    first_series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
    first = episode_fixture(season_fixture(first_series))
    second_series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
    second = episode_fixture(season_fixture(second_series))

    grab =
      policy_grab([first, second], "hash-cross-series", "[Group] Malformed Cross Series")

    stub_cleanup_failure()

    assert {:error, :stale_release} = Catalog.reject_grab_release(grab, mismatch_evidence())
    assert Repo.get!(Grab, grab.id)
    assert Repo.reload!(first).grab_id == grab.id
    assert Repo.reload!(second).grab_id == grab.id
    assert Repo.aggregate(BlockedRelease, :count, :id) == 0
    refute cleanup_pending_for?(grab.download_id)
  end

  defp rejection_evidence(%Movie{release_policy_snapshot: nil}), do: %{file_runtime_minutes: 5}
  defp rejection_evidence(%Movie{}), do: mismatch_evidence()

  defp policy_movie(status, download_id, stored) do
    movie =
      movie_fixture(%{
        title: "Anime Movie",
        status: status,
        download_id: download_id,
        download_protocol: :torrent,
        release_title: "[Group] Anime Movie [1080p]",
        file_path: if(status == :upgrading, do: "/library/Anime Movie.mkv"),
        content_path: if(status == :downloaded, do: "/downloads/Anime Movie.mkv"),
        imported_resolution: "720p",
        imported_size: 1_234,
        imported_audio_languages: ["ja"]
      })

    {:ok, movie} =
      seed_movie_state(movie, %{
        status: status,
        release_policy_snapshot: policy_snapshot(movie.release_title),
        search_attempts: 4,
        import_attempts: 3
      })

    if stored != :policy do
      Repo.query!("UPDATE movies SET release_policy_snapshot = ? WHERE id = ?", [stored, movie.id])
    end

    fresh = Repo.reload!(movie)

    assert fresh.release_policy_snapshot ==
             if(stored == :policy, do: movie.release_policy_snapshot)

    fresh
  end

  defp episode_tree do
    series = series_fixture(%{media_profile: :anime, monitor_strategy: :all})
    season = season_fixture(series)

    episodes =
      for number <- 1..3 do
        episode_fixture(season, %{episode_number: number, search_attempts: number})
      end

    {series, season, episodes}
  end

  defp policy_grab(episodes, download_id, release_title) do
    episode_ids = Enum.map(episodes, & &1.id)

    grab =
      Repo.insert!(%Grab{
        download_id: download_id,
        download_protocol: :torrent,
        release_title: release_title,
        content_path: "/downloads/#{release_title}.mkv",
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => episode_ids},
        release_policy_snapshot: policy_snapshot(release_title),
        mapping_status: :resolved
      })

    Repo.update_all(from(e in Episode, where: e.id in ^episode_ids), set: [grab_id: grab.id])
    Repo.preload(grab, :episodes)
  end

  defp policy_snapshot(release_title) do
    %{
      "version" => 1,
      "required_audio_languages" => ["ja", "fr"],
      "required_embedded_subtitle_languages" => [],
      "release_group" => "group",
      "release_title" => release_title
    }
  end

  defp mismatch_evidence,
    do: %{source: "Anime.Movie.mkv", missing_audio: ["fr"]}

  defp expect_cleanup_failure(remote_id) do
    expect(Cinder.Download.ClientMock, :remove, fn ^remote_id, delete_files: true ->
      {:error, :client_down}
    end)
  end

  defp stub_cleanup_failure do
    stub(Cinder.Download.ClientMock, :remove, fn _remote_id, delete_files: true ->
      {:error, :client_down}
    end)
  end

  defp cleanup_pending_for?(remote_id) do
    Repo.exists?(
      from i in Intent, where: i.remote_id == ^remote_id and i.status == :cleanup_pending
    )
  end
end
