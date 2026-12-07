defmodule Cinder.Download.WatchTest do
  @moduledoc """
  The download watch's one verdict per in-flight download per tick, for every kind at once: the
  movie, upgrade, TV and book pollers all reach the client through `Watch.check/2`, so the rules
  that used to be copied into each of them are pinned here. The pollers' own tests cover only
  what each verdict does to their kind.

  `async: false` because the stall-reaper rows switch `Cinder.Download.StallReaper` on through
  application env.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mox
  import Cinder.ConfigCase

  alias Cinder.Books.BookGrab
  alias Cinder.Catalog.{Grab, Movie}
  alias Cinder.Download.{StallReaper, Watch}

  setup :verify_on_exit!

  @updated_at ~U[2026-01-01 00:00:00Z]

  # A movie row unless the test names another; the row type picks the content check's kind.
  defp download(row \\ Movie, attrs \\ %{})

  defp download(%{} = attrs, %{}), do: download(Movie, attrs)

  defp download(row, attrs) do
    struct!(
      row,
      Map.merge(
        %{download_id: "dl-1", download_protocol: :torrent, updated_at: @updated_at},
        attrs
      )
    )
  end

  # Stands in for the kind's metrics writer: reports each write to the test and answers with the
  # progress clock the row would carry afterwards.
  defp track(progress_at \\ @updated_at) do
    test_pid = self()

    fn download, attrs ->
      send(test_pid, {:tracked, download.download_id, attrs})
      {:ok, %{download_progress_at: progress_at}}
    end
  end

  @usenet Cinder.Download.SabnzbdClientMock

  defp status(result, client \\ Cinder.Download.ClientMock),
    do: expect(client, :status, fn "dl-1" -> result end)

  defp files(names, client \\ Cinder.Download.ClientMock),
    do: expect(client, :files, fn "dl-1" -> {:ok, names} end)

  describe "a completed download" do
    # Only a walk timeout holds (#946). Waiting changes none of these answers.
    for reason <- [:enoent, :unsafe_source, :traversal_limit] do
      @reason reason

      test "is completed when its disk walk answers #{inspect(reason)}" do
        status({:ok, %{state: :completed, progress: 1.0, content_path: "/dl/Movie"}}, @usenet)
        files([], @usenet)
        stub(Cinder.Library.FilesystemMock, :dir?, fn "/dl/Movie" -> true end)
        stub(Cinder.Library.FilesystemMock, :find_files, fn "/dl/Movie" -> {:error, @reason} end)

        assert Watch.check(download(%{download_protocol: :usenet}), track()) ==
                 {:completed, "/dl/Movie"}

        refute_received {:tracked, _id, _attrs}
      end
    end
  end

  describe "a download still in flight" do
    # Zero speed and zero seeders: a dead swarm the reaper's short window is built for.
    @dead_swarm %{state: :downloading, progress: 0.25, speed: 0, eta: nil, seeders: 0}

    test "is not reaped when its progress could not be recorded" do
      stall_reaper(enabled: true, no_seeders_timeout: :timer.minutes(30))
      status({:ok, @dead_swarm})
      files([])

      rejected = fn _download, _attrs -> {:error, :stale_grab} end

      log = capture_log(fn -> assert Watch.check(download(), rejected) == :downloading end)
      assert log =~ "dl-1 progress not recorded: :stale_grab"
    end
  end

  describe "a client-wide pause" do
    @long_ago ~U[2020-01-01 00:00:00Z]

    setup do
      put_config(StallReaper, enabled: true, stall_timeout: 0, no_seeders_timeout: 0)
    end

    test "a paused report is never stalled, whatever the clock says, for every kind" do
      for row <- [Movie, Grab, BookGrab] do
        status({:ok, %{state: :downloading, progress: 0.0, speed: 0, client_paused: true}})
        files([])

        assert Watch.check(download(row, %{updated_at: @long_ago}), track(@long_ago)) ==
                 :downloading,
               inspect(row)

        assert_received {:tracked, "dl-1", %{client_paused: true}}
      end
    end

    test "a completed report with no path ends the pause too" do
      status({:ok, %{state: :completed, progress: 1.0, content_path: nil}})

      assert Watch.check(download(%{download_paused_at: @long_ago}), track()) ==
               {:failed, :no_content_path}

      assert_received {:tracked, "dl-1", %{client_paused: false}}
    end
  end

  describe "a download the client cannot answer for" do
    test "is unreachable when the client answers with a state outside the contract" do
      status({:ok, %{state: :queued, progress: 0.0}})

      assert Watch.check(download(), track()) ==
               {:unreachable, {:unexpected_status, %{state: :queued, progress: 0.0}}}

      assert_received {:tracked, "dl-1", %{download_speed: nil, download_eta: nil}}
    end
  end

  defp stall_reaper(opts) do
    saved = Application.get_env(:cinder, StallReaper)
    Application.put_env(:cinder, StallReaper, opts)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:cinder, StallReaper, saved),
        else: Application.delete_env(:cinder, StallReaper)
    end)
  end
end
