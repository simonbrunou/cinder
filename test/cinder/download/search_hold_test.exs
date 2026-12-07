defmodule Cinder.Download.SearchHoldTest do
  @moduledoc """
  The search hold of the movie and TV pollers (`Cinder.Download.PollerSkeleton`): a search that
  reached no indexer, because every indexer that could take a query was skipped
  (`{:indexers_backing_off, retry_at}`) or none is enabled (`:no_indexers`), costs no strike and
  no attempt, and the poller searches that title again only once `retry_at` passes, 60 s after
  the search when `retry_at` is not in the future by then, or `no_indexers_hold` seconds after
  the search.

  Every test runs the pollers with `search_retry_after: 0`, so the search backoff never stops a
  second search: only the hold can. A test counts searches through stubs that send each one to
  the test process, since the poller's `isolate/2` swallows a raise from a stub.
  """
  use Cinder.DataCase, async: false

  import Mox

  @moduletag :capture_log

  alias Cinder.Acquisition.IndexerMock
  alias Cinder.Catalog.Episode
  alias Cinder.Download.{Poller, TvPoller}
  alias Cinder.Repo

  import Cinder.CatalogFixtures

  # The pollers run in their own process, so the mocks must be global.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      :persistent_term.erase({Poller, :last_run})
      :persistent_term.erase({TvPoller, :last_run})
    end)
  end

  defp seconds_from_now(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp in_an_hour, do: seconds_from_now(3_600)

  defp start_poller(poller, opts \\ []) do
    start_supervised!({poller, Keyword.merge([interval: 60_000, search_retry_after: 0], opts)})
  end

  # The holds the poller `pid` keeps in its process dictionary, by unit id.
  defp holds(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    Keyword.get(dictionary, :search_holds, %{})
  end

  defp searches(tag) do
    receive do
      {^tag, _detail} -> 1 + searches(tag)
    after
      0 -> 0
    end
  end

  # A hold that a search between `before` and `later` set for 60 s from the moment it held.
  defp assert_ends_60_s_after(until, before, later) do
    assert DateTime.compare(until, DateTime.add(before, 60)) != :lt
    assert DateTime.compare(until, DateTime.add(later, 60)) != :gt
  end

  defp tv_series(attrs \\ %{}),
    do: series_fixture(Map.merge(%{tvdb_id: 99, monitor_strategy: :all}, attrs))

  # Answers each season query of series 99 with `by_season[season]` and reports it to the test.
  defp answer_season_search(by_season) do
    test_pid = self()

    stub(IndexerMock, :search_tv, fn 99, "Show", season ->
      send(test_pid, {:season_search, season})
      Map.fetch!(by_season, season)
    end)
  end

  defp season_searches(season) do
    receive do
      {:season_search, ^season} -> 1 + season_searches(season)
    after
      0 -> 0
    end
  end

  describe "the TV poller" do
    test "holds an episode with no enabled indexer for 60 s after the search, with no attempt" do
      series = tv_series()
      episode = episode_fixture(season_fixture(series))
      answer_season_search(%{1 => {:error, :no_indexers}})
      pid = start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})

      before = DateTime.utc_now()
      assert :ok = TvPoller.poll()
      later = DateTime.utc_now()

      assert [{id, until}] = Map.to_list(holds(pid))
      assert id == episode.id
      assert DateTime.compare(until, DateTime.add(before, 60)) != :lt
      assert DateTime.compare(until, DateTime.add(later, 60)) != :gt

      assert :ok = TvPoller.poll()

      assert season_searches(1) == 1
      assert %Episode{search_attempts: 0} = Repo.get!(Episode, episode.id)
    end

    test "holds an anime search's episodes for 60 s when the backoff that ends first has ended" do
      series = tv_series(%{media_profile: :anime})
      episode = episode_fixture(season_fixture(series))
      test_pid = self()

      stub(IndexerMock, :search_tv, fn 99, "Show", _season ->
        send(test_pid, {:anime_search, :id})
        {:error, {:indexers_backing_off, seconds_from_now(-30)}}
      end)

      # An hour ahead, so a hold until this later end fails the 60 s bounds below.
      stub(IndexerMock, :search_tv_query, fn _query, _opts ->
        send(test_pid, {:anime_search, :query})
        {:error, {:indexers_backing_off, in_an_hour()}}
      end)

      pid = start_poller(TvPoller)
      before = DateTime.utc_now()
      assert :ok = TvPoller.poll()
      later = DateTime.utc_now()

      assert_received {:anime_search, :id}
      assert_received {:anime_search, :query}
      searches(:anime_search)
      assert [{id, until}] = Map.to_list(holds(pid))
      assert id == episode.id
      assert_ends_60_s_after(until, before, later)

      assert :ok = TvPoller.poll()

      assert searches(:anime_search) == 0
      assert %Episode{search_attempts: 0} = Repo.get!(Episode, episode.id)
    end
  end
end
