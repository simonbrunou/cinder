defmodule Cinder.Subtitles.Sync.WorkerTest do
  use ExUnit.Case, async: false

  import Cinder.PollerHelpers, only: [poll_until: 2]
  import Cinder.SyncWorkerHelpers, only: [cast_units: 2]

  alias Cinder.Subtitles.Sync.Worker

  # The explicit-scan hold the worker is started with in the tests that exercise its expiry.
  @hold_ms 50

  setup do
    :persistent_term.erase({Worker, :status})
    on_exit(fn -> :persistent_term.erase({Worker, :status}) end)
  end

  test "initial scan re-derives pending work instead of relying on an in-memory queue" do
    owner = self()

    scan = fn :library ->
      send(owner, :scanned)
      [%{video_path: "/library/recovered.mkv", label: "Recovered"}]
    end

    analyze = fn video ->
      send(owner, {:recovered, video})
      []
    end

    start_supervised!({Worker, scan: scan, analyze: analyze, interval: :timer.hours(1)})
    assert_receive :scanned
    assert_receive {:recovered, "/library/recovered.mkv"}
  end

  test "scan exceptions are recorded as failures without crashing the worker" do
    scan = fn :library -> raise "catalog unavailable" end

    worker =
      start_supervised!({Worker, initial_scan: false, scan: scan, interval: :timer.hours(1)})

    assert :ok = Worker.enqueue_library(worker)

    poll_until(fn -> Worker.status().counts.failed == 1 end, timeout: 10_000)
    assert Process.alive?(worker)
    assert [%{status: :failed, reason: reason} | _] = Worker.status().recent
    assert inspect(reason) =~ "catalog unavailable"
  end

  test "malformed enqueued units are dropped without wedging the queue" do
    owner = self()
    worker = start_blocking_worker(owner)

    assert :ok = cast_units([%{video_path: "/library/a.mkv", label: "A"}], worker)
    assert_receive {:started, "/library/a.mkv", first}

    assert :ok = cast_units([:invalid, %{label: "missing path"}], worker)

    assert Process.alive?(worker)

    assert %{state: :running, queued: 0, current: %{video_path: "/library/a.mkv"}} =
             Worker.status()

    # The queue still drains afterwards rather than being left wedged behind the junk.
    assert :ok = cast_units([%{video_path: "/library/b.mkv", label: "B"}], worker)
    send(first, :release)
    assert_receive {:started, "/library/b.mkv", second}
    send(second, :release)
  end

  test "a non-list enqueue payload is tolerated" do
    owner = self()
    worker = start_blocking_worker(owner)

    assert :ok = cast_units([%{video_path: "/library/a.mkv", label: "A"}], worker)
    assert_receive {:started, "/library/a.mkv", first}

    assert :ok = cast_units(:not_a_list, worker)
    assert :ok = cast_units([], worker)

    assert Process.alive?(worker)
    assert Worker.status().queued == 0

    send(first, :release)
  end

  test "a hung explicit scan cannot park background work forever" do
    owner = self()

    scan = fn {:series, 5} ->
      send(owner, :scan_started)
      Process.sleep(:infinity)
    end

    analyze = fn video ->
      send(owner, {:started, video, self(), System.monotonic_time(:millisecond)})
      [%{status: :aligned, label: video}]
    end

    worker =
      start_supervised!(
        {Worker,
         initial_scan: false,
         interval: :timer.hours(1),
         scan: scan,
         analyze: analyze,
         explicit_scan_hold: @hold_ms}
      )

    # This scan never returns and never raises, so only the bounded hold can release the queue.
    requested_at = System.monotonic_time(:millisecond)
    assert :ok = Worker.enqueue_series(5, worker)
    assert_receive :scan_started

    assert :ok = cast_units([%{video_path: "/library/bg.mkv", label: "BG"}], worker)

    assert_receive {:started, "/library/bg.mkv", _, started_at}
    assert_held_since(started_at, requested_at)
  end

  test "a library request racing an expired hold preserves the queue wake-up" do
    owner = self()

    scan = fn
      {:series, 5} ->
        send(owner, :explicit_scan_started)
        Process.sleep(:infinity)

      :library ->
        []
    end

    analyze = fn video ->
      send(owner, {:started, video, self()})
      [%{status: :aligned, label: video}]
    end

    worker =
      start_supervised!(
        {Worker,
         initial_scan: false,
         interval: :timer.hours(1),
         scan: scan,
         analyze: analyze,
         explicit_scan_hold: 500}
      )

    assert :ok = Worker.enqueue_series(5, worker)
    assert_receive :explicit_scan_started

    assert :ok = cast_units([%{video_path: "/library/bg.mkv", label: "BG"}], worker)
    # cast_units/2 returns once the worker handled the cast and published, so this is the held
    # state itself rather than a window in which the unit might not have started yet.
    assert %{state: :idle, queued: 1} = Worker.status()

    # Freeze the GenServer before expiry, queue the library cast first, then let the hold timer
    # arrive. On resume the cast observes an expired deadline whose release message is already
    # next in the mailbox — the precise ordering that used to clear and lose the only wake-up.
    assert :ok = :sys.suspend(worker)
    assert :ok = Worker.enqueue_library(worker)
    Process.sleep(550)
    assert :ok = :sys.resume(worker)

    assert_receive {:started, "/library/bg.mkv", _}
  end

  test "a crashed explicit scan releases background work that was waiting for it" do
    owner = self()

    # Exiting rather than raising: run_scan/2 rescues raises, so only a process exit reaches the
    # scan-task :DOWN handler. That handler must restart the queue too.
    scan = fn {:series, 5} ->
      send(owner, {:scan_started, self()})

      receive do
        :release_scan -> Process.exit(self(), :kill)
      end
    end

    analyze = fn video ->
      send(owner, {:started, video, self()})
      [%{status: :aligned, label: video}]
    end

    worker =
      start_supervised!(
        {Worker, initial_scan: false, interval: :timer.hours(1), scan: scan, analyze: analyze}
      )

    assert :ok = Worker.enqueue_series(5, worker)
    assert_receive {:scan_started, scanner}

    assert :ok = cast_units([%{video_path: "/library/bg.mkv", label: "BG"}], worker)
    refute_receive {:started, "/library/bg.mkv", _}, 50

    send(scanner, :release_scan)
    assert_receive {:started, "/library/bg.mkv", _}
    assert Process.alive?(worker)
  end

  test "a result without :status is dropped instead of crashing the worker (issue #374)" do
    owner = self()

    analyze = fn video ->
      send(owner, {:started, video, self()})

      receive do
        :release -> [%{label: video}, %{status: :review, label: video, reason: "misaligned"}]
      end
    end

    worker =
      start_supervised!(
        {Worker, initial_scan: false, interval: :timer.hours(1), analyze: analyze}
      )

    Worker.subscribe()

    assert :ok = cast_units([%{video_path: "/library/a.mkv", label: "A"}], worker)
    assert_receive {:started, "/library/a.mkv", task}
    send(task, :release)

    assert_receive {:subtitle_sync_status, %{state: :idle, recent: [_ | _]} = snapshot}
    assert Process.alive?(worker)

    # The status-less map is dropped at the boundary, so the genuine :review result is the only
    # thing counted and the only thing kept.
    assert Worker.status().counts == %{aligned: 0, corrected: 0, review: 1, failed: 0}
    assert [%{status: :review, label: "/library/a.mkv"}] = snapshot.recent
    assert [%{status: :review, label: "/library/a.mkv"}] = snapshot.review_items
    assert_counts_match_recent(snapshot)
  end

  # The LiveView derives its cursor into `recent` from the counts sum, so the two must never drift.
  defp assert_counts_match_recent(snapshot),
    do: assert(Enum.sum(Map.values(snapshot.counts)) == length(snapshot.recent))

  defp start_blocking_worker(owner) do
    analyze = fn video ->
      send(owner, {:started, video, self()})

      receive do
        :release -> [%{status: :aligned, label: video}]
      end
    end

    start_supervised!({Worker, initial_scan: false, interval: :timer.hours(1), analyze: analyze})
  end

  # Background work is held by a wall-clock deadline armed when the worker handles the explicit
  # request. A short refute_receive window races that deadline whenever the runner stalls the test
  # process past it (#683). Instead the analyzer stamps the moment the unit actually starts and
  # this checks that stamp is at least the hold after the request: the worker never starts held
  # work before its deadline, so a stalled test process cannot fail it, while a worker that skips
  # the hold stamps a start within a millisecond of the request and does.
  defp assert_held_since(started_at, requested_at) do
    elapsed = started_at - requested_at

    assert elapsed >= @hold_ms,
           "background work started #{elapsed}ms after the explicit request, inside the " <>
             "#{@hold_ms}ms hold"
  end
end
