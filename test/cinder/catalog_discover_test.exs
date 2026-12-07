defmodule Cinder.CatalogDiscoverTest do
  use Cinder.DataCase, async: true

  import Mox

  alias Cinder.Catalog

  setup :verify_on_exit!

  setup do
    # search_discover always hits all four endpoints; default persons/collections empty.
    stub(Cinder.Catalog.TMDBMock, :search_person, fn _, _ -> {:ok, []} end)
    stub(Cinder.Catalog.TMDBMock, :search_collection, fn _, _ -> {:ok, []} end)
    :ok
  end

  @movie %{tmdb_id: 1, title: "A Movie", year: 2000, poster_path: "/m.jpg"}
  @show %{tmdb_id: 2, title: "A Show", year: 2001, poster_path: "/s.jpg"}

  # The four sides run as tasks linked to the caller; the task fun must convert a
  # raise/exit into the side's {:error, _} contract or it takes the LiveView down.
  @tag :capture_log
  test "a side that raises is omitted instead of crashing the caller" do
    stub(Cinder.Catalog.TMDBMock, :search, fn _, "en" -> {:ok, [@movie]} end)
    stub(Cinder.Catalog.TMDBMock, :search_tv, fn _, "en" -> {:ok, [@show]} end)
    stub(Cinder.Catalog.TMDBMock, :search_person, fn _, "en" -> raise "boom" end)

    assert {:ok, results} = Catalog.search_discover("x")
    assert Enum.map(results, & &1.tmdb_id) == [1, 2]
  end

  # A pool-checkout timeout exits (GenServer call timeout) rather than raising.
  @tag :capture_log
  test "a side that exits is omitted instead of crashing the caller" do
    stub(Cinder.Catalog.TMDBMock, :search, fn _, "en" -> {:ok, [@movie]} end)
    stub(Cinder.Catalog.TMDBMock, :search_tv, fn _, "en" -> {:ok, [@show]} end)

    stub(Cinder.Catalog.TMDBMock, :search_collection, fn _, "en" ->
      exit({:timeout, {GenServer, :call, []}})
    end)

    assert {:ok, results} = Catalog.search_discover("x")
    assert Enum.map(results, & &1.tmdb_id) == [1, 2]
  end
end
