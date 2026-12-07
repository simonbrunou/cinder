defmodule Cinder.RepoWatchTest do
  # The `db watch:` lines of #1310. Each test attaches its own handler with an injected clock or
  # threshold and never sleeps for one. The clock reads the calling process's dictionary, and the
  # handler runs in the process that queries, so a test moves time for its own transaction alone.
  # `async: false`: a telemetry handler sees every process's queries, and two tests change the
  # VM's backtrace depth or the app env.
  use Cinder.DataCase, async: false

  import ExUnit.CaptureLog

  alias Cinder.Accounts.User
  alias Cinder.{ConfigCase, RepoWatch}
  alias Cinder.RepoWatch.{Stall, Thresholds}
  alias Exqlite.Sqlite3

  @now :repo_watch_test_now
  @secret "repo-watch-secret-param@example.com"

  defmodule ProbeRepo do
    use Ecto.Repo, otp_app: :cinder, adapter: Ecto.Adapters.SQLite3
  end

  # Attaches a handler on `Cinder.Repo` (or `opts[:event]`) whose clock is `at/1`. Queue lines
  # stay off unless a test lowers `:queue_ms`.
  defp watch(opts \\ []) do
    id = {__MODULE__, make_ref()}
    clock = fn -> Process.get(@now, 0) end
    :ok = RepoWatch.attach([handler_id: id, clock: clock, queue_ms: 60_000] ++ opts)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp at(ms), do: Process.put(@now, ms)

  defp watch_lines(log) do
    log |> String.split("\n") |> Enum.filter(&String.contains?(&1, RepoWatch.prefix()))
  end

  defp task_supervisor, do: start_supervised!(Task.Supervisor)

  defp test_fun(ctx), do: Exception.format_mfa(__MODULE__, ctx.test, 1)

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  describe "hold lines for transactions" do
    test "a transaction under the threshold logs nothing" do
      watch()

      log =
        capture_log(fn ->
          at(0)
          assert {:ok, _} = Repo.transaction(fn -> at(999) end)
        end)

      assert watch_lines(log) == []
    end

    test "a rolled-back transaction says it rolled back", ctx do
      watch()

      log =
        capture_log(fn ->
          at(0)

          assert {:error, :nope} =
                   Repo.transaction(fn ->
                     at(1_500)
                     Repo.rollback(:nope)
                   end)
        end)

      assert [line] = watch_lines(log)
      assert line =~ "db watch: hold 1500 ms, rolled back ("
      assert line =~ ~r/rollback \d+ ms\) by /
      assert line =~ test_fun(ctx)
    end

    # A statement inside a transaction is part of its hold: with the hold threshold at 0, a
    # statement that read as outside a transaction would log a line of its own.
    test "a slow statement inside a slow transaction logs only the transaction" do
      watch(hold_ms: 0)

      log =
        capture_log(fn ->
          at(0)
          assert {:ok, _} = Repo.transaction(fn -> Repo.all(User) end)
        end)

      assert [line] = watch_lines(log)
      assert line =~ "committed"
      refute line =~ ", statement "
    end

    test "a COMMIT or ROLLBACK that fails says so" do
      watch()
      config = %{hold_ms: 1_000, queue_ms: 60_000, clock: fn -> Process.get(@now, 0) end}
      metadata = %{repo: Repo, stacktrace: nil}

      log =
        capture_log(fn ->
          at(0)

          RepoWatch.handle_event(
            [],
            %{query_time: native(1)},
            Map.merge(metadata, %{query: "begin", result: {:ok, nil}}),
            config
          )

          at(1_500)

          RepoWatch.handle_event(
            [],
            %{query_time: native(1)},
            Map.merge(metadata, %{query: "commit", result: {:error, :busy}}),
            config
          )
        end)

      assert [line] = watch_lines(log)
      assert line =~ "hold 1500 ms, commit failed ("

      log =
        capture_log(fn ->
          at(0)

          RepoWatch.handle_event(
            [],
            %{query_time: native(1)},
            Map.merge(metadata, %{query: "begin", result: {:ok, nil}}),
            config
          )

          at(1_500)

          RepoWatch.handle_event(
            [],
            %{query_time: native(1)},
            Map.merge(metadata, %{query: "rollback", result: {:error, :closed}}),
            config
          )
        end)

      assert [line] = watch_lines(log)
      assert line =~ "hold 1500 ms, rollback failed ("
    end
  end

  describe "hold lines for statements outside a transaction" do
    test "a statement at or past the threshold logs one line with its keyword, table and opener",
         ctx do
      watch(hold_ms: 0)

      log = capture_log(fn -> Repo.all(from u in User, where: u.email == ^@secret) end)

      assert [line] = watch_lines(log)
      assert line =~ ~r/db watch: hold \d+ ms, statement SELECT on users by /
      assert line =~ test_fun(ctx)
      refute log =~ @secret
    end

    test "raw SQL logs its keyword and an unknown opener, never its parameters" do
      watch(hold_ms: 0)

      log = capture_log(fn -> Repo.query!("SELECT ? AS x", [@secret]) end)

      assert [line] = watch_lines(log)
      assert line =~ ~r/db watch: hold \d+ ms, statement SELECT by unknown in /
      refute log =~ @secret
      refute log =~ "AS x"
    end

    test "a statement under the threshold logs nothing" do
      watch(hold_ms: 60_000)

      log = capture_log(fn -> Repo.all(from u in User, where: u.email == ^@secret) end)

      assert watch_lines(log) == []
    end
  end

  describe "the process a line names" do
    test "a registered process by its name" do
      watch()

      log =
        capture_log(fn ->
          task =
            Task.Supervisor.async(task_supervisor(), fn ->
              Process.register(self(), :repo_watch_test_named)
              {:ok, _} = Repo.transaction(fn -> at(1_500) end)
            end)

          Task.await(task)
        end)

      assert [line] = watch_lines(log)
      assert line =~ ~r/ in :repo_watch_test_named #PID<[\d.]+>$/
    end

    test "an unregistered process by its initial call", ctx do
      watch()

      log =
        capture_log(fn ->
          task =
            Task.Supervisor.async(task_supervisor(), fn ->
              {:ok, _} = Repo.transaction(fn -> at(1_500) end)
            end)

          Task.await(task)
        end)

      assert [line] = watch_lines(log)
      assert line =~ ~r/ in anonymous fn\/0 in .+ #PID<[\d.]+>$/
      assert line =~ "in anonymous fn/0 in #{test_fun(ctx)}"
    end
  end

  describe "queue lines" do
    # The Sandbox's one connection cannot queue a checkout for a second without a sleep, so these
    # drive the handler with the measurements a checkout's first event carries.
    setup do
      config = %{hold_ms: 60_000, queue_ms: 1_000, clock: &RepoWatch.monotonic_ms/0}
      %{config: config, metadata: %{query: "SELECT 1", repo: Repo, result: {:ok, nil}}}
    end

    test "a checkout under the threshold, or an event with no queue time, logs nothing", ctx do
      log =
        capture_log(fn ->
          RepoWatch.handle_event([], %{queue_time: native(999)}, ctx.metadata, ctx.config)
          RepoWatch.handle_event([], %{query_time: native(1)}, ctx.metadata, ctx.config)
          RepoWatch.handle_event([], %{}, ctx.metadata, %{ctx.config | queue_ms: 0})
        end)

      assert watch_lines(log) == []
    end

    # Ecto always names the query; an event that names none still logs its queue.
    test "an event with no query text logs its queue with ? for the keyword", ctx do
      metadata = Map.delete(ctx.metadata, :query)

      log =
        capture_log(fn ->
          RepoWatch.handle_event([], %{queue_time: native(1_500)}, metadata, ctx.config)
        end)

      assert [line] = watch_lines(log)
      assert line =~ "db watch: queue 1500 ms, then ? 0 ms, by unknown in "
    end
  end

  describe "a real connection, outside the Sandbox" do
    setup do
      database =
        Path.join(System.tmp_dir!(), "cinder-repo-watch-#{System.unique_integer([:positive])}.db")

      on_exit(fn -> Enum.each(["", "-wal", "-shm"], &File.rm(database <> &1)) end)

      :ok =
        Cinder.MigrationRepoHelpers.start_repo!(ProbeRepo,
          database: database,
          telemetry_prefix: [:cinder, :repo_watch_test],
          journal_mode: :wal,
          default_transaction_mode: :immediate,
          busy_timeout: 50,
          stacktrace: true
        )

      %{database: database}
    end

    test "a BEGIN IMMEDIATE transaction logs its hold, commit and opener", ctx do
      watch(event: [:cinder, :repo_watch_test, :query])

      log =
        capture_log(fn ->
          at(0)

          assert {:ok, _} =
                   ProbeRepo.transaction(fn ->
                     ProbeRepo.query!("CREATE TABLE t (x)")
                     at(1_500)
                   end)
        end)

      assert [line] = watch_lines(log)
      assert line =~ "db watch: hold 1500 ms, committed"
      assert line =~ test_fun(ctx)
      refute line =~ "ProbeRepo"
    end

    # With the hold threshold at 0, a failed BEGIN read as a statement or a hold would log.
    # The commit sent afterwards would close a transaction the failed BEGIN had opened, had it
    # opened one.
    test "a BEGIN refused the lock is a waiter, logs no hold and opens no transaction", ctx do
      event = [:cinder, :repo_watch_test, :query]
      watch(event: event, hold_ms: 0)
      release = hold_write_lock(ctx.database)

      log =
        capture_log(fn ->
          at(0)

          assert_raise Exqlite.Error, ~r/database is locked/, fn ->
            ProbeRepo.transaction(fn -> :never end)
          end

          at(1_500)
          commit = %{query: "commit", repo: ProbeRepo, result: {:ok, nil}, stacktrace: nil}
          :telemetry.execute(event, %{query_time: 0}, commit)
        end)

      release.()
      assert watch_lines(log) == []
    end
  end

  describe "stall lines" do
    setup do
      now = :atomics.new(1, signed: true)
      test = self()

      opts = [
        name: nil,
        clock: fn -> :atomics.get(now, 1) end,
        schedule: fn delay -> send(test, {:scheduled, delay}) end
      ]

      %{now: now, opts: opts}
    end

    defp tick(pid) do
      send(pid, :tick)
      :sys.get_state(pid)
    end

    # The one test that waits on the real timer: the ticker must tick every second.
    test "with no injected scheduler, the ticker gets a tick about a second after it starts" do
      start = System.monotonic_time(:millisecond)
      pid = start_supervised!({Stall, name: nil, threshold_ms: 60_000})
      :erlang.trace(pid, true, [:receive])
      on_exit(fn -> if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive]) end)

      assert_receive {:trace, ^pid, :receive, :tick}, 10_000
      assert System.monotonic_time(:millisecond) - start >= 900
    end

    test "an on-time tick, or one late by less than the threshold, logs nothing", ctx do
      pid = start_supervised!({Stall, ctx.opts})

      log =
        capture_log(fn ->
          :atomics.put(ctx.now, 1, 1_000)
          tick(pid)
          :atomics.put(ctx.now, 1, 2_999)
          tick(pid)
        end)

      assert watch_lines(log) == []
    end
  end

  describe "thresholds" do
    test "app config overrides each threshold, and the handler and the ticker read it" do
      ConfigCase.put_env(RepoWatch, hold_ms: 200, queue_ms: 300, stall_ms: 400)
      assert RepoWatch.thresholds() == %Thresholds{hold: 200, queue: 300, stall: 400}

      id = {__MODULE__, make_ref()}
      :ok = RepoWatch.attach(handler_id: id, clock: fn -> Process.get(@now, 0) end)
      on_exit(fn -> :telemetry.detach(id) end)
      [%{config: config}] = Enum.filter(:telemetry.list_handlers([]), &(&1.id == id))
      assert %RepoWatch{hold_ms: 200, queue_ms: 300} = config

      log =
        capture_log(fn ->
          at(0)
          assert {:ok, _} = Repo.transaction(fn -> at(199) end)
          at(0)
          assert {:ok, _} = Repo.transaction(fn -> at(200) end)
        end)

      assert [line] = watch_lines(log)
      assert line =~ "hold 200 ms"

      now = :atomics.new(1, signed: true)
      opts = [name: nil, clock: fn -> :atomics.get(now, 1) end, schedule: fn _ -> :ok end]
      pid = start_supervised!({Stall, opts})
      :atomics.put(now, 1, 1_399)
      quiet = capture_log(fn -> tick(pid) end)
      :atomics.put(now, 1, 2_799)
      loud = capture_log(fn -> tick(pid) end)

      assert watch_lines(quiet) == []
      assert [stall] = watch_lines(loud)
      assert stall =~ "tick 400 ms late"
    end
  end

  describe "the application" do
    test "the watch starts with the application, before the Repo, when :start_repo_watch is on" do
      ConfigCase.put_env(:start_repo_watch, true)
      assert Cinder.Application.repo_watch_children() == [RepoWatch, Stall]

      children = Cinder.Application.children()
      index = &Enum.find_index(children, fn child -> child == &1 end)
      assert index.(RepoWatch) < index.(Stall)
      assert index.(Stall) < index.(Cinder.Repo)
    end

    test "the RepoWatch child attaches the handler and starts no process" do
      on_exit(fn -> :telemetry.detach(RepoWatch) end)

      assert :ignore = RepoWatch.start_link([])

      assert [%{function: function}] =
               Enum.filter(
                 :telemetry.list_handlers([:cinder, :repo, :query]),
                 &(&1.id == RepoWatch)
               )

      assert function == (&RepoWatch.handle_event/4)
    end
  end

  test "the handler survives an event it cannot read and logs one error line" do
    id = {__MODULE__, make_ref()}
    :ok = RepoWatch.attach(handler_id: id, event: [:cinder, :repo_watch_test, :bad])
    on_exit(fn -> :telemetry.detach(id) end)

    log =
      capture_log(fn ->
        :telemetry.execute([:cinder, :repo_watch_test, :bad], %{query_time: 1}, %{
          query: "SELECT 1"
        })

        :telemetry.execute([:cinder, :repo_watch_test, :bad], %{query_time: 1}, %{
          query: "SELECT 1"
        })
      end)

    assert [first, second] = watch_lines(log)

    quiet =
      capture_log(fn ->
        :telemetry.execute([:cinder, :repo_watch_test, :bad], %{query_time: 1}, %{repo: Repo})
      end)

    assert watch_lines(quiet) == []
    assert first =~ "db watch: handler failed with error KeyError"
    assert second =~ "handler failed"
    assert Enum.any?(:telemetry.list_handlers([:cinder, :repo_watch_test, :bad]), &(&1.id == id))
  end

  # Takes SQLite's write lock on `database` from a raw handle in a process of its own and holds it
  # until the returned function is called.
  defp hold_write_lock(database) do
    test = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           {:ok, conn} = Sqlite3.open(database)
           :ok = Sqlite3.execute(conn, "BEGIN IMMEDIATE")
           send(test, {:locked, self()})

           receive do
             :release -> :ok
           end

           :ok = Sqlite3.execute(conn, "ROLLBACK")
           :ok = Sqlite3.close(conn)
         end},
        id: make_ref()
      )

    assert_receive {:locked, ^holder}
    fn -> send(holder, :release) end
  end
end
