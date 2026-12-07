defmodule Cinder.Download.PermanentSubmissionErrorsTest do
  @moduledoc """
  What each of `Cinder.Download.permanent_submission_errors/0` does to a movie, a TV episode, a
  season pack, an anime episode and a book target, through the path each poller takes: the
  download intent submits the release and `abandon_reserved/2` drops the reservation, holding a
  book target or blocking a TV release first; then the movie or TV poller's own failure handling
  runs (#1449, #1492).

  A reason the client returns on `add` reaches `abandon_reserved/2` on a fresh grab from the movie
  or TV search pass, and on a stored intent's retry from either poller's pending-intent pass. Such
  a reason on a retry from the pending-intent pass never reaches the poller's own failure
  handling: a movie's is dropped (the `stored_movie_intent` cells), and a TV retry's is dropped
  once `abandon_reserved/2` tries to block a release the search pass picked (the episode retry
  tests below the table). `:invalid_intent_release` comes from a stored intent whose saved
  download link `Download` cannot read back, so its cells start from such an intent (its stored
  release holds no link ciphertext) and the poller's pending-intent pass submits it. A book target
  has no search pass, so each of its cells starts from a stored intent that `BookPoller`'s
  pending-intent pass submits.

  The movie poller's search pass reaches a stored intent itself when the pending-intent pass
  stopped short on a raise or the intent's retry came due after that pass ran. The tests in the
  "a stored movie intent the search pass reaches" block start from one or the other: a link that
  cannot be read back goes on to a fresh search and grab, and a reason the client returns parks
  the movie on the stored release's add (#1564).
  """
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.CatalogFixtures
  import Cinder.PollerHelpers, only: [stub_clean_content: 0]

  alias Cinder.Acquisition.Release
  alias Cinder.Catalog.Movie
  alias Cinder.Download
  alias Cinder.Download.{BookPoller, Intent, Poller, TvPoller}
  alias Cinder.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    on_exit(fn ->
      for poller <- [Poller, TvPoller, BookPoller],
          do: :persistent_term.erase({poller, :last_run})

      :persistent_term.erase({BookPoller, :audiobookshelf_scan_failed})
    end)

    stub_clean_content()
  end

  # The search pass, not the pending-intent pass, reaches a movie's stored intent when that pass
  # stopped short or the intent's retry came due after it ran. A stored link that cannot be read
  # back then goes on to a fresh search and grab in the same `Download.start/1` call, as the
  # pending-intent pass lets the search pass do (#1564).
  describe "a stored movie intent the search pass reaches" do
    @bravo_stored "B.Stored"
    @bravo_found "Bravo.2010.1080p.WEB-DL-GRP"

    # The intent waits out a retry delay when the pending-intent pass runs. A downloading movie's
    # client `status` call, between the two passes, makes it due.
    test "whose link cannot be read back grabs a fresh release once its retry comes due mid-poll" do
      bravo = searching_movie("Bravo", "tt0000002")
      later = DateTime.add(DateTime.utc_now(:second), 3600)
      intent = bravo.id |> stored_movie_intent(@bravo_stored, later) |> break_payload()
      movie_fixture(%{title: "Charlie", status: :downloading, download_id: "hash-charlie"})

      stub_movie_search()
      stub_find_by_operation_key(fn _call -> :not_found end)
      stub_add(fn _title -> {:ok, "hash-bravo"} end)

      stub(Cinder.Download.ClientMock, :status, fn "hash-charlie" ->
        make_due(intent)
        {:ok, %{state: :downloading}}
      end)

      start_supervised!({Poller, interval: 60_000, search_retry_after: 0})
      assert :ok = Poller.poll()

      assert movie_state(bravo.id) == %{status: :downloading, search_attempts: 0}
      assert added() == [@bravo_found]
      assert Repo.aggregate(Intent, :count) == 0
    end
  end

  # --- movie helpers -------------------------------------------------------------------------------

  defp searching_movie(title, imdb_id),
    do: movie_fixture(%{title: title, imdb_id: imdb_id, status: :searching})

  # An intent reserved for `movie_id` and seeded as if an earlier add had failed with a transient
  # error: `attempt_count: 1`, the retry due at `next_attempt_at`. A real transient failure would
  # also have counted one search attempt on the movie; these movies start at none.
  defp stored_movie_intent(movie_id, title, next_attempt_at) do
    {:ok, intent} =
      Download.reserve_intent(%{
        kind: :movie,
        target_id: movie_id,
        episode_ids: [],
        protocol: :torrent,
        release: release(title)
      })

    intent
    |> Intent.changeset(%{attempt_count: 1, next_attempt_at: next_attempt_at})
    |> Repo.update!()
  end

  defp make_due(intent) do
    Intent
    |> Repo.get!(intent.id)
    |> Intent.changeset(%{next_attempt_at: DateTime.utc_now(:second)})
    |> Repo.update!()
  end

  # Each search reports its IMDb id to the test. Only Bravo's finds a release.
  defp stub_movie_search do
    test_pid = self()

    stub(Cinder.Acquisition.IndexerMock, :search_movie, fn imdb_id, _query, _opts ->
      send(test_pid, {:search, imdb_id})
      if imdb_id == "tt0000002", do: {:ok, [indexer_result(@bravo_found)]}, else: {:ok, []}
    end)
  end

  # `answer` gets the call's number, counted from 1 across every intent's lookup.
  defp stub_find_by_operation_key(answer) do
    calls = :counters.new(1, [])

    stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _key ->
      :counters.add(calls, 1, 1)
      answer.(:counters.get(calls, 1))
    end)
  end

  defp stub_add(answer) do
    test_pid = self()

    stub(Cinder.Download.ClientMock, :add, fn release, _opts ->
      send(test_pid, {:add, release.title})
      answer.(release.title)
    end)

    stub(Cinder.Download.ClientMock, :status, fn _id -> {:ok, %{state: :downloading}} end)
  end

  defp movie_state(movie_id) do
    %Movie{status: status, search_attempts: attempts} = Repo.get!(Movie, movie_id)
    %{status: status, search_attempts: attempts}
  end

  # --- helpers -------------------------------------------------------------------------------------

  # The release titles the client was asked to add, in order.
  defp added, do: collect_added([])

  defp collect_added(titles) do
    receive do
      {:add, title} -> collect_added([title | titles])
    after
      0 -> Enum.reverse(titles)
    end
  end

  defp break_payload(intent),
    do: intent |> Intent.changeset(%{release: %{"title" => "broken"}}) |> Repo.update!()

  defp release(title),
    do: %Release{title: title, download_url: "magnet:?xt=urn:btih:#{title}", protocol: :torrent}

  defp indexer_result(title, seeders \\ 10),
    do: %{title: title, size: 2_000_000_000, download_url: "magnet:?#{title}", seeders: seeders}
end
