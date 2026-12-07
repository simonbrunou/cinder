defmodule Cinder.Catalog.OfferedActionsTest do
  use Cinder.DataCase, async: true

  import Cinder.CatalogFixtures
  import Mox

  alias Cinder.Catalog
  alias Cinder.Catalog.{Attention, Grab, GrabFile}
  alias Cinder.Repo

  setup :verify_on_exit!

  defp seed_grab(state) do
    series = series_fixture(%{monitor_strategy: :all})
    episode = episode_fixture(season_fixture(series))
    {:ok, grab} = Catalog.create_grab("hash-#{state}", :torrent, [episode.id], "Show.S01.1080p")
    seed_grab_state(grab, state)
    Enum.find(Catalog.list_grabs(), &(&1.id == grab.id))
  end

  defp seed_grab_state(_grab, :downloading), do: :ok

  defp seed_grab_state(grab, :downloaded),
    do: Repo.update!(Ecto.Changeset.change(grab, content_path: "/downloads/show"))

  defp seed_grab_state(grab, :needs_mapping),
    do:
      Repo.update!(
        Ecto.Changeset.change(grab,
          content_path: "/downloads/show",
          mapping_status: :needs_mapping,
          mapping_issue: %{"version" => 1, "reason" => "unresolved_file"}
        )
      )

  defp seed_grab_state(grab, :verification_blocked),
    do:
      Repo.update!(
        Ecto.Changeset.change(grab,
          content_path: "/downloads/show",
          mapping_status: :verification_blocked
        )
      )

  defp seed_grab_state(grab, :residual_files) do
    seed_grab_state(grab, :downloaded)

    Repo.insert!(%GrabFile{
      grab_id: grab.id,
      relative_path: "extra.mkv",
      size: 10,
      device: 1,
      inode: 2
    })
  end

  # The struct the caller rendered is the expectation: an action offered for it refuses a row that
  # has since moved to a state where the classification would not offer it.
  describe "an offered action refuses a row that changed underneath" do
    test "cancel on a stale grab refuses one now held for mapping" do
      stale = seed_grab(:verification_blocked)

      Repo.update_all(from(g in Grab, where: g.id == ^stale.id),
        set: [mapping_status: :needs_mapping]
      )

      assert Catalog.cancel_grab(stale) == {:error, :not_cancellable}
      assert Repo.get!(Grab, stale.id).mapping_status == :needs_mapping
    end
  end

  describe "counts/0" do
    test "is all zeroes with nothing in the catalog" do
      zero = %{active: 0, attention: 0, waiting: 0, idle: 0}
      assert Attention.counts() == %{movie: zero, grab: zero, series: zero, book: zero}
      assert Attention.attention_count() == 0
    end
  end
end
