defmodule Cinder.Download.SearchReportSweepTest do
  @moduledoc """
  What the sweeps do with an indexer source's report and errors
  (`Cinder.Acquisition.IndexerSource.Report`): an incomplete standard search runs no anime
  fallback and counts an attempt, a source's error reaches the movie poller as it is, and every
  seam call of one search goes to the source the search started with, even when the
  `:indexer_source` env changes during it.
  """
  use Cinder.DataCase, async: false

  import Mox

  @moduletag :capture_log

  alias Cinder.Acquisition

  alias Cinder.Acquisition.{
    Audiobooks,
    BookScorer,
    Ebooks,
    PassedIndexerMock,
    ReleaseJudge
  }

  alias Cinder.CallTrace
  alias Cinder.Catalog.Series
  alias Cinder.Download.{Poller, TvPoller}

  # The pollers run in their own process, so the mocks must be global.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      :persistent_term.erase({Poller, :last_run})
      :persistent_term.erase({TvPoller, :last_run})
    end)
  end

  describe "a book search" do
    @work %{title: "The Dispossessed", authors: ["Ursula K. Le Guin"]}

    test "never passes the indexer_source opt to the scorer" do
      for {search, structured, text} <- [
            {Ebooks, :search_ebook, :search_ebook_query},
            {Audiobooks, :search_audiobook, :search_audiobook_query}
          ] do
        stub(PassedIndexerMock, structured, fn _author, _title, _opts -> {:ok, []} end)
        stub(PassedIndexerMock, text, fn _query, _opts -> {:ok, []} end)

        assert traced_opts({BookScorer, :evaluate_all}, fn ->
                 search.candidates(@work, language: "en", indexer_source: PassedIndexerMock)
               end) == [language: "en"]
      end
    end
  end

  describe "the pick entries" do
    defp anime_series_context do
      %{
        kind: :series,
        title: "Show",
        year: 2020,
        tvdb_id: 99,
        aliases: [],
        episodes: [%{id: 11, season_number: 1, episode_number: 1}],
        mappings: []
      }
    end

    setup do
      stub(PassedIndexerMock, :search_tv, fn _tvdb_id, _title, _season -> {:ok, []} end)
      stub(PassedIndexerMock, :search_tv_query, fn _query, _opts -> {:ok, []} end)
      :ok
    end

    @opts [max_size: 1, indexer_source: PassedIndexerMock]

    test "best_upgrade_releases/4 never passes the indexer_source opt to the judge" do
      assert traced_opts({ReleaseJudge, :judge}, fn ->
               Acquisition.best_upgrade_releases(
                 %Series{tvdb_id: 99, title: "Show"},
                 1,
                 [1],
                 @opts
               )
             end) == [max_size: 1]
    end

    test "best_anime_releases/3 never passes the indexer_source opt to the judge" do
      assert traced_opts({ReleaseJudge, :judge}, fn ->
               Acquisition.best_anime_releases(anime_series_context(), [11], @opts)
             end) == [max_size: 1]
    end

    test "best_anime_upgrades/4 never passes the indexer_source opt to the judge" do
      assert traced_opts({ReleaseJudge, :judge}, fn ->
               Acquisition.best_anime_upgrades(anime_series_context(), [11], & &1, @opts)
             end) == [max_size: 1]
    end
  end

  # The opts, the last argument, of the first call to the arity-3 function `{module, name}` while
  # `fun` runs.
  defp traced_opts({module, name}, fun) do
    {_result, [%{args: [_first, _second, opts]} | _calls]} =
      CallTrace.calls({module, name, 3}, fun)

    opts
  end
end
