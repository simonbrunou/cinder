defmodule Cinder.Acquisition.IndexerSource.Native.IndexerCapsTest do
  # The caps table Native owns (#1652), read and written apart from any HTTP: the fetch is a
  # function the test hands in. The request planner's tests (`Cinder.Acquisition.Indexer.NewznabTest`)
  # cover the 7-day bound and the config_version check through real caps requests.
  #
  # Not async: the table's clock is Native's global config.
  use Cinder.DataCase, async: false

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerCaps
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @caps %{
    "modes" => %{"search" => ["q"], "tv-search" => ["q", "season"]},
    "categories" => [
      %{"id" => 2000, "name" => "Movies", "subcats" => []},
      %{"id" => 5000, "name" => "TV", "subcats" => [%{"id" => 5070, "name" => "TV/Anime"}]}
    ],
    "limits" => %{"max" => 100, "default" => nil}
  }

  # A row as Native stored it before #1744: category ids with no names.
  @old_caps %{@caps | "categories" => [2000, 5000, 5070]}

  # Caps a fetch under an older config_version answers, from the settings an edit replaced.
  @stale_caps %{@caps | "limits" => %{"max" => 50, "default" => nil}}

  setup do
    now = ~U[2026-11-26 12:00:00Z]
    ConfigCase.put_env(Native, clock: fn -> now end)

    {:ok, indexer} =
      Indexers.create(nil, %{
        name: "Indexer",
        type: :newznab,
        base_url: "https://indexer.example",
        api_path: "/api"
      })

    %{indexer: indexer, now: now}
  end

  defp fetch(answer) do
    test_pid = self()

    fn ->
      send(test_pid, :fetched)
      answer
    end
  end

  # The row a version-2 store wrote at 12:00 holding `@caps`, still as it was.
  defp assert_version_2_row_kept(indexer_id) do
    assert %IndexerCaps{config_version: 2, caps: @caps, fetched_at: fetched_at} =
             Repo.get!(IndexerCaps, indexer_id)

    assert fetched_at == ~U[2026-11-26 12:00:00.000000Z]
  end

  test "a read with no row fetches and stores the caps as they read back", %{indexer: indexer} do
    assert IndexerCaps.read(indexer, fetch({:ok, @caps})) == {:ok, @caps}
    assert_received :fetched

    assert %IndexerCaps{config_version: 1, caps: @caps, fetched_at: fetched_at} =
             Repo.get!(IndexerCaps, indexer.id)

    assert fetched_at == ~U[2026-11-26 12:00:00.000000Z]

    assert IndexerCaps.read(indexer, fetch({:ok, %{}})) == {:ok, @caps}
    refute_received :fetched
  end

  test "a failed fetch answers its error and changes no row", %{indexer: indexer, now: now} do
    assert {:ok, @caps} = IndexerCaps.read(indexer, fetch({:ok, @caps}))

    assert IndexerCaps.refetch(indexer, fetch({:error, :timeout})) == {:error, :timeout}
    assert_received :fetched
    assert %IndexerCaps{caps: @caps, fetched_at: fetched_at} = Repo.get!(IndexerCaps, indexer.id)
    assert DateTime.compare(fetched_at, now) == :eq
  end

  test "a read for an indexer deleted during the fetch answers the caps and stores none",
       %{indexer: indexer} do
    fetch = fn ->
      :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      {:ok, @caps}
    end

    assert IndexerCaps.read(indexer, fetch) == {:ok, @caps}
    refute Repo.get(IndexerCaps, indexer.id)
  end

  test "a failed refetch leaves a usable row answering the next read", %{indexer: indexer} do
    assert {:ok, @caps} = IndexerCaps.read(indexer, fetch({:ok, @caps}))
    assert_received :fetched
    assert IndexerCaps.refetch(indexer, fetch({:error, :timeout})) == {:error, :timeout}
    assert_received :fetched

    assert IndexerCaps.read(indexer, fetch({:ok, %{}})) == {:ok, @caps}
    refute_received :fetched
  end

  test "a fresh row of the shape stored before #1744 is refetched and replaced",
       %{indexer: indexer, now: now} do
    assert {:ok, @old_caps} = IndexerCaps.refetch(indexer, fetch({:ok, @old_caps}))
    assert_received :fetched

    assert %IndexerCaps{config_version: 1, fetched_at: fetched_at} =
             Repo.get!(IndexerCaps, indexer.id)

    assert DateTime.compare(fetched_at, now) == :eq

    assert IndexerCaps.read(indexer, fetch({:ok, @caps})) == {:ok, @caps}
    assert_received :fetched
    assert %IndexerCaps{caps: @caps} = Repo.get!(IndexerCaps, indexer.id)

    assert IndexerCaps.read(indexer, fetch({:ok, %{}})) == {:ok, @caps}
    refute_received :fetched
  end

  test "a failed refetch of a row of the old shape answers its error and keeps the row",
       %{indexer: indexer} do
    assert {:ok, @old_caps} = IndexerCaps.refetch(indexer, fetch({:ok, @old_caps}))
    assert_received :fetched

    assert IndexerCaps.read(indexer, fetch({:error, :timeout})) == {:error, :timeout}
    assert_received :fetched
    assert %IndexerCaps{caps: @old_caps} = Repo.get!(IndexerCaps, indexer.id)
  end

  test "a row that lists no category reads the same in either shape and is used",
       %{indexer: indexer} do
    caps = %{@caps | "categories" => []}
    assert {:ok, ^caps} = IndexerCaps.refetch(indexer, fetch({:ok, caps}))
    assert_received :fetched

    assert IndexerCaps.read(indexer, fetch({:ok, @caps})) == {:ok, caps}
    refute_received :fetched
  end

  describe "a fetch under an older config_version, ending after an edit's fetch stored its row" do
    # The indexer before and after an edit that raises its config_version, and the row the
    # edited indexer's refetch stored at 12:00. The clock then moves to 12:05.
    defp edited!(indexer) do
      {:ok, edited} = Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/api2"})
      assert {indexer.config_version, edited.config_version} == {1, 2}

      assert IndexerCaps.refetch(edited, fetch({:ok, @caps})) == {:ok, @caps}
      assert_received :fetched
      ConfigCase.put_env(Native, clock: fn -> ~U[2026-11-26 12:05:00Z] end)
      edited
    end

    defp assert_edited_row_kept(edited) do
      assert_version_2_row_kept(edited.id)
      assert IndexerCaps.read(edited, fetch({:ok, %{}})) == {:ok, @caps}
      refute_received :fetched
    end

    test "a stale refetch answers its caps and leaves the newer row", %{indexer: indexer} do
      edited = edited!(indexer)

      assert IndexerCaps.refetch(indexer, fetch({:ok, @stale_caps})) == {:ok, @stale_caps}
      assert_received :fetched
      assert_edited_row_kept(edited)
    end

    test "a stale read finds the newer row unusable, fetches, answers and leaves it",
         %{indexer: indexer} do
      edited = edited!(indexer)

      assert IndexerCaps.read(indexer, fetch({:ok, @stale_caps})) == {:ok, @stale_caps}
      assert_received :fetched
      assert_edited_row_kept(edited)
    end
  end

  describe "read/3" do
    # A slot function that tells the test it ran, runs `meanwhile` (what happens while the search
    # waits for the slot), then the function it was handed.
    defp in_slot(meanwhile \\ fn -> :ok end) do
      test_pid = self()

      fn held ->
        send(test_pid, :in_slot)
        meanwhile.()
        held.()
      end
    end

    # A row of `indexer` stored at 12:00, usable unless `attrs` say otherwise.
    defp put_row!(indexer, attrs \\ []) do
      %IndexerCaps{
        configured_indexer_id: indexer.id,
        config_version: indexer.config_version,
        caps: @caps,
        fetched_at: ~U[2026-11-26 12:00:00.000000Z]
      }
      |> struct!(attrs)
      |> Repo.insert!()
    end

    test "a usable row answers with no slot and no fetch", %{indexer: indexer} do
      put_row!(indexer)

      assert IndexerCaps.read(indexer, fetch({:ok, %{}}), in_slot()) == {:ok, @caps}
      refute_received :in_slot
      refute_received :fetched
    end

    test "with no row, the slot's re-read finds none and fetches and stores the caps",
         %{indexer: indexer} do
      assert IndexerCaps.read(indexer, fetch({:ok, @caps}), in_slot()) == {:ok, @caps}
      assert_received :in_slot
      assert_received :fetched
      assert %IndexerCaps{config_version: 1, caps: @caps} = Repo.get!(IndexerCaps, indexer.id)
    end

    test "a usable row stored while the read waited for the slot answers, with no fetch and no write",
         %{indexer: indexer} do
      ConfigCase.put_env(Native, clock: fn -> ~U[2026-11-26 13:00:00Z] end)

      assert IndexerCaps.read(indexer, fetch({:ok, %{}}), in_slot(fn -> put_row!(indexer) end)) ==
               {:ok, @caps}

      assert_received :in_slot
      refute_received :fetched

      assert %IndexerCaps{fetched_at: ~U[2026-11-26 12:00:00.000000Z]} =
               Repo.get!(IndexerCaps, indexer.id)
    end

    for {label, attrs} <- [
          {"under an older config_version", quote(do: [config_version: 0])},
          {"7 days old", quote(do: [fetched_at: ~U[2026-11-19 12:00:00.000000Z]])},
          {"of the shape stored before #1744", quote(do: [caps: @old_caps])}
        ] do
      test "a row #{label} stored while the read waited is fetched again in the slot",
           %{indexer: indexer} do
        meanwhile = fn -> put_row!(indexer, unquote(attrs)) end

        assert IndexerCaps.read(indexer, fetch({:ok, @caps}), in_slot(meanwhile)) ==
                 {:ok, @caps}

        assert_received :in_slot
        assert_received :fetched

        assert %IndexerCaps{config_version: 1, caps: @caps, fetched_at: fetched_at} =
                 Repo.get!(IndexerCaps, indexer.id)

        assert fetched_at == ~U[2026-11-26 12:00:00.000000Z]
      end
    end

    test "a row under a higher config_version stored while the read waited is fetched again and kept",
         %{indexer: indexer} do
      ConfigCase.put_env(Native, clock: fn -> ~U[2026-11-26 13:00:00Z] end)
      meanwhile = fn -> put_row!(indexer, config_version: 2) end

      assert IndexerCaps.read(indexer, fetch({:ok, @stale_caps}), in_slot(meanwhile)) ==
               {:ok, @stale_caps}

      assert_received :in_slot
      assert_received :fetched
      assert_version_2_row_kept(indexer.id)
    end

    test "a slot that answers an error without running the read answers it and stores nothing",
         %{indexer: indexer} do
      held_back = fn _held -> {:error, {:skipped, :deadline}} end

      assert IndexerCaps.read(indexer, fetch({:ok, @caps}), held_back) ==
               {:error, {:skipped, :deadline}}

      refute_received :fetched
      refute Repo.get(IndexerCaps, indexer.id)
    end
  end
end
