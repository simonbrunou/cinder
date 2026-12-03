defmodule Cinder.Download.GrabRecordTest do
  @moduledoc """
  An intent that completes with an owner row tries to leave a grab record naming the indexer
  source and id of the release it submitted, which `Download.grab_records/2` reads after the
  intent and the owner row are gone (#1981). An intent that ends with no owner leaves none.
  """
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.CatalogFixtures

  alias Cinder.Acquisition.{AudiobookRelease, EbookRelease, Release}
  alias Cinder.Books
  alias Cinder.Books.{BookGrab, BookTarget}
  alias Cinder.Catalog
  alias Cinder.Catalog.{Grab, Movie}
  alias Cinder.Download
  alias Cinder.Download.{ClientMock, GrabRecord, Intent, IntentCompletion}
  alias Cinder.Indexers
  alias Cinder.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  @kinds [:movie, :episode, :season_pack, :anime_episode, :ebook, :audiobook]

  describe "a grab through each source" do
    for kind <- @kinds, source <- [:prowlarr, :native] do
      @kind kind
      @source source

      test "#{kind} through #{source}: the record names the source and id once the intent is gone" do
        {source, id, version} = provenance(@source)
        item = item(@kind)
        expect_add("remote-#{@kind}")

        assert {:ok, owner} = grab(item, release(@kind, source, id, version))
        assert Repo.all(Intent) == []
        assert_anime_path(@kind, owner)

        for read <- reads(item) do
          assert [record] = Download.grab_records(elem(read, 0), elem(read, 1))

          assert {record.indexer_source, record.indexer_id, record.remote_id} ==
                   {source, id, "remote-#{@kind}"}
        end
      end
    end
  end

  describe "the record outlives its owner row" do
    test "a TV grab closed for import" do
      {:episode, episode} = item = item(:episode)
      expect_add("remote-closed")
      {:ok, grab} = grab(item, release(:episode, "prowlarr", 4, nil))

      {:ok, downloaded} = Catalog.mark_grab_downloaded(grab, "/downloads/Show.S01E01")
      assert {:ok, :closed, _grab} = Catalog.close_grab(downloaded)
      assert Repo.all(Grab) == []

      assert [%GrabRecord{remote_id: "remote-closed", indexer_source: "prowlarr", indexer_id: 4}] =
               Download.grab_records(:episode, episode.id)
    end

    test "a book grab deleted" do
      {:ebook, target} = item = item(:ebook)
      expect_add("remote-book")
      {:ok, grab} = grab(item, release(:ebook, "prowlarr", 4, nil))

      assert :ok = Books.Grabs.delete(grab)
      assert Repo.all(BookGrab) == []

      assert [%GrabRecord{remote_id: "remote-book", indexer_source: "prowlarr", indexer_id: 4}] =
               Download.grab_records(:book_target, target.id)
    end
  end

  test "a movie grabbed, then upgraded through an attach, lists two records newest first" do
    {:movie, movie} = item = item(:movie)
    expect_add("remote-first")
    {:ok, _movie} = grab(item, release(:movie, "prowlarr", 4, nil))

    available =
      movie
      |> Repo.reload!()
      |> Ecto.Changeset.change(status: :available, file_path: "/movies/M.mkv", download_id: nil)
      |> Repo.update!()

    expect_add("remote-second")
    upgrade = %{release(:movie, "prowlarr", 5, nil) | title: "Movie.2010.2160p.WEB-DL-GRP"}
    assert {:ok, %Movie{download_id: "remote-second"}} = Download.grab_movie(available, upgrade)

    assert ["remote-second", "remote-first"] =
             Enum.map(Download.grab_records(:movie, movie.id), & &1.remote_id)
  end

  describe "an intent whose owner row already exists" do
    test "a movie whose download id is the intent's" do
      {:movie, movie} = item = item(:movie)
      intent = submitted_intent(item, "remote-adopt")

      movie
      |> Ecto.Changeset.change(status: :downloading, download_id: "remote-adopt")
      |> Repo.update!()

      assert {:ok, %Movie{}} = Download.reconcile_intent(intent)
      assert_adopted(Download.grab_records(:movie, movie.id))
    end

    test "a TV grab of the intent's download" do
      {:episode, episode} = item = item(:episode)
      intent = submitted_intent(item, "remote-adopt")
      {:ok, _grab} = Catalog.create_grab("remote-adopt", :torrent, [episode.id])

      assert {:ok, %Grab{}} = Download.reconcile_intent(intent)
      assert_adopted(Download.grab_records(:episode, episode.id))
    end

    test "a book grab of the intent's own target" do
      {:ebook, target} = item = item(:ebook)
      intent = submitted_intent(item, "remote-adopt")
      {:ok, _grab} = Books.Grabs.create(target.id, "remote-adopt", :torrent, "Book", [])

      assert {:ok, %BookGrab{}} = Download.reconcile_intent(intent)
      assert_adopted(Download.grab_records(:book_target, target.id))
    end
  end

  # A reconcile that finds its intent deleted already, as the TV path does after
  # `Catalog.create_grab_from_intent/1` consumed it, writes no second record.
  test "a second completion of one intent writes no second record" do
    {:movie, movie} = item = item(:movie)
    intent = submitted_intent(item, "remote-twice")

    assert IntentCompletion.consume(intent) == :recorded
    assert IntentCompletion.consume(intent) == :already_completed
    assert [%GrabRecord{remote_id: "remote-twice"}] = Download.grab_records(:movie, movie.id)
  end

  # The brief puts an anime grab's record in the grab's own transaction, so a record that fails to
  # write fails the grab too, and its failed-ownership cleanup removes the download.
  test "an anime grab whose record fails to write fails with it" do
    {:anime_episode, episode} = item = item(:anime_episode)
    test_pid = self()
    expect_add("remote-anime-fail")

    stub(ClientMock, :remove, fn id, _opts ->
      send(test_pid, {:removed, id})
      :ok
    end)

    Repo.query!("""
    CREATE TRIGGER grab_record_test_abort BEFORE INSERT ON download_grab_records
    BEGIN SELECT RAISE(ABORT, 'grab record refused'); END
    """)

    assert {:error, _reason} = grab(item, release(:anime_episode, "prowlarr", 4, nil))
    assert Repo.all(Grab) == []
    assert Download.grab_records(:episode, episode.id) == []
    assert_received {:removed, "remote-anime-fail"}
  end

  # `Catalog.create_grab_from_intent/1`, which the anime path calls, consumes its intent inside the
  # grab's own transaction. An intent gone by then (here a trigger deletes it once the grab row is
  # inserted) rolls the grab back, with no record.
  test "create_grab_from_intent/1 rolls back with no record when its intent is gone mid-transaction" do
    {:episode, episode} = item = item(:episode)
    intent = submitted_intent(item, "remote-stale")

    Repo.query!("""
    CREATE TRIGGER grab_record_test_stale AFTER INSERT ON grabs
    BEGIN DELETE FROM download_intents WHERE id = #{intent.id}; END
    """)

    assert Catalog.create_grab_from_intent(intent) == {:error, :stale_intent}
    assert Repo.all(Grab) == []
    assert Repo.all(GrabRecord) == []
    assert Repo.get(Intent, intent.id)
    assert Download.grab_records(:episode, episode.id) == []
  end

  describe "no record" do
    test "for an :absent completion" do
      item = item(:movie)
      intent = cleanup_intent(item, nil)
      expect(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

      assert {:ok, :absent} = Download.reconcile_intent(intent)
      assert_no_record(intent)
    end

    test "for a :removed completion" do
      item = item(:movie)
      intent = cleanup_intent(item, "remote-removed")
      expect(ClientMock, :remove, fn "remote-removed", [delete_files: true] -> :ok end)

      assert {:ok, :removed} = Download.reconcile_intent(intent)
      assert_no_record(intent)
    end

    test "for a book grab of another target" do
      item = item(:ebook)
      {:ebook, other} = item(:ebook)
      intent = submitted_intent(item, "remote-other")
      {:ok, _grab} = Books.Grabs.create(other.id, "remote-other", :torrent, "Book", [])

      assert {:error, :download_intent_busy} = Download.reconcile_intent(intent)
      assert_no_record(intent)
    end

    test "for a release the client refuses" do
      item = item(:episode)
      expect(ClientMock, :find_by_operation_key, fn _key -> :not_found end)
      expect(ClientMock, :add, fn _release, _opts -> {:error, :bad_torrent} end)

      assert {:error, :bad_torrent} = grab(item, release(:episode, "prowlarr", 4, nil))
      assert Repo.all(Intent) == []
      assert Repo.all(GrabRecord) == []
    end

    test "for an intent dropped as :indexer_changed" do
      item = item(:movie)
      test_pid = self()
      expect(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

      stub(ClientMock, :add, fn _release, _opts ->
        send(test_pid, :added)
        {:ok, "remote-changed"}
      end)

      # No configured indexer has this id: the native indexer was deleted after the search.
      assert {:error, :indexer_changed} = grab(item, release(:movie, "native", 999_999, 1))
      refute_received :added
      assert Repo.all(Intent) == []
      assert Repo.all(GrabRecord) == []
    end
  end

  describe "the source rule" do
    for {name, stored, recorded} <- [
          {"an intent with an id and no source records Prowlarr's", {nil, 7}, {"prowlarr", 7}},
          {"an intent with no id records no source and no id", {nil, nil}, {nil, nil}},
          {"an intent with a source and no id records no source and no id", {"prowlarr", nil},
           {nil, nil}}
        ] do
      @stored stored
      @recorded recorded

      test name do
        {:movie, movie} = item = item(:movie)
        {source, id} = @stored
        expect_add("remote-rule")

        assert {:ok, _movie} = grab(item, release(:movie, source, id, nil))

        assert [%GrabRecord{} = record] = Download.grab_records(:movie, movie.id)
        assert {record.indexer_source, record.indexer_id} == @recorded
      end
    end
  end

  test "the record holds no link, no ciphertext and no link origin" do
    {:movie, movie} = item = item(:movie)
    test_pid = self()
    expect(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

    expect(ClientMock, :add, fn _release, _opts ->
      send(test_pid, {:stored, Repo.one!(Intent).release})
      {:ok, "remote-sentinel"}
    end)

    release = %{
      release(:movie, "prowlarr", 4, nil)
      | download_url: "https://idx1981.example/api?t=get&id=1&apikey=SENTINEL1981",
        download_url_origin: "https://origin1981.example"
    }

    assert {:ok, _movie} = grab(item, release)
    assert_received {:stored, stored}

    assert [%GrabRecord{remote_id: "remote-sentinel"} | _] =
             Download.grab_records(:movie, movie.id)

    values =
      Repo.query!("SELECT * FROM download_grab_records").rows
      |> List.flatten()
      |> Enum.map(&to_string/1)

    for secret <- [
          "SENTINEL1981",
          stored["download_url_ciphertext"],
          stored["download_url_origin"]
        ] do
      assert is_binary(secret) and secret != ""
      refute Enum.any?(values, &String.contains?(&1, secret)), "a column holds #{secret}"
    end
  end

  # The owner row commits before the record, so a record that fails to write must not send the
  # TV path to its cleanup, which removes the download of the grab it just created.
  test "a record write that fails keeps the intent and the grab's download, and the next pending pass records once" do
    {:episode, episode} = item = item(:episode)
    test_pid = self()
    expect_add("remote-retry")

    stub(ClientMock, :remove, fn id, _opts ->
      send(test_pid, {:removed, id})
      :ok
    end)

    Repo.query!("""
    CREATE TRIGGER grab_record_test_abort BEFORE INSERT ON download_grab_records
    BEGIN SELECT RAISE(ABORT, 'grab record refused'); END
    """)

    assert {:ok, %Grab{download_id: "remote-retry"}} =
             grab(item, release(:episode, "prowlarr", 4, nil))

    assert [%Intent{remote_id: "remote-retry"} = intent] = Repo.all(Intent)
    assert Download.grab_records(:episode, episode.id) == []

    Repo.query!("DROP TRIGGER grab_record_test_abort")

    # The pass the TV poller runs each tick (`TvPoller`), which adopts the grab.
    assert :ok = Download.reconcile_pending_intents([:episode, :season_pack])
    assert Repo.get(Intent, intent.id) == nil
    assert [%GrabRecord{}] = Download.grab_records(:episode, episode.id)
    refute_received {:removed, _id}
  end

  # A movie, a book target and an episode can share an id, so a movie or book read keys a record
  # by its kind too. An intent's target has no foreign key, so these intents name the one id.
  test "a read returns only its own kind's records" do
    shared = 1_981_000

    for {kind, episode_ids, remote} <- [
          {:movie, [], "remote-movie"},
          {:book_target, [], "remote-book"},
          {:episode, [shared], "remote-episode"}
        ] do
      intent = raw_intent(kind, shared, episode_ids, remote)
      assert IntentCompletion.consume(intent) == :recorded
    end

    assert ["remote-movie"] = remotes(Download.grab_records(:movie, shared))
    assert ["remote-book"] = remotes(Download.grab_records(:book_target, shared))
    assert ["remote-episode"] = remotes(Download.grab_records(:episode, shared))
  end

  test "an episode's read finds a season pack by any of its episodes, and no other episode's" do
    {:season_pack, [first, second]} = item = item(:season_pack)
    {:episode, other} = item(:episode)
    :recorded = IntentCompletion.consume(submitted_intent(item, "remote-pack"))

    assert ["remote-pack"] = remotes(Download.grab_records(:episode, first.id))
    assert ["remote-pack"] = remotes(Download.grab_records(:episode, second.id))
    assert [] = Download.grab_records(:episode, other.id)
  end

  defp remotes(records), do: Enum.map(records, & &1.remote_id)

  defp assert_adopted(records) do
    assert [%GrabRecord{remote_id: "remote-adopt", indexer_source: "prowlarr", indexer_id: 4}] =
             records

    assert Repo.all(Intent) == []
  end

  defp assert_no_record(intent) do
    assert Repo.get(Intent, intent.id) == nil
    assert Repo.all(GrabRecord) == []
  end

  defp assert_anime_path(:anime_episode, %Grab{} = grab),
    do: assert(%{} = Repo.reload!(grab).release_policy_snapshot)

  defp assert_anime_path(_kind, _owner), do: :ok

  defp provenance(:prowlarr), do: {"prowlarr", 4, nil}

  defp provenance(:native) do
    {:ok, row} =
      Indexers.create(
        nil,
        %{name: "Native", type: :newznab, base_url: "https://n.example", api_path: "/api"},
        %{"api_key" => "nzb-key-0123456789"}
      )

    {"native", row.id, row.credentials_version}
  end

  defp item(:movie), do: {:movie, movie_fixture(%{status: :searching})}

  defp item(:episode) do
    series = series_fixture(%{monitor_strategy: :all})
    {:episode, series |> season_fixture() |> episode_fixture()}
  end

  defp item(:season_pack) do
    season = series_fixture(%{monitor_strategy: :all}) |> season_fixture()
    episodes = for n <- 1..2, do: episode_fixture(season, %{episode_number: n})
    {:season_pack, episodes}
  end

  defp item(:anime_episode) do
    series = series_fixture(%{monitor_strategy: :all, media_profile: :anime})
    {:anime_episode, series |> season_fixture() |> episode_fixture()}
  end

  defp item(kind) when kind in [:ebook, :audiobook] do
    id = Integer.to_string(System.unique_integer([:positive]))

    {:ok, profile} =
      Catalog.create_profile(%{
        name: "Books #{id}",
        kind: kind,
        handling: :standard,
        library_path: "/tmp/cinder-books-#{id}"
      })

    {:ok, work} =
      Books.upsert_work(%{
        title: "The Dispossessed #{id}",
        identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
      })

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, kind, profile)
    {kind, target}
  end

  defp reads({:movie, movie}), do: [{:movie, movie.id}]

  defp reads({kind, episode}) when kind in [:episode, :anime_episode],
    do: [{:episode, episode.id}]

  defp reads({:season_pack, episodes}), do: Enum.map(episodes, &{:episode, &1.id})
  defp reads({_book, target}), do: [{:book_target, target.id}]

  defp grab({:movie, movie}, release), do: Download.grab_movie(movie, release)

  defp grab({kind, episode}, release) when kind in [:episode, :anime_episode],
    do: Download.grab_episodes(release, [episode.id])

  defp grab({:season_pack, episodes}, release),
    do: Download.grab_episodes(release, Enum.map(episodes, & &1.id))

  defp grab({_book, target}, release), do: Download.grab_book_target(target, release)

  defp release(:ebook, source, id, version) do
    %EbookRelease{
      title: "Le Guin - The Dispossessed (EPUB)",
      download_url: "magnet:?xt=urn:btih:ebook",
      protocol: :torrent,
      formats: [:epub],
      indexer_source: source,
      indexer_id: id,
      credentials_version: version
    }
  end

  defp release(:audiobook, source, id, version) do
    %AudiobookRelease{
      title: "Le Guin - The Dispossessed (M4B)",
      download_url: "magnet:?xt=urn:btih:audiobook",
      protocol: :torrent,
      formats: [:m4b],
      indexer_source: source,
      indexer_id: id,
      credentials_version: version
    }
  end

  defp release(kind, source, id, version) do
    %Release{
      title: title(kind),
      download_url: "magnet:?xt=urn:btih:#{kind}",
      protocol: :torrent,
      indexer_source: source,
      indexer_id: id,
      credentials_version: version
    }
  end

  defp title(:movie), do: "Movie.2010.1080p.WEB-DL-GRP"
  defp title(:episode), do: "Show.S01E01.1080p.WEB-DL-GRP"
  defp title(:season_pack), do: "Show.S01.1080p.WEB-DL-GRP"
  defp title(:anime_episode), do: "[SubsPlease] Show - 01 (1080p)"

  # An intent the client already took, with Prowlarr's indexer 4.
  defp submitted_intent(item, remote_id) do
    {kind, target_id, episode_ids} = intent_target(item)
    raw_intent(kind, target_id, episode_ids, remote_id)
  end

  defp raw_intent(kind, target_id, episode_ids, remote_id) do
    {:ok, intent} =
      Download.reserve_intent(%{
        kind: kind,
        target_id: target_id,
        episode_ids: episode_ids,
        protocol: :torrent,
        release: %Release{
          title: "Adopted.Release-GRP",
          download_url: "magnet:?xt=urn:btih:adopt-#{remote_id}",
          protocol: :torrent,
          indexer_source: "prowlarr",
          indexer_id: 4
        }
      })

    intent |> Intent.changeset(%{status: :submitted, remote_id: remote_id}) |> Repo.update!()
  end

  defp cleanup_intent(item, remote_id) do
    item
    |> submitted_intent("placeholder")
    |> Intent.changeset(%{status: :cleanup_pending, remote_id: remote_id})
    |> Repo.update!()
  end

  defp intent_target({:movie, movie}), do: {:movie, movie.id, []}
  defp intent_target({:episode, episode}), do: {:episode, episode.id, [episode.id]}

  defp intent_target({:season_pack, episodes}),
    do: {:season_pack, hd(episodes).id, Enum.map(episodes, & &1.id)}

  defp intent_target({_book, target}), do: {:book_target, target.id, []}

  defp expect_add(remote_id) do
    expect(ClientMock, :find_by_operation_key, fn _key -> :not_found end)
    expect(ClientMock, :add, fn _release, _opts -> {:ok, remote_id} end)
  end
end
