defmodule Cinder.Indexers.Definitions.UpdaterTest do
  # The worker's runs reach the source mock and the sandbox from its own task, so the mock is
  # global and the module is not async. Every definition is written for Cinder
  # (`Cinder.DefinitionFixtures`), and the load verdicts come from its `check/1`.
  use Cinder.DataCase, async: false

  import Cinder.DefinitionFixtures
  import ExUnit.CaptureLog
  import Mox

  alias Cinder.Indexers.Definitions
  alias Cinder.Indexers.Definitions.{Archive, Loader, LoadResult, SourceMock}
  alias Cinder.Indexers.Definitions.{Updater, UpdateRun}
  alias Cinder.Test.DefinitionsZip

  # Failed and refused runs log warnings; keep them out of the suite's output.
  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    :persistent_term.erase({Updater, :status})
    on_exit(fn -> :persistent_term.erase({Updater, :status}) end)
    :ok = Updater.subscribe()
    :ok
  end

  @commit_a String.duplicate("a", 40)
  @commit_b String.duplicate("b", 40)
  @t0 ~U[2026-11-20 08:00:00Z]

  defp fillers, do: for(i <- 1..100, do: {"filler-#{i}.yml", definition("filler-#{i}")})

  defp zip(commit, files) do
    DefinitionsZip.codeload(commit, [
      {"VERSIONS", "MIN_VERSION=11\nMAX_VERSION=12\n"}
      | for({name, bytes} <- files, do: {"definitions/v11/" <> name, bytes})
    ])
  end

  # Upstream's master names `commit`, whose zip holds the fillers and `files`. Each source call
  # is reported to the test.
  defp upstream(commit, files \\ [{"tracker.yml", definition()}]) do
    test_pid = self()
    zip = zip(commit, fillers() ++ files)

    stub(SourceMock, :master_commit, fn ->
      send(test_pid, :master_commit)
      {:ok, commit}
    end)

    stub(SourceMock, :download, fn ^commit ->
      send(test_pid, {:download, commit})
      {:ok, zip}
    end)
  end

  # Every master_commit call fails with `tag`, reported to the test.
  defp upstream_fails(tag) do
    test_pid = self()

    stub(SourceMock, :master_commit, fn ->
      send(test_pid, :master_commit)
      {:error, tag}
    end)
  end

  # A clock the test moves.
  defp clock!(at) do
    {:ok, clock} = Agent.start_link(fn -> at end)
    clock
  end

  # Starts the worker with the test's check and clock. Each timer it arms reaches the test as
  # `{:armed, delay_ms, message}`, and the test fires it by sending the message.
  defp start_updater(opts \\ []) do
    test_pid = self()
    clock = Keyword.get(opts, :clock, clock!(@t0))

    start_supervised!(
      {Updater,
       [
         check: Keyword.get(opts, :check, &check/1),
         clock: fn -> Agent.get(clock, & &1) end,
         schedule:
           Keyword.get(opts, :schedule, fn delay, message ->
             send(test_pid, {:armed, delay, message})
             make_ref()
           end)
       ]}
    )
  end

  defp await_run do
    assert_receive {:definitions_update, outcome}, 10_000
    outcome
  end

  defp armed do
    assert_receive {:armed, delay, message}, 10_000
    {delay, message}
  end

  defp run_row, do: Repo.get!(UpdateRun, UpdateRun.id())

  describe "a run" do
    test "an unchanged commit is a success that downloads nothing" do
      mirror_at(@commit_a)
      test_pid = self()

      expect(SourceMock, :master_commit, fn ->
        send(test_pid, :master_commit)
        {:ok, @commit_a}
      end)

      expect(SourceMock, :download, 0, fn _commit -> {:ok, ""} end)
      start_updater()

      assert await_run() == :unchanged
      assert {86_400_000, _message} = armed()
      assert_received :master_commit
      assert %UpdateRun{outcome: :unchanged, commit: @commit_a, last_success_at: @t0} = run_row()
    end

    test "a run after a refusal asks with the loaded commit and downloads again" do
      upstream(@commit_a, [])
      start_updater()
      assert await_run() == :applied
      {_delay, message} = armed()

      small = for i <- 1..80, do: {"filler-#{i}.yml", definition("filler-#{i}")}
      zip = zip(@commit_b, small)
      test_pid = self()
      stub(SourceMock, :master_commit, fn -> {:ok, @commit_b} end)

      stub(SourceMock, :download, fn @commit_b ->
        send(test_pid, :download)
        {:ok, zip}
      end)

      send(Updater, message)
      assert await_run() == :shrank
      assert_received :download
      {_delay, message} = armed()

      send(Updater, message)
      assert await_run() == :shrank
      assert_received :download
    end
  end

  # Moves the stored load results of `bytes` to an older loader revision.
  defp age_result(bytes) do
    %{revision: revision} = Loader.fingerprint()
    sha = blob_sha(bytes)

    {1, _} =
      Repo.update_all(from(r in LoadResult, where: r.blob_sha == ^sha),
        set: [revision: revision - 1]
      )
  end

  describe "the boot re-check" do
    test "a load check that exits at boot still lets the boot run fetch" do
      mirror!(definition())
      age_result(definition())
      upstream_fails(:timeout)

      log =
        capture_log(fn ->
          start_updater(check: fn _bytes -> exit(:boom) end)
          assert await_run() == {:failed, :timeout}
        end)

      assert_received :master_commit
      assert log =~ "indexer definition load check raised on blob"
      assert log =~ ": exit"
      refute log =~ "https"
    end
  end

  describe "the schedule" do
    test "a run that cannot read whether a set is loaded waits 1 minute" do
      mirror_at(@commit_a)
      Repo.query!("ALTER TABLE indexer_definition_set RENAME TO indexer_definition_set_gone")

      capture_log(fn ->
        start_updater()
        assert await_run() == {:failed, :crashed}
      end)

      assert {60_000, _message} = armed()
    end
  end

  describe "update_now/1" do
    test "during a run, joins it with no second source call" do
      upstream(@commit_a)
      start_updater()
      assert await_run() == :applied
      {_delay, _message} = armed()

      test_pid = self()

      stub(SourceMock, :master_commit, fn ->
        send(test_pid, {:master_commit, self()})

        receive do
          :release -> {:ok, @commit_a}
        end
      end)

      refute Updater.running?()
      assert Updater.update_now() == {:ok, :started}
      assert_receive {:master_commit, run}, 10_000
      assert Updater.running?()
      assert Updater.update_now() == {:ok, :joined}
      send(run, :release)

      assert await_run() == :unchanged
      refute Updater.running?()
      assert {86_400_000, _message} = armed()
      refute_received {:master_commit, _pid}
      refute_received {:definitions_update, _outcome}
    end

    test "while idle, drops the armed run, so the schedule counts from this run's end" do
      upstream(@commit_a)
      start_updater()
      assert await_run() == :applied
      {_delay, stale} = armed()

      assert Updater.update_now() == {:ok, :started}
      assert await_run() == :unchanged
      assert {86_400_000, _message} = armed()
      assert_received :master_commit
      assert_received :master_commit

      # The timer armed before Update now fires: no run starts.
      send(Updater, stale)
      :sys.get_state(Updater)
      refute_received :master_commit
      assert %{run: nil} = :sys.get_state(Updater)
    end
  end

  describe "crashes" do
    for kind <- [:throw, :exit] do
      test "a run that #{kind}s is logged by its kind, recorded, and the next run is armed" do
        stub(SourceMock, :master_commit, fn ->
          :erlang.raise(unquote(kind), "https://github.com/x?token=secret", [])
        end)

        log =
          capture_log(fn ->
            pid = start_updater()
            assert await_run() == {:failed, :crashed}
            assert Process.whereis(Updater) == pid
          end)

        assert {60_000, _message} = armed()
        assert :erlang.binary_to_term(run_row().error) == :crashed
        assert log =~ "indexer definitions update run crashed: #{unquote(kind)} in"
        refute log =~ "terminating"
        refute log =~ "http"
        refute log =~ "token"
      end
    end

    test "an apply its audit row refuses is recorded as crashed and changes no set" do
      mirror!(definition())
      _public = cardigann!(definition())
      before = Definitions.loaded()

      Repo.query!("""
      CREATE TEMP TRIGGER fail_audit BEFORE INSERT ON admin_audit
      BEGIN SELECT RAISE(ABORT, 'audit refused'); END
      """)

      # The new copy moves the public indexer's base URL, which writes an audit row.
      upstream(@commit_b, [
        {"tracker.yml",
         definition("tracker", %{"links" => ["https://www2.invalid/"], "legacylinks" => [link()]})}
      ])

      start_updater()

      assert await_run() == {:failed, :crashed}
      assert Definitions.loaded() == before
      assert :erlang.binary_to_term(run_row().error) == :crashed
    end

    test "a run task that is killed is recorded as crashed and the next run is armed" do
      test_pid = self()

      stub(SourceMock, :master_commit, fn ->
        send(test_pid, {:master_commit, self()})
        Process.sleep(:infinity)
      end)

      log =
        capture_log(fn ->
          start_updater()
          assert_receive {:master_commit, run}, 10_000
          Process.exit(run, :kill)
          assert await_run() == {:failed, :crashed}
        end)

      assert {60_000, _message} = armed()
      assert :erlang.binary_to_term(run_row().error) == :crashed
      assert log =~ "indexer definitions update run crashed: exit"
    end
  end

  # A set applied at `commit`, as a run would have left it.
  defp mirror_at(commit) do
    {:ok, set} = Archive.read(zip(commit, fillers() ++ []), commit)
    assert {:ok, {:loaded, _}} = Definitions.apply_set(set, check: &check/1)
  end
end
