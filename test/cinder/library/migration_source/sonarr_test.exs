defmodule Cinder.Library.MigrationSource.SonarrTest do
  use ExUnit.Case, async: false

  alias Cinder.Library.MigrationSource.Sonarr

  setup do
    original = Application.get_env(:cinder, Sonarr)
    on_exit(fn -> Application.put_env(:cinder, Sonarr, original) end)
    :ok
  end

  # The request task that finds no stub logs its crash.
  @tag :capture_log
  test "snapshot/0 keeps a series whose fetch finds no stub as a diagnostic in a live caller" do
    # One expectation answers the series list; the episode fetch then finds no stub and the
    # plug lookup raises in the request task.
    Req.Test.expect(Cinder.SonarrStub, fn conn ->
      assert conn.request_path == "/api/v3/series"
      Req.Test.json(conn, [%{"id" => 11, "tvdbId" => 100, "title" => "Show"}])
    end)

    # `Task.await/1` returns only when the linked caller lived to send its result.
    task = Task.async(fn -> Sonarr.snapshot() end)
    result = Task.await(task)

    assert {:ok,
            %{
              series: [],
              episodes: [],
              files: [],
              diagnostics: [
                %{
                  kind: :series,
                  provider_id: 11,
                  reason:
                    {:series_snapshot_failed, {%RuntimeError{message: message}, _stacktrace}}
                }
              ]
            }} = result

    assert message == "no mock or stub for Cinder.SonarrStub"
  end

  @tag :capture_log
  test "snapshot/0 with no stub owner anywhere returns an error and its caller exits normally" do
    stub_one_series()
    test_pid = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           # This task's `$callers` reach the test process, which owns the stub. Without them, no
           # process in its chain owns one.
           Process.delete(:"$callers")

           # Wait for the monitor, so the exit reason is never `:noproc`.
           receive do
             :go -> send(test_pid, {:snapshot, Sonarr.snapshot()})
           end
         end},
        id: make_ref()
      )

    ref = Process.monitor(pid)
    send(pid, :go)

    # The series-list request fails in the plug lookup, before the per-series stream starts.
    assert_receive {:snapshot, {:error, {%RuntimeError{message: message}, _stacktrace}}}, 5_000
    assert message =~ "cannot find mock/stub Cinder.SonarrStub"
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp stub_one_series do
    Req.Test.stub(Cinder.SonarrStub, fn conn ->
      case conn.request_path do
        "/api/v3/series" ->
          Req.Test.json(conn, [%{"id" => 11, "tvdbId" => 100, "path" => "/tv/Show"}])

        "/api/v3/episode" ->
          Req.Test.json(conn, [
            %{
              "id" => 21,
              "seriesId" => 11,
              "tvdbId" => 1001,
              "seasonNumber" => 1,
              "episodeNumber" => 1,
              "episodeFileId" => 601,
              "episodeFile" => %{
                "id" => 601,
                "relativePath" => "Show.S01E01.mkv",
                "size" => 3_000
              }
            }
          ])
      end
    end)
  end
end
