defmodule Cinder.Download.GrabRecordTest do
  @moduledoc """
  An intent that completes with an owner row tries to leave a grab record naming the indexer
  source and id of the release it submitted, which `Download.grab_records/2` reads after the
  intent and the owner row are gone (#1981). An intent that ends with no owner leaves none.
  """
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.CatalogFixtures

  alias Cinder.Acquisition.Release
  alias Cinder.Books
  alias Cinder.Books.{BookGrab, BookTarget}
  alias Cinder.Catalog
  alias Cinder.Catalog.{Grab, Movie}
  alias Cinder.Download
  alias Cinder.Download.{ClientMock, GrabRecord, Intent}
  alias Cinder.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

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

    test "a book grab of the intent's own target" do
      {:ebook, target} = item = item(:ebook)
      intent = submitted_intent(item, "remote-adopt")
      {:ok, _grab} = Books.Grabs.create(target.id, "remote-adopt", :torrent, "Book", [])

      assert {:ok, %BookGrab{}} = Download.reconcile_intent(intent)
      assert_adopted(Download.grab_records(:book_target, target.id))
    end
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

  defp assert_adopted(records) do
    assert [%GrabRecord{remote_id: "remote-adopt", indexer_source: "prowlarr", indexer_id: 4}] =
             records

    assert Repo.all(Intent) == []
  end

  defp item(:movie), do: {:movie, movie_fixture(%{status: :searching})}

  defp item(:episode) do
    series = series_fixture(%{monitor_strategy: :all})
    {:episode, series |> season_fixture() |> episode_fixture()}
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

  defp grab({:movie, movie}, release), do: Download.grab_movie(movie, release)

  defp grab({kind, episode}, release) when kind in [:episode, :anime_episode],
    do: Download.grab_episodes(release, [episode.id])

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
