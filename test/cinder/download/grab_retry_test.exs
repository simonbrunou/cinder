defmodule Cinder.Download.GrabRetryTest do
  @moduledoc """
  How a reserved grab retries a fetch failure the download check keeps (#1658,
  `Cinder.Download.GrabFailure.retry_class/1`): an indexer limit waits with no attempt counted and
  no strike, a capped failure drops the grab at its fifth attempt with no block row, and any other
  failure retries with no cap.

  Each test selects the Prowlarr source, whose `fetch_download/3` is `Fetch.bytes/3`. Most
  `ClientMock.add/2` stubs fetch the link through the `fetch:` function they get, against a
  `Req.Test` plug that answers as the test's indexer. The TV sweep tests search through the mock
  source, whose client returns the answer with no fetch. The cleanup test and the two tests of a
  limit on an intent that became a cleanup or was deleted during the add fetch nothing either.
  """
  use Cinder.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog, only: [with_log: 1]
  import Mox
  import Cinder.CatalogFixtures
  import Cinder.PollerHelpers, only: [stub_clean_content: 0]

  alias Cinder.Acquisition.{EbookRelease, IndexerSource, Release}
  alias Cinder.Books
  alias Cinder.Books.BookTarget
  alias Cinder.Catalog
  alias Cinder.Catalog.Movie
  alias Cinder.ConfigCase
  alias Cinder.Download
  alias Cinder.Download.Client.Sabnzbd
  alias Cinder.Download.{ClientMock, Intent, Poller, TvPoller}
  alias Cinder.GuardedWrite
  alias Cinder.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!
  setup {Req.Test, :set_req_test_to_shared}

  setup do
    ConfigCase.put_env(:indexer_source, IndexerSource.Prowlarr)
    stub_clean_content()
  end

  # Prowlarr's base URL in the test config: a link on it records it as the link's origin.
  @origin "http://prowlarr:9696"
  @link "http://prowlarr:9696/1/download"

  describe "an indexer limit" do
    test "Newznab error 500 without \"limit\" is a capped retry with a strike" do
      {:movie, movie} = target = target(:movie)
      intent = reserve(target)
      fetching_client(newznab_error(500, "Internal error"))

      assert :ok = Download.reconcile_pending_intents([:movie])

      assert %Intent{attempt_count: 1, last_error: "{:indexer_error, 500}"} =
               Repo.get!(Intent, intent.id)

      assert Repo.reload!(movie).search_attempts == 4
    end

    # The TV search reads the mock source, so the client returns the limit itself. The wait's log
    # line names the episodes, never the indexer's release title.
    test "the TV sweep spends no search attempt for it" do
      {:episode, %{episodes: [episode]}} = target(:episode)
      mock_tv_search(title(:episode))
      answering_client({:error, {:indexer_limit, DateTime.add(DateTime.utc_now(:second), 600)}})

      # The suite's Logger level is :warning; the module level lets this :info line through.
      Logger.put_module_level(TvPoller, :info)
      on_exit(fn -> Logger.delete_module_level(TvPoller) end)
      log = ExUnit.CaptureLog.capture_log([level: :info], &poll_tv/0)

      assert log =~ "tv grab of episodes [#{episode.id}] waits"
      refute log =~ title(:episode)
      assert Repo.reload!(episode).search_attempts == 0
      assert [%Intent{attempt_count: 0}] = Repo.all(Intent)
    end

    test "a limit on an intent deleted during the add writes nothing" do
      intent = reserve(target(:movie))
      until = DateTime.add(DateTime.utc_now(:second), 600)

      stub(ClientMock, :add, fn _release, _opts ->
        Repo.delete!(intent)
        {:error, {:indexer_limit, until}}
      end)

      stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

      assert {:error, {:indexer_limit, ^until}} = Download.reconcile_intent(intent)
      assert Repo.get(Intent, intent.id) == nil
    end
  end

  describe "a capped failure" do
    # The search pass's own write-back reads the strike the intent's retry took; the fifth
    # attempt's drop answers :grab_retries_exhausted, which the search pass skips.
    test "the movie poller counts each attempt once, the fifth included" do
      movie = searching_movie("tt1658003", 0)
      stub_search(title(:movie))
      fetching_client(&Plug.Conn.send_resp(&1, 503, "busy"))

      poll_movies(3600)
      assert Repo.reload!(movie).search_attempts == 1

      for attempts <- 2..5 do
        Intent |> Repo.one!() |> due!()
        assert :ok = Poller.poll()
        assert Repo.reload!(movie).search_attempts == attempts
      end

      assert Repo.all(Intent) == []
      assert Repo.reload!(movie).status == :searching
    end

    test "a redirect from an https source to http is capped" do
      {:movie, movie} = target = target(:movie)

      intent =
        target
        |> reserve("https://indexer.example/dl/1.torrent", "https://indexer.example")
        |> with_attempts(4)

      fetching_client(plug(:downgrade))

      assert :ok = Download.reconcile_pending_intents([:movie])

      assert Repo.get(Intent, intent.id) == nil
      assert Repo.reload!(movie).search_attempts == 4
    end

    # A cancel that turns the intent into a cleanup while the add runs owns the row from then on,
    # so the attempt that reaches the cap neither deletes it nor holds the book target.
    for kind <- [:episode, :book_target] do
      @kind kind

      test "the fifth attempt leaves a #{kind} intent that became a cleanup during the add as it is" do
        {_kind, owner} = target = target(@kind)
        intent = target |> reserve() |> with_attempts(4)

        stub(ClientMock, :add, fn _release, _opts ->
          {1, _} =
            Repo.update_all(from(i in Intent, where: i.id == ^intent.id),
              set: [status: :cleanup_pending, remote_id: "hash-cancelled"]
            )

          {:error, {:torrent_fetch_status, 503}}
        end)

        stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

        assert {:error, {:torrent_fetch_status, 503}} = Download.reconcile_intent(intent)
        assert %Intent{status: :cleanup_pending} = Repo.get!(Intent, intent.id)

        if @kind == :book_target,
          do: assert(%BookTarget{status: :monitored} = Repo.reload!(owner))
      end
    end

    test "earlier uncapped failures count toward the cap" do
      {:episode, _} = target = target(:episode)
      intent = reserve(target)

      fetching_client(&Req.Test.transport_error(&1, :econnrefused))

      for _ <- 1..3 do
        assert :ok = Download.reconcile_pending_intents([:episode])
        due!(intent)
      end

      fetching_client(&Plug.Conn.send_resp(&1, 503, "busy"))
      assert :ok = Download.reconcile_pending_intents([:episode])
      assert %Intent{attempt_count: 4} = Repo.get!(Intent, intent.id)
      due!(intent)

      assert :ok = Download.reconcile_pending_intents([:episode])
      assert Repo.get(Intent, intent.id) == nil
    end
  end

  # The cap's claim of a book target's intent runs in one transaction with the target's hold
  # (#1768).
  describe "a book target's hold at the cap" do
    setup do
      Cinder.TestNotifier.subscribe()
      :ok
    end

    test "a hold that raises keeps the intent at its fourth attempt, and the next pass holds" do
      {:book_target, book} = target = target(:book_target)
      intent = target |> reserve() |> with_attempts(4)
      fetching_client(&Plug.Conn.send_resp(&1, 503, "busy"))

      pass_raising_in_hold()

      assert %Intent{status: :reserved, attempt_count: 4} = Repo.get(Intent, intent.id)
      assert %BookTarget{status: :monitored} = Repo.reload!(book)
      refute_received {:notify, {:book_target_held, _}}

      Repo.query!("DROP TRIGGER grab_retry_test_hold_raises")
      assert :ok = Download.reconcile_pending_intents([:book_target])

      assert Repo.get(Intent, intent.id) == nil

      assert %BookTarget{status: :held, hold_reason: "grab_retries_exhausted"} =
               Repo.reload!(book)

      assert_received {:notify, {:book_target_held, %BookTarget{id: id}}}
      assert id == book.id
      refute_received {:notify, {:book_target_held, _}}
    end

    test "the claim's hold refuses to run inside another transaction" do
      {:book_target, book} = target(:book_target)

      assert_raise ArgumentError, ~r/outermost/, fn ->
        GuardedWrite.transaction(fn ->
          Books.hold_target_on_claim(book.id, :grab_retries_exhausted, fn -> :ok end)
          Repo.rollback(:after_hold)
        end)
      end

      assert %BookTarget{status: :monitored} = Repo.reload!(book)
      refute_received {:notify, {:book_target_held, _}}
    end

    test "the in-frame hold sends no held notification when its frame rolls back" do
      {:book_target, book} = target(:book_target)

      assert {:error, :after_hold} =
               GuardedWrite.transaction(fn ->
                 assert {:ok, %BookTarget{status: :held}} =
                          Books.hold_target_in_frame(book.id, :grab_retries_exhausted)

                 Repo.rollback(:after_hold)
               end)

      assert %BookTarget{status: :monitored} = Repo.reload!(book)
      refute_received {:notify, {:book_target_held, _}}

      assert {:ok, {:ok, held}} =
               GuardedWrite.transaction(fn ->
                 Books.hold_target_in_frame(book.id, :grab_retries_exhausted)
               end)

      refute_received {:notify, {:book_target_held, _}}
      assert :ok = Books.announce_hold(held)
      assert_received {:notify, {:book_target_held, %BookTarget{id: id, work: %{title: _}}}}
      assert id == book.id
    end

    test "a target deleted during the fifth add loses its intent with nothing held" do
      {:book_target, book} = target = target(:book_target)
      intent = target |> reserve() |> with_attempts(4)
      stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)

      stub(ClientMock, :add, fn _release, _opts ->
        Repo.delete!(book)
        {:error, {:torrent_fetch_status, 503}}
      end)

      assert {:error, :grab_retries_exhausted} = Download.reconcile_intent(intent)
      assert Repo.get(Intent, intent.id) == nil
      assert Repo.get(BookTarget, book.id) == nil
      refute_received {:notify, {:book_target_held, _}}
    end

    # The adapter names only the `book_targets_profile_integrity` triggers, which fire on an insert
    # or a write of `profile_id` or `media_kind`, never on a hold, so a test trigger raises their
    # message on the hold's status write.
    test "a hold the adapter refuses still drops the intent and leaves the target monitored" do
      {:book_target, book} = target = target(:book_target)
      intent = target |> reserve() |> with_attempts(4)
      fetching_client(&Plug.Conn.send_resp(&1, 503, "busy"))

      Repo.query!("""
      CREATE TRIGGER grab_retry_test_hold_refused BEFORE UPDATE OF status ON book_targets
      WHEN NEW.status = 'held'
      BEGIN SELECT RAISE(ABORT, 'CHECK constraint failed: book_targets_profile_integrity'); END
      """)

      {result, log} = with_log(fn -> Download.reconcile_intent(intent) end)

      assert result == {:error, :grab_retries_exhausted}
      assert log =~ "hold refused: :invalid_media_profile"
      assert Repo.get(Intent, intent.id) == nil
      assert %BookTarget{status: :monitored} = Repo.reload!(book)
      refute_received {:notify, {:book_target_held, _}}
    end
  end

  describe "an uncapped failure" do
    # SABnzbd queued the NZB under a name that carries the operation key, but its reply grew past
    # the client's own size cap. The intent keeps the key, so the next pass finds the job.
    test "a SABnzbd reply past its size cap keeps the intent, and the next pass adopts the job" do
      {:movie, movie} = target(:movie)
      release = %{release(title(:movie), @link, @origin) | protocol: :usenet}
      intent = reserve(:movie, movie.id, [], release) |> with_attempts(4)

      {1, _} =
        Repo.update_all(from(i in Intent, where: i.id == ^intent.id), set: [protocol: :usenet])

      intent = Repo.get!(Intent, intent.id)
      test_pid = self()
      ConfigCase.put_env(:download_clients, %{usenet: Sabnzbd})

      Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
        case {conn.request_path, conn.params["mode"]} do
          {"/1/download", _mode} ->
            Plug.Conn.send_resp(conn, 200, Cinder.NzbFixture.minimal())

          {"/api", "addfile"} ->
            send(test_pid, {:accepted, conn.params["nzbname"]})
            Plug.Conn.send_resp(conn, 200, :binary.copy(" ", 4 * 1024 * 1024 + 1))

          {"/api", mode} when mode in ["queue", "history"] ->
            Req.Test.json(conn, %{mode => %{"slots" => []}})
        end
      end)

      assert {:error, :response_too_large} = Download.reconcile_intent(intent)
      assert_received {:accepted, name}
      assert String.ends_with?(name, ".cinder-" <> intent.operation_key)
      assert %Intent{status: :reserved, attempt_count: 5} = Repo.get!(Intent, intent.id)

      Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
        slots = [%{"filename" => name, "nzo_id" => "nzo-accepted"}]

        case conn.params["mode"] do
          "queue" -> Req.Test.json(conn, %{"queue" => %{"slots" => slots}})
          "history" -> Req.Test.json(conn, %{"history" => %{"slots" => []}})
        end
      end)

      due!(intent)
      Download.reconcile_intent(Repo.get!(Intent, intent.id))

      assert Repo.get(Intent, intent.id) == nil
      assert %Movie{download_id: "nzo-accepted"} = Repo.reload!(movie)
    end
  end

  # --- helpers ---------------------------------------------------------------------------------

  # A test trigger makes the hold's status write raise, with a message the adapter does not name,
  # and the pending pass raises with it.
  defp pass_raising_in_hold do
    Repo.query!("""
    CREATE TRIGGER grab_retry_test_hold_raises BEFORE UPDATE OF status ON book_targets
    WHEN NEW.status = 'held' BEGIN SELECT RAISE(ABORT, 'grab_retry_test_hold_raises'); END
    """)

    assert_raise Exqlite.Error, ~r/grab_retry_test_hold_raises/, fn ->
      Download.reconcile_pending_intents([:book_target])
    end
  end

  defp newznab_error(code, description, status \\ 200) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/xml")
      |> Plug.Conn.send_resp(
        status,
        ~s(<?xml version="1.0" encoding="UTF-8"?>\n<error code="#{code}" description="#{description}"/>)
      )
    end
  end

  defp plug(:downgrade) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "http://indexer.example/dl/1.torrent")
      |> Plug.Conn.send_resp(302, "")
    end
  end

  # The client holds no job for the intent, and its `add/2` fetches the link through the `fetch:`
  # function it gets, against `plug`, and accepts what the fetch returns as a file.
  defp fetching_client(plug) do
    Req.Test.stub(Cinder.GrabRetryStub, plug)
    stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)
    stub(ClientMock, :status, fn _id -> {:ok, %{state: :downloading}} end)

    stub(ClientMock, :add, fn release, opts ->
      fetched =
        Keyword.fetch!(opts, :fetch).(release.download_url, release.download_url_origin,
          max_bytes: 64 * 1024,
          error_tag: :torrent_fetch_status,
          plug: {Req.Test, Cinder.GrabRetryStub},
          resolver: fn _host -> {:ok, [{93, 184, 216, 34}]} end
        )

      with {:ok, _bytes} <- fetched, do: {:ok, "remote-#{System.unique_integer([:positive])}"}
    end)
  end

  defp due!(intent) do
    {1, _} =
      Repo.update_all(from(i in Intent, where: i.id == ^intent.id),
        set: [next_attempt_at: DateTime.add(DateTime.utc_now(:second), -1, :second)]
      )
  end

  defp with_attempts(intent, count) do
    intent |> Intent.changeset(%{attempt_count: count}) |> Repo.update!()
  end

  defp target(:movie) do
    movie = movie_fixture(%{imdb_id: "tt1658#{System.unique_integer([:positive])}"})
    {:ok, movie} = seed_movie_state(movie, %{status: :searching, search_attempts: 3})
    {:movie, movie}
  end

  defp target(:episode) do
    series = series_fixture(%{tvdb_id: 99, monitor_strategy: :all})
    season = season_fixture(series)
    {:episode, %{series: series, episodes: [episode_fixture(season, %{episode_number: 1})]}}
  end

  defp target(:book_target), do: {:book_target, monitored_book_target()}

  defp searching_movie(imdb_id, attempts) do
    {:ok, movie} =
      seed_movie_state(movie_fixture(%{imdb_id: imdb_id}), %{
        status: :searching,
        search_attempts: attempts
      })

    movie
  end

  defp reserve(target, link \\ @link, origin \\ @origin)

  defp reserve({:movie, movie}, link, origin),
    do: reserve(:movie, movie.id, [], release(title(:movie), link, origin))

  defp reserve({:episode, %{episodes: [episode]}}, link, origin),
    do: reserve(:episode, episode.id, [episode.id], release(title(:episode), link, origin))

  defp reserve({:book_target, target}, link, origin),
    do: reserve(:book_target, target.id, [], book_release(link, origin))

  defp reserve(kind, target_id, episode_ids, release, attrs \\ %{}) do
    {:ok, intent} =
      %{
        kind: kind,
        target_id: target_id,
        episode_ids: episode_ids,
        protocol: :torrent,
        release: release
      }
      |> Map.merge(attrs)
      |> Download.reserve_intent()

    intent
  end

  defp book_release(link, origin) do
    Release.from_book(%EbookRelease{
      title: "Le Guin - The Dispossessed (EPUB)",
      download_url: link,
      download_url_origin: origin,
      protocol: :torrent,
      formats: [:epub],
      indexer_source: "prowlarr",
      indexer_id: 7
    })
  end

  defp release(title, link, origin) do
    %Release{
      title: title,
      download_url: link,
      download_url_origin: origin,
      protocol: :torrent,
      indexer_source: "prowlarr",
      indexer_id: 7
    }
  end

  defp title(:movie), do: "Inception.2010.1080p.WEB-DL-GRP"
  defp title(:episode), do: "Show.S01E01.1080p.WEB-DL-GRP"

  # Prowlarr answers every search with one release whose link is on the indexer's origin.
  defp stub_search(title) do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      Req.Test.json(conn, [
        %{
          "title" => title,
          "downloadUrl" => @link,
          "protocol" => "torrent",
          "size" => 2_000_000_000,
          "seeders" => 10,
          "indexerId" => 7
        }
      ])
    end)
  end

  # The search reads the mock source, which answers the TV search with one release on Prowlarr.
  defp mock_tv_search(title) do
    ConfigCase.put_env(:indexer_source, Cinder.Acquisition.IndexerMock)
    result = %{title: title, size: 2_000_000_000, download_url: @link, seeders: 10, indexer_id: 7}
    stub(Cinder.Acquisition.IndexerMock, :search_tv, fn 99, _title, 1 -> {:ok, [result]} end)

    stub(Cinder.Acquisition.IndexerMock, :search_tv_query, fn _query, _opts -> {:ok, [result]} end)
  end

  # The client holds no job, and its `add/2` reports its call and returns `answer` with no fetch.
  defp answering_client(answer) do
    test_pid = self()
    stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)
    stub(ClientMock, :status, fn _id -> {:ok, %{state: :downloading}} end)

    stub(ClientMock, :add, fn release, _opts ->
      send(test_pid, {:added, release.download_url})
      answer
    end)
  end

  defp poll_movies(search_retry_after) do
    on_exit(fn -> :persistent_term.erase({Poller, :last_run}) end)
    start_supervised!({Poller, interval: 60_000, search_retry_after: search_retry_after})
    assert :ok = Poller.poll()
  end

  defp poll_tv do
    on_exit(fn -> :persistent_term.erase({TvPoller, :last_run}) end)
    start_supervised!({TvPoller, interval: 60_000, search_retry_after: 0})
    assert :ok = TvPoller.poll()
  end

  defp monitored_book_target do
    id = Integer.to_string(System.unique_integer([:positive]))

    {:ok, profile} =
      Catalog.create_profile(%{
        name: "Ebooks #{id}",
        kind: :ebook,
        handling: :standard,
        library_path: "/tmp/cinder-books-#{id}"
      })

    {:ok, work} =
      Books.upsert_work(%{
        title: "The Dispossessed #{id}",
        identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
      })

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, :ebook, profile)
    target
  end
end
