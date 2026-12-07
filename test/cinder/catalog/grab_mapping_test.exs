defmodule Cinder.Catalog.GrabMappingTest do
  use Cinder.DataCase, async: false

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, Grab}
  alias Cinder.Download.Intent
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  test "a persisted mapping snapshot is immutable" do
    snapshot = %{"version" => 2}

    grab =
      %Grab{}
      |> Grab.reservation_changeset(%{
        download_id: "anime-hash",
        download_protocol: :torrent,
        mapping_snapshot: snapshot
      })
      |> Repo.insert!()

    changeset = Grab.reservation_changeset(grab, %{mapping_snapshot: %{"version" => 3}})

    assert "is immutable" in errors_on(changeset).mapping_snapshot
    assert Repo.reload(grab).mapping_snapshot == snapshot
  end

  test "ownership conflict rolls back the grab and leaves the intent for cleanup" do
    season = season_fixture(series_fixture(%{monitor_strategy: :all}))
    episode_a = episode_fixture(season, episode_number: 1)
    episode_b = episode_fixture(season, episode_number: 2)
    snapshot = %{"version" => 2, "reserved_episode_ids" => [episode_a.id, episode_b.id]}
    intent = snapshot_intent!([episode_a.id, episode_b.id], snapshot)

    assert {:ok, _grab} = Catalog.create_grab("other-hash", :torrent, [episode_b.id])

    assert {:error, :episode_ownership_changed} = Catalog.create_grab_from_intent(intent)
    assert Repo.get!(Intent, intent.id)
    refute Repo.get_by(Grab, download_id: intent.remote_id)
    refute Repo.get!(Episode, episode_a.id).grab_id
  end

  describe "retry_grab_mapping/1" do
    test "rejects a stale read of an already-retried grab" do
      series = series_fixture(%{monitor_strategy: :all})
      episode = episode_fixture(season_fixture(series))
      grab = held_grab_fixture!(episode)

      assert {:ok, retried} = Catalog.retry_grab_mapping(grab)
      assert {:error, :mapping_not_held} = Catalog.retry_grab_mapping(grab)
      assert Repo.get!(Grab, grab.id).id == retried.id
    end
  end

  defp snapshot_intent!(episode_ids, snapshot, release \\ %{"title" => "Anime.Release"}) do
    Repo.insert!(%Intent{
      operation_key: Ecto.UUID.generate(),
      kind: if(length(episode_ids) == 1, do: :episode, else: :season_pack),
      target_id: hd(episode_ids),
      episode_ids: episode_ids,
      protocol: :torrent,
      release: release,
      status: :submitted,
      remote_id: "anime-#{System.unique_integer([:positive])}",
      mapping_snapshot: snapshot
    })
  end

  defp held_grab_fixture!(episode) do
    grab =
      Repo.insert!(%Grab{
        download_id: "held-#{System.unique_integer([:positive])}",
        download_protocol: :torrent,
        mapping_snapshot: %{"version" => 2, "reserved_episode_ids" => [episode.id]},
        mapping_status: :needs_mapping,
        mapping_issue: %{"version" => 1, "reason" => "ambiguous"}
      })

    episode |> Ecto.Changeset.change(grab_id: grab.id) |> Repo.update!()
    Repo.preload(grab, episodes: [season: :series])
  end
end
