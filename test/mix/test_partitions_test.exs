defmodule Cinder.TestPartitionsTest do
  # The runner a bare `mix test` hands the suite to after its gates (#1473). Every `run/4` test
  # passes a `:start` stub, so no test here starts a suite inside the suite.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Cinder.Test.ChildVM
  alias Cinder.TestPartitions
  alias Cinder.TestPartitions.HostLock
  alias Cinder.TestPartitions.Partition

  # The `-pa` folder of each child VM. Under `mix test --cover`, `:code.which/1` answers
  # `:cover_compiled` for a Cinder module, which `Path.dirname/1` refuses (#2195).
  @ebin Path.join(List.to_string(:code.lib_dir(:cinder)), "ebin")

  describe "plan/2" do
    test "a bare run splits into 4 partitions when CINDER_TEST_PARTITIONS is unset" do
      assert TestPartitions.plan([], nil) == {:partitions, 4}
    end

    test "CINDER_TEST_PARTITIONS sets the count" do
      assert TestPartitions.plan([], "3") == {:partitions, 3}
    end

    test "CINDER_TEST_PARTITIONS=1 runs one process" do
      assert TestPartitions.plan([], "1") == :one_process
    end

    test "a path argument runs one process" do
      for args <- [["test/mix"], ["test/mix/lost_tests_test.exs:9"], ["--seed", "0", "test/mix"]] do
        assert TestPartitions.plan(args, nil) == :one_process, inspect(args)
      end
    end

    test "each pass-through switch keeps the partitions" do
      for args <- [
            ["--warnings-as-errors"],
            ["--all-warnings"],
            ["--seed", "0"],
            ["--exclude", "slow", "--include", "slow"],
            ["--trace"],
            ["--timeout", "1000"],
            ["--max-cases", "2"],
            ["--color"],
            ["--no-color"],
            ["--slowest", "5"],
            ["--slowest-modules", "5"],
            ["--dry-run"],
            ["--raise"]
          ] do
        assert TestPartitions.plan(args, nil) == {:partitions, 4}, inspect(args)
      end
    end

    test "a switch that cannot work across partitions runs one process" do
      for args <- [
            ["--failed"],
            ["--stale"],
            ["--partitions", "2"],
            ["--cover"],
            ["--export-coverage", "x"],
            ["--max-failures", "1"],
            ["--listen-on-stdin"],
            ["--breakpoints"],
            ["-b"],
            ["--repeat-until-failure", "3"],
            ["--force"],
            ["--formatter", "ExUnit.CLIFormatter"],
            ["--exit-status", "0"],
            # Mix fails a partition these leave with no test (`no test was executed`).
            ["--only", "gettext_extract"],
            ["--name-pattern", "mix"],
            ["-n", "mix"],
            ["--no-start"],
            ["--warnings-as-errors", "--failed"]
          ] do
        assert TestPartitions.plan(args, nil) == :one_process, inspect(args)
      end
    end

    test "a switch Mix does not know, or a switch value that does not parse, runs one process" do
      for args <- [["--frobnicate"], ["--seed", "zero"], ["--max-cases"]] do
        assert TestPartitions.plan(args, nil) == :one_process, inspect(args)
      end
    end

    test "a CINDER_TEST_PARTITIONS that is not a positive integer stops the run" do
      for value <- ["0", "-2", "four", "4x", ""] do
        message =
          "mix test: CINDER_TEST_PARTITIONS must be a positive integer, got: #{inspect(value)}"

        assert_raise Mix.Error, message, fn -> TestPartitions.plan([], value) end
        assert_raise Mix.Error, message, fn -> TestPartitions.plan(["test/mix"], value) end
      end
    end
  end

  describe "run/4 in one process" do
    @tag :tmp_dir
    test "calls the alias's own ExUnit step with the arguments as given", ctx do
      for {args, count} <- [{["test/mix"], nil}, {[], "1"}, {["--failed"], "4"}] do
        assert TestPartitions.run(args, count, &{:ran, &1},
                 lock: lock(ctx),
                 start: &unexpected_start/3
               ) == {:ran, args}
      end
    end
  end

  describe "run/4 in partitions" do
    @describetag :tmp_dir

    test "starts each partition once, with its number, the count and the arguments", ctx do
      build = build!(ctx.tmp_dir)
      me = self()

      output =
        capture_io(fn ->
          assert :ok =
                   TestPartitions.run(["--seed", "0"], "3", &unexpected_one_process/1,
                     build: build,
                     lock: lock(ctx),
                     start: fn partition, total, args ->
                       send(me, {:started, partition.n, total, args, partition.build})
                       File.write!(partition.log, "Result: #{partition.n} passed\n")
                       0
                     end
                   )
        end)

      partitions = Path.join([ctx.tmp_dir, "_build", "test-partitions"])

      # The fences first, alone, as one partition in partition 1's build folder.
      assert_received {:started, 1, 1, args, fences_build}
      assert args == ["--seed", "0", "test/code_health_test.exs", "test/code_health"]
      assert fences_build == Path.join(partitions, "1")

      started =
        for _ <- 1..3 do
          assert_receive {:started, n, 3, ["--seed", "0"], dir}
          {n, dir}
        end

      refute_received {:started, _, _, _, _}
      assert started |> Enum.map(&elem(&1, 0)) |> Enum.sort() == [1, 2, 3]

      for {n, dir} <- started do
        assert dir == Path.join(partitions, "#{n}")
      end

      assert output =~ "mix test: partition 1 of 3: exit 0, Result: 1 passed\n"
      assert output =~ "mix test: partition 2 of 3: exit 0, Result: 2 passed\n"
      assert output =~ "mix test: partition 3 of 3: exit 0, Result: 3 passed\n"

      assert output
             |> String.trim_trailing()
             |> String.ends_with?("mix test: 3 of 3 partitions passed")
    end

    test "starts every partition at once", ctx do
      build = build!(ctx.tmp_dir)
      room = start_supervised!({Agent, fn -> [] end})

      # Each partition waits until all of them have started: run one at a time, the first waits
      # out the 2 s and fails.
      start = fn partition, total, _args ->
        File.write!(partition.log, "Result: 1 passed\n")
        me = self()
        started = Agent.get_and_update(room, &{[me | &1], [me | &1]})
        if length(started) == total, do: Enum.each(started, &send(&1, :all_started))

        receive do
          :all_started -> 0
        after
          2_000 -> 1
        end
      end

      capture_io(fn ->
        assert :ok =
                 TestPartitions.run([], "3", &unexpected_one_process/1,
                   build: build,
                   lock: lock(ctx),
                   start: passing_fences(start)
                 )
      end)
    end

    test "gives each partition a fresh copy of the build folder", ctx do
      build = build!(ctx.tmp_dir)
      stale = Path.join([ctx.tmp_dir, "_build", "test-partitions", "2", "stale.beam"])
      File.mkdir_p!(Path.dirname(stale))
      File.write!(stale, "old")
      me = self()

      capture_io(fn ->
        TestPartitions.run([], "2", &unexpected_one_process/1,
          build: build,
          lock: lock(ctx),
          start: fn partition, _total, _args ->
            beam = File.read(Path.join(partition.build, "lib/cinder/ebin/Elixir.Cinder.beam"))

            send(
              me,
              {:copy, partition.n, beam, File.exists?(Path.join(partition.build, "stale.beam"))}
            )

            File.write!(partition.log, "Result: 1 passed\n")
            0
          end
        )
      end)

      assert_receive {:copy, 1, {:ok, "beam"}, false}
      assert_receive {:copy, 2, {:ok, "beam"}, false}
    end

    test "a failed partition stops the run after every partition ends, its output printed last",
         ctx do
      build = build!(ctx.tmp_dir)
      room = start_supervised!({Agent, fn -> nil end})

      start = fn partition, _total, _args ->
        case partition.n do
          1 ->
            File.write!(partition.log, "  1) test broken (Cinder.FooTest)\nResult: 4/5 passed\n")
            me = self()
            Agent.update(room, fn _ -> me end)
            2

          2 ->
            # Ends once partition 1's process is gone, so after its result reached the run: a run
            # that printed partition 1 as it ended prints it first.
            ref = Process.monitor(await_pid(room))

            receive do
              {:DOWN, ^ref, :process, _, _} -> :ok
            end

            File.write!(partition.log, "partition two output\nResult: 7 passed\n")
            0
        end
      end

      output =
        capture_io(fn ->
          assert_raise Mix.Error, "mix test: 1 of 2 partitions failed: 1", fn ->
            TestPartitions.run([], "2", &unexpected_one_process/1,
              build: build,
              lock: lock(ctx),
              start: passing_fences(start)
            )
          end
        end)

      {two, _} = :binary.match(output, "partition two output")
      {one, _} = :binary.match(output, "1) test broken (Cinder.FooTest)")
      assert two < one
      assert output =~ "==> mix test: partition 1 of 2 exited 2\n"
      assert output =~ "mix test: partition 1 of 2: exit 2, Result: 4/5 passed\n"
      assert output =~ "mix test: partition 2 of 2: exit 0, Result: 7 passed\n"
    end

    test "a partition fails on its exit status, whatever its Result: line counts", ctx do
      build = build!(ctx.tmp_dir)

      # ci.md "Test-file warning": the run aborts after a Result: line that counts no failure.
      start = fn partition, _total, _args ->
        File.write!(partition.log, "Result: 3 passed\nERROR! Test suite aborted\n")
        if partition.n == 2, do: 1, else: 0
      end

      output =
        capture_io(fn ->
          assert_raise Mix.Error, "mix test: 1 of 2 partitions failed: 2", fn ->
            TestPartitions.run([], "2", &unexpected_one_process/1,
              build: build,
              lock: lock(ctx),
              start: passing_fences(start)
            )
          end
        end)

      assert output =~ "mix test: partition 2 of 2: exit 1, Result: 3 passed\n"
    end

    test "a partition with no Result: line says so in the summary", ctx do
      build = build!(ctx.tmp_dir)

      start = fn partition, _total, _args ->
        File.write!(partition.log, "** (CompileError) test/foo_test.exs:1\n")
        1
      end

      output =
        capture_io(fn ->
          assert_raise Mix.Error, "mix test: 2 of 2 partitions failed: 1, 2", fn ->
            TestPartitions.run([], "2", &unexpected_one_process/1,
              build: build,
              lock: lock(ctx),
              start: passing_fences(start)
            )
          end
        end)

      assert output =~ "mix test: partition 1 of 2: exit 1, ExUnit printed no result line\n"
      assert output =~ "mix test: partition 2 of 2: exit 1, ExUnit printed no result line\n"
      assert output =~ "** (CompileError) test/foo_test.exs:1\n"
    end

    test "folds a failed partition's failures into the build folder's manifest", ctx do
      build = build!(ctx.tmp_dir)
      base = Path.join(build, "lib/cinder/.mix/.mix_test_failures")

      start = fn partition, _total, _args ->
        manifest = Path.join(partition.build, "lib/cinder/.mix/.mix_test_failures")
        if partition.n == 2, do: write_manifest!(manifest, {1, %{{B, :"test b"} => "test/b.exs"}})
        File.write!(partition.log, "Result: 1/2 passed\n")
        if partition.n == 2, do: 2, else: 0
      end

      capture_io(fn ->
        assert_raise Mix.Error, "mix test: 1 of 2 partitions failed: 2", fn ->
          TestPartitions.run([], "2", &unexpected_one_process/1,
            build: build,
            lock: lock(ctx),
            start: passing_fences(start)
          )
        end
      end)

      assert read_manifest(base) == {1, %{{B, :"test b"} => "test/b.exs"}}
    end

    test "folds each partition's failures into the build folder's manifest", ctx do
      build = build!(ctx.tmp_dir)
      base = Path.join(build, "lib/cinder/.mix/.mix_test_failures")
      write_manifest!(base, {1, %{{A, :"test a"} => "test/a_test.exs"}})

      start = fn partition, _total, _args ->
        manifest = Path.join(partition.build, "lib/cinder/.mix/.mix_test_failures")

        case partition.n do
          # Partition 1 ran A's file: A passed, B failed.
          1 -> write_manifest!(manifest, {1, %{{B, :"test b"} => "test/b_test.exs"}})
          # Partition 2 ran neither file, so it kept the copy's entry for A.
          2 -> :ok
        end

        File.write!(partition.log, "Result: 1 passed\n")
        0
      end

      capture_io(fn ->
        TestPartitions.run([], "2", &unexpected_one_process/1,
          build: build,
          lock: lock(ctx),
          start: passing_fences(start)
        )
      end)

      assert read_manifest(base) == {1, %{{B, :"test b"} => "test/b_test.exs"}}
    end

    test "a red fence stops the run before any partition starts", ctx do
      build = build!(ctx.tmp_dir)
      base = Path.join(build, "lib/cinder/.mix/.mix_test_failures")
      me = self()

      start = fn partition, total, args ->
        send(me, {:started, partition.n, total, args})
        manifest = Path.join(partition.build, "lib/cinder/.mix/.mix_test_failures")
        write_manifest!(manifest, {1, %{{F, :"test fence"} => "test/code_health_test.exs"}})

        File.write!(
          partition.log,
          "  1) test fence (Cinder.CodeHealthTest)\nResult: 1/2 passed\n"
        )

        2
      end

      output =
        capture_io(fn ->
          assert_raise Mix.Error,
                       "mix test: the fences (test/code_health_test.exs test/code_health) " <>
                         "exited 2, so no partition started",
                       fn ->
                         TestPartitions.run([], "2", &unexpected_one_process/1,
                           build: build,
                           lock: lock(ctx),
                           start: start
                         )
                       end
        end)

      assert_received {:started, 1, 1, ["test/code_health_test.exs", "test/code_health"]}
      refute_received {:started, _, _, _}
      assert output =~ "==> mix test: the fences exited 2\n"
      assert output =~ "1) test fence (Cinder.CodeHealthTest)"
      assert read_manifest(base) == {1, %{{F, :"test fence"} => "test/code_health_test.exs"}}
    end
  end

  describe "run/4 and the host-wide lock" do
    @describetag :tmp_dir

    test "a run waits while another holds the lock, then takes it and starts", ctx do
      build = build!(ctx.tmp_dir)
      holder = hold!(lock_path(ctx))
      {flock, calls} = counting_flock!(ctx.tmp_dir)
      me = self()

      {task, io} =
        start_run(
          build: build,
          lock: [path: lock_path(ctx), poll_ms: 50, flock: flock],
          start:
            passing_fences(fn partition, _total, _args ->
              send(me, {:started, partition.n})
              File.write!(partition.log, "Result: 1 passed\n")
              0
            end)
        )

      waiting =
        "mix test: waiting for another full run, which holds the host-wide lock " <>
          lock_path(ctx) <> "\n"

      await_output(io, waiting)
      # Three tries found the lock held: the wait line still prints once.
      await_calls(calls, 3)
      refute_received {:started, _}
      release!(holder)
      assert {:ok, :ok} = Task.await(task, 30_000)
      assert_received {:started, 1}
      assert_received {:started, 2}

      took = "mix test: took the host-wide lock #{lock_path(ctx)}\n"
      out = output(io)
      assert [_, after_wait] = String.split(out, waiting)
      assert after_wait =~ took
      refute out =~ "stopped waiting"
    end

    test "a waiting run tries again every poll_ms", ctx do
      build = build!(ctx.tmp_dir)
      holder = hold!(lock_path(ctx))
      {flock, calls} = counting_flock!(ctx.tmp_dir)

      {task, _io} =
        start_run(
          build: build,
          lock: [path: lock_path(ctx), poll_ms: 50, flock: flock],
          start: passing_fences(&passing_partition/3)
        )

      [first | _] = times = await_calls(calls, 9)
      release!(holder)
      assert {:ok, :ok} = Task.await(task, 30_000)
      # Eight sleeps of 50 ms and nine flock starts; eight sleeps of 1 s, the default, take 8 s.
      assert (Enum.at(times, 8) - first) / 1_000_000 < 5_000
    end

    test "the wait line names the checkout the lock file holds", ctx do
      build = build!(ctx.tmp_dir)
      holder = hold!(lock_path(ctx))
      File.write!(lock_path(ctx), "/home/someone/cinder-other")

      {task, io} =
        start_run(
          build: build,
          lock: [path: lock_path(ctx), poll_ms: 50],
          start: passing_fences(&passing_partition/3)
        )

      await_output(
        io,
        "mix test: waiting for the full run of /home/someone/cinder-other, which holds the " <>
          "host-wide lock #{lock_path(ctx)}\n"
      )

      release!(holder)
      assert {:ok, :ok} = Task.await(task, 30_000)
      refute output(io) =~ "another full run"
    end

    test "a run that finds the lock free prints no wait line, and empties the file after", ctx do
      build = build!(ctx.tmp_dir)
      # A folder that does not exist yet, as ~/.cache/cinder on a first run.
      path = Path.join([ctx.tmp_dir, "cache", "cinder", "mix-test.lock"])
      me = self()

      output =
        capture_io(fn ->
          assert :ok =
                   TestPartitions.run([], "2", &unexpected_one_process/1,
                     build: build,
                     lock: [path: path],
                     start:
                       passing_fences(fn partition, total, args ->
                         send(me, {:holds, File.read!(path)})
                         passing_partition(partition, total, args)
                       end)
                   )
        end)

      assert output =~ "mix test: took the host-wide lock #{path}\n"
      refute output =~ "waiting"
      # The run names its checkout while it holds the lock, and no one once it freed it.
      assert_received {:holds, checkout}
      assert checkout == File.cwd!()
      assert File.read!(path) == ""
    end

    test "a run whose wait reaches the bound starts its partitions without the lock", ctx do
      build = build!(ctx.tmp_dir)
      holder = hold!(lock_path(ctx))
      me = self()
      started_at = System.monotonic_time(:millisecond)

      output =
        capture_io(fn ->
          assert :ok =
                   TestPartitions.run([], "2", &unexpected_one_process/1,
                     build: build,
                     lock: [path: lock_path(ctx), wait_ms: 300, poll_ms: 10_000],
                     start:
                       passing_fences(fn partition, total, args ->
                         send(me, {:started, partition.n, System.monotonic_time(:millisecond)})
                         passing_partition(partition, total, args)
                       end)
                   )
        end)

      release!(holder)
      assert_received {:started, 1, at}
      assert_received {:started, 2, _}
      # The fences and the build copies run before the wait, so the floor is the wait alone. The
      # run sleeps no further than the bound: a full 10 s poll would start the partitions later.
      assert at - started_at >= 300
      assert at - started_at < 5_000

      assert output =~
               "mix test: stopped waiting for the host-wide lock #{lock_path(ctx)} after 300 ms; " <>
                 "starting the partitions without it\n"

      refute output =~ "took the host-wide lock"
    end

    test "a run that cannot take the lock says so once and runs its partitions", ctx do
      file = Path.join(ctx.tmp_dir, "a-file")
      File.write!(file, "")
      under_file = Path.join(file, "mix-test.lock")
      missing = Path.join(ctx.tmp_dir, "no-flock")

      for {lock, reason} <- [
            {[path: under_file], "not a directory"},
            {[path: lock_path(ctx), flock: nil], "no flock on PATH"},
            {[path: lock_path(ctx), flock: missing], "cannot start #{missing}: :enoent"},
            {[path: lock_path(ctx), flock: System.find_executable("false")], "flock exited 1"}
          ] do
        build = build!(ctx.tmp_dir)
        me = self()

        output =
          capture_io(fn ->
            assert :ok =
                     TestPartitions.run([], "2", &unexpected_one_process/1,
                       build: build,
                       lock: lock,
                       start:
                         passing_fences(fn partition, total, args ->
                           send(me, {:started, partition.n})
                           passing_partition(partition, total, args)
                         end)
                     )
          end)

        line =
          "mix test: cannot take the host-wide lock #{lock[:path]} (#{reason}); " <>
            "running without it\n"

        # The cannot line is the run's only line about the lock.
        assert output =~ line
        assert length(String.split(output, "host-wide lock")) == 2, output
        assert_received {:started, 1}
        assert_received {:started, 2}
      end
    end

    test "a red fence stops the run without waiting for the lock", ctx do
      build = build!(ctx.tmp_dir)
      holder = hold!(lock_path(ctx))

      start = fn partition, _total, _args ->
        File.write!(partition.log, "Result: 1/2 passed\n")
        2
      end

      output =
        capture_io(fn ->
          assert_raise Mix.Error, ~r/the fences .* exited 2, so no partition started/, fn ->
            TestPartitions.run([], "2", &unexpected_one_process/1,
              build: build,
              lock: [path: lock_path(ctx), wait_ms: 200, poll_ms: 50],
              start: start
            )
          end
        end)

      release!(holder)
      refute output =~ "host-wide lock"
    end

    test "a one-process run starts at once while another run holds the lock", ctx do
      holder = hold!(lock_path(ctx))

      for {args, count} <- [{["test/mix"], nil}, {[], "1"}] do
        output =
          capture_io(fn ->
            assert TestPartitions.run(args, count, &{:ran, &1},
                     lock: [path: lock_path(ctx), wait_ms: 200, poll_ms: 50],
                     start: &unexpected_start/3
                   ) == {:ran, args}
          end)

        refute output =~ "host-wide lock"
      end

      release!(holder)
    end

    test "a run frees the lock after a failed partition and after a raise", ctx do
      fail = fn partition, _total, _args ->
        File.write!(partition.log, "Result: 0/1 passed\n")
        1
      end

      # A partition that leaves no log: printing it raises File.Error.
      raise_on_print = fn _partition, _total, _args -> 0 end

      for {start, error} <- [{fail, Mix.Error}, {raise_on_print, File.Error}] do
        capture_io(fn ->
          assert_raise error, fn ->
            TestPartitions.run([], "2", &unexpected_one_process/1,
              build: build!(ctx.tmp_dir),
              lock: lock(ctx),
              start: passing_fences(start)
            )
          end
        end)

        output =
          capture_io(fn ->
            assert :ok =
                     TestPartitions.run([], "2", &unexpected_one_process/1,
                       build: build!(ctx.tmp_dir),
                       lock: [path: lock_path(ctx), wait_ms: 200, poll_ms: 50],
                       start: passing_fences(&passing_partition/3)
                     )
          end)

        assert output =~ "mix test: took the host-wide lock #{lock_path(ctx)}\n"
        refute output =~ "waiting"
      end
    end
  end

  describe "HostLock" do
    @describetag :tmp_dir

    @boot_ms ChildVM.timeout_ms()

    test "the defaults: a 60-minute wait bound, a try every second and the flock on PATH" do
      settings = HostLock.settings([])
      assert settings.wait_ms == 3_600_000
      assert settings.poll_ms == 1_000
      assert settings.flock == System.find_executable("flock")
    end

    test "release/1 returns once the flock process exited, so the lock is free", ctx do
      path = lock_path(ctx)
      port = acquire!(path)

      assert :ok = HostLock.release(port)
      assert {_, 0} = System.cmd("flock", ["-n", path, "true"])
      # release/1 took the exit status: a release that returned before it leaves it here.
      await_closed(port)
      refute_received {^port, _}
    end

    test "release/1 leaves no message of the port behind when the holder prints", ctx do
      path = lock_path(ctx)
      port = acquire!(path)
      # The holder's `: > "$0"` now fails on a folder and prints why.
      File.rm!(path)
      File.mkdir!(path)

      assert :ok = HostLock.release(port)
      await_closed(port)
      refute_received {^port, _}
    end

    test "release/1 after its flock died returns and keeps the next holder's checkout", ctx do
      path = lock_path(ctx)
      port = acquire!(path)

      # `flock` leads a process group of its own, which its `sh` shares.
      {:os_pid, pid} = Port.info(port, :os_pid)
      {_, 0} = System.cmd("kill", ["-KILL", "--", "-#{pid}"])
      await_closed(port)

      # The lock is free once its holder died, and the next holder names its checkout.
      File.write!(path, "stale")
      next = acquire!(path)
      assert File.read!(path) == File.cwd!()

      assert :ok = HostLock.release(port)
      assert File.read!(path) == File.cwd!()
      assert :ok = HostLock.release(next)
    end

    test "the default lock path is the same for every checkout, build folder and TMPDIR", ctx do
      path = HostLock.settings([]).path
      assert path == Path.join(System.user_home!(), ".cache/cinder/mix-test.lock")

      other = Path.join(ctx.tmp_dir, "other-checkout")
      File.mkdir_p!(other)

      {child, 0} =
        ChildVM.run(
          # `Mix.Project.build_path/0` reads MIX_BUILD_PATH on each call.
          ~s|System.put_env("MIX_BUILD_PATH", "#{other}/_build"); | <>
            ~s|IO.puts(Cinder.TestPartitions.HostLock.settings([]).path)|,
          other,
          @ebin,
          env: {"TMPDIR", other}
        )

      assert child == path
    end

    test "a run with no :lock option takes the lock under the home directory", ctx do
      home = Path.join(ctx.tmp_dir, "home")
      File.mkdir_p!(home)
      build = build!(Path.join(ctx.tmp_dir, "checkout"))

      code = """
      Mix.start()

      :ok =
        Cinder.TestPartitions.run([], "2", fn _ -> raise "ran one process" end,
          build: #{inspect(build)},
          start: fn partition, _total, _args ->
            File.write!(partition.log, "Result: 1 passed\\n")
            0
          end
        )
      """

      {output, 0} =
        ChildVM.run(code, ctx.tmp_dir, @ebin, env: {"HOME", home})

      lock = Path.join(home, ".cache/cinder/mix-test.lock")
      assert output =~ "mix test: took the host-wide lock #{lock}\n"
      assert File.read!(lock) == ""
    end

    test "two runs in two OS processes never run partitions at the same time", ctx do
      %{port: port, dir: child_dir, events: events, release: release} =
        child_run!(ctx.tmp_dir, "child-a")

      build = build!(ctx.tmp_dir)

      {task, io} =
        start_run(
          build: build,
          lock: [path: lock_path(ctx), poll_ms: 50],
          start:
            passing_fences(fn partition, total, args ->
              File.write!(events, "parent start #{partition.n}\n", [:append])
              passing_partition(partition, total, args)
            end)
        )

      await_output(
        io,
        "mix test: waiting for the full run of #{child_dir}, which holds the host-wide lock " <>
          "#{lock_path(ctx)}\n"
      )

      File.write!(release, "")
      assert_receive {^port, {:data, {:eol, "exit 0"}}}, @boot_ms
      assert {:ok, :ok} = Task.await(task, 30_000)
      assert output(io) =~ "mix test: took the host-wide lock #{lock_path(ctx)}\n"

      lines = events |> File.read!() |> String.split("\n", trim: true)
      {child, parent} = Enum.split_while(lines, &String.starts_with?(&1, "child"))

      assert Enum.sort(child) == [
               "child end 1",
               "child end 2",
               "child start 1",
               "child start 2"
             ]

      assert Enum.sort(parent) == ["parent start 1", "parent start 2"]
    end

    test "a run waiting on a holder killed with SIGKILL takes the lock", ctx do
      %{port: port, pid: pid} = child_run!(ctx.tmp_dir, "child-b")
      build = build!(ctx.tmp_dir)

      {task, io} =
        start_run(
          build: build,
          lock: [path: lock_path(ctx), poll_ms: 50],
          start: passing_fences(&passing_partition/3)
        )

      await_output(io, "mix test: waiting for the full run of")
      {_, 0} = System.cmd("kill", ["-KILL", pid])
      assert_receive {^port, {:data, {:eol, "exit " <> _}}}, @boot_ms
      # The bound is 60 minutes, so only the kill frees the lock before ExUnit's timeout.
      assert {:ok, :ok} = Task.await(task, 30_000)
      assert output(io) =~ "mix test: took the host-wide lock #{lock_path(ctx)}\n"
      refute output(io) =~ "stopped waiting"
    end
  end

  describe "merge_failures!/2" do
    @describetag :tmp_dir

    test "drops what a partition passed and adds what one failed", ctx do
      a = {{A, :"test a"}, "test/a_test.exs"}
      b = {{B, :"test b"}, "test/b_test.exs"}
      c = {{C, :"test c"}, "test/c_test.exs"}
      d = {{D, :"test d"}, "test/d_test.exs"}

      # A and B failed before. A passes in partition 1, B fails again in partition 2, C fails in
      # partition 2, D fails in partition 3.
      base = manifest!(ctx.tmp_dir, "base", {1, Map.new([a, b])})
      one = manifest!(ctx.tmp_dir, "1", {1, Map.new([b])})
      two = manifest!(ctx.tmp_dir, "2", {1, Map.new([a, b, c])})
      three = manifest!(ctx.tmp_dir, "3", {1, Map.new([a, b, d])})

      assert :ok = TestPartitions.merge_failures!(base, [one, two, three])
      assert read_manifest(base) == {1, Map.new([b, c, d])}
    end

    test "a partition that marked its whole suite failed marks the merged one failed", ctx do
      base = manifest!(ctx.tmp_dir, "base", {1, %{}})
      one = manifest!(ctx.tmp_dir, "1", {1, %{{A, :"test a"} => "test/a_test.exs"}})
      two = manifest!(ctx.tmp_dir, "2", {1, :all})

      TestPartitions.merge_failures!(base, [one, two])
      assert read_manifest(base) == {1, :all}
    end

    test "a whole-suite failure before the run counts as no failure, as ExUnit reads it", ctx do
      base = manifest!(ctx.tmp_dir, "base", {1, :all})
      one = manifest!(ctx.tmp_dir, "1", {1, %{{A, :"test a"} => "test/a_test.exs"}})
      two = manifest!(ctx.tmp_dir, "2", {1, %{}})

      TestPartitions.merge_failures!(base, [one, two])
      assert read_manifest(base) == {1, %{{A, :"test a"} => "test/a_test.exs"}}
    end

    test "a missing manifest holds no failure", ctx do
      base = Path.join(ctx.tmp_dir, "base/.mix_test_failures")
      one = manifest!(ctx.tmp_dir, "1", {1, %{{A, :"test a"} => "test/a_test.exs"}})

      TestPartitions.merge_failures!(base, [one, Path.join(ctx.tmp_dir, "2/.mix_test_failures")])
      assert read_manifest(base) == {1, %{{A, :"test a"} => "test/a_test.exs"}}
    end

    test "reads the manifest ExUnit itself writes", ctx do
      base = Path.join(ctx.tmp_dir, "base/.mix_test_failures")
      one = Path.join(ctx.tmp_dir, "1/.mix_test_failures")
      # A file that exists: write!/2 drops a test whose file is gone.
      file = "test/mix/test_partitions_test.exs"
      test = %ExUnit.Test{module: A, name: :"test a", state: {:failed, []}, tags: %{file: file}}

      ExUnit.FailuresManifest.new()
      |> ExUnit.FailuresManifest.put_test(test)
      |> ExUnit.FailuresManifest.write!(one)

      TestPartitions.merge_failures!(base, [one])
      assert ExUnit.FailuresManifest.read(base) == %{{A, :"test a"} => file}
    end

    test "a manifest of another shape stops the run and names the file", ctx do
      base = manifest!(ctx.tmp_dir, "base", {1, %{}})

      for {name, binary} <- [
            {"2", :erlang.term_to_binary({2, %{}})},
            {"3", :erlang.term_to_binary(%{})},
            {"4", "not a term"}
          ] do
        file = Path.join([ctx.tmp_dir, name, ".mix_test_failures"])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, binary)

        assert_raise Mix.Error,
                     "mix test: #{file} is not a version 1 ExUnit failures manifest",
                     fn -> TestPartitions.merge_failures!(base, [file]) end
      end
    end
  end

  describe "start/4" do
    @describetag :tmp_dir

    test "runs mix test.unchecked with the partition's number, build folder and env", ctx do
      mix = Path.join(ctx.tmp_dir, "mix")

      File.write!(mix, """
      #!/bin/sh
      echo "args: $*"
      echo "env: $MIX_ENV $MIX_TEST_PARTITION $MIX_BUILD_PATH $CINDER_TEST_HALT_ON_STDIN_EOF"
      [ -p /dev/stdin ] && echo "stdin: a pipe"
      echo "to stderr" >&2
      exit 3
      """)

      File.chmod!(mix, 0o755)
      log = Path.join(ctx.tmp_dir, "2.log")
      partition = %Partition{n: 2, build: Path.join(ctx.tmp_dir, "build/2"), log: log}

      assert TestPartitions.start(partition, 4, ["--seed", "0"], mix) == 3

      assert File.read!(log) ==
               "args: test.unchecked --partitions 4 --seed 0\n" <>
                 "env: test 2 #{partition.build} 1\n" <> "stdin: a pipe\n" <> "to stderr\n"
    end
  end

  describe "halt_when_parent_exits/0" do
    @describetag :tmp_dir

    # The first two tests start a real `elixir` on this build's code, as `start/4` starts a
    # partition. A slow boot on a loaded host takes seconds.
    @boot_ms ChildVM.timeout_ms()

    # The child sleeps twice as long as the test waits for its exit, then exits 0 by itself, so a
    # red run leaves no process behind for long.
    test "a partition halts with status 3 once the run that started it closes its stdin", ctx do
      {port, stdin} =
        open_child!(ctx.tmp_dir, "1", """
        {:ok, _} = Cinder.TestPartitions.halt_when_parent_exits()
        IO.puts("ready \#{inspect(System.get_env("CINDER_TEST_HALT_ON_STDIN_EOF"))}")
        Process.sleep(#{2 * @boot_ms})
        """)

      assert_receive {^port, {:data, {:eol, "ready nil"}}}, @boot_ms
      :ok = File.close(stdin)
      assert_receive {^port, {:data, {:eol, "exit 3"}}}, @boot_ms
    end

    test "outside a partition it returns :ignore and its caller still reads stdin", ctx do
      {port, stdin} =
        open_child!(ctx.tmp_dir, nil, """
        IO.puts("ready \#{inspect(Cinder.TestPartitions.halt_when_parent_exits())}")
        IO.puts("read \#{inspect(IO.binread(:user, :line))}")
        """)

      assert_receive {^port, {:data, {:eol, "ready :ignore"}}}, @boot_ms
      IO.binwrite(stdin, "a line\n")
      assert_receive {^port, {:data, {:eol, ~s(read "a line\\n")}}}, @boot_ms
      assert_receive {^port, {:data, {:eol, "exit 0"}}}, @boot_ms
    end

    # The watcher is linked to the `mix test` task's process, so a watcher that crashed would
    # have ended this run.
    test "test_helper.exs called it in this run" do
      result = TestPartitions.parent_watch()
      assert result == :ignore or match?({:ok, pid} when is_pid(pid), result), inspect(result)
    end
  end

  # Starts `elixir -e code` on this build's code through `sh`, with CINDER_TEST_HALT_ON_STDIN_EOF
  # set to `halt_env` (unset when nil), and returns its port and its stdin. That stdin is a FIFO
  # this process holds open for writing: closing the returned file ends it as the run's death
  # ends a partition's stdin, and so does this process's exit. `sh` prints `exit <status>` once
  # the child ended.
  defp open_child!(dir, halt_env, code) do
    fifo = Path.join(dir, "stdin")
    {_, 0} = System.cmd("mkfifo", [fifo])

    port =
      ChildVM.open(code, dir, @ebin,
        env: {"CINDER_TEST_HALT_ON_STDIN_EOF", halt_env},
        stdin: fifo
      )

    # Returns once `sh` opened the FIFO for reading.
    {:ok, stdin} = File.open(fifo, [:write, :binary])
    {port, stdin}
  end

  # The pid partition 1 left in `room`, once it is there.
  defp await_pid(room) do
    case Agent.get(room, & &1) do
      nil -> await_pid(room)
      pid -> pid
    end
  end

  # `start` for the partitions, with the fences run before them passing.
  defp passing_fences(start) do
    fn partition, total, args ->
      if Path.basename(partition.log) == "fences.log" do
        File.write!(partition.log, "Result: 1 passed\n")
        0
      else
        start.(partition, total, args)
      end
    end
  end

  # Starts a child VM in `<dir>/<name>` that runs a partitioned `run/4` on the lock of `dir`'s
  # test, with two partitions that each wait for the `release` file. Returns once the child took
  # the lock, with the child's port, OS pid, folder, events file and release file. The events
  # file gets one line as each partition starts and ends. A partition gives up after 60 s, so a
  # red test leaves no child behind for long.
  defp child_run!(dir, name) do
    child_dir = Path.join(dir, name)
    File.mkdir_p!(child_dir)
    build = build!(child_dir)
    lock = Path.join(dir, "mix-test.lock")
    events = Path.join(dir, "events")
    release = Path.join(dir, "release")

    code = """
    Mix.start()
    IO.puts("pid \#{System.pid()}")

    wait = fn wait, n ->
      cond do
        File.exists?(#{inspect(release)}) -> :ok
        n == 0 -> :gave_up
        true -> Process.sleep(20) && wait.(wait, n - 1)
      end
    end

    :ok =
      Cinder.TestPartitions.run([], "2", fn _ -> raise "ran one process" end,
        build: #{inspect(build)},
        lock: [path: #{inspect(lock)}, poll_ms: 50],
        start: fn partition, _total, _args ->
          File.write!(partition.log, "Result: 1 passed\\n")

          if Path.basename(partition.log) != "fences.log" do
            File.write!(#{inspect(events)}, "child start \#{partition.n}\\n", [:append])
            :ok = wait.(wait, 3_000)
            File.write!(#{inspect(events)}, "child end \#{partition.n}\\n", [:append])
          end

          0
        end
      )
    """

    port =
      ChildVM.open(code, child_dir, @ebin, env: {"TMPDIR", child_dir})

    assert_receive {^port, {:data, {:eol, "pid " <> pid}}}, ChildVM.timeout_ms()

    # A test that fails before it releases the child would leave it waiting for the release
    # file, and the next run of the test reuses the same tmp_dir: that child then wrote its
    # lines into the next run's events file. A child already gone makes `kill` exit 1.
    on_exit(fn -> System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true) end)

    assert_receive {^port, {:data, {:eol, "mix test: took the host-wide lock " <> ^lock}}},
                   ChildVM.timeout_ms()

    %{port: port, pid: pid, dir: child_dir, events: events, release: release}
  end

  defp passing_partition(partition, _total, _args) do
    File.write!(partition.log, "Result: 1 passed\n")
    0
  end

  # Waits up to 10 s for `port` to close; a port closed already answers at once.
  defp await_closed(port) do
    ref = Port.monitor(port)
    assert_receive {:DOWN, ^ref, :port, ^port, _reason}, 10_000
  end

  # An executable that logs each call's time in ns to the returned log, then runs `flock`.
  defp counting_flock!(dir) do
    exe = Path.join(dir, "counting-flock")
    log = Path.join(dir, "flock-calls")

    File.write!(exe, """
    #!/bin/sh
    date +%s%N >> #{log}
    exec #{System.find_executable("flock")} "$@"
    """)

    File.chmod!(exe, 0o755)
    {exe, log}
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&String.to_integer/1)
      {:error, :enoent} -> []
    end
  end

  # Polls `log` until it holds `count` calls, for up to 20 s, and returns their times.
  defp await_calls(log, count) do
    await_calls(log, count, System.monotonic_time(:millisecond) + 20_000)
  end

  defp await_calls(log, count, deadline) do
    calls = calls(log)

    cond do
      length(calls) >= count ->
        calls

      System.monotonic_time(:millisecond) > deadline ->
        flunk("flock ran #{length(calls)} times, not #{count}")

      true ->
        Process.sleep(50)
        await_calls(log, count, deadline)
    end
  end

  # Takes the lock at `path` in this process through HostLock and returns its port.
  defp acquire!(path) do
    capture_io(fn -> send(self(), {:held, HostLock.acquire(path: path)}) end)
    assert_received {:held, port} when is_port(port)
    port
  end

  defp lock_path(ctx), do: Path.join(ctx.tmp_dir, "mix-test.lock")

  # The lock of this test's own tmp_dir: in a bare `mix test`, the run that started this file's
  # partition holds the host-wide one when it took it, so a run here on the default path would
  # wait on its own parent run.
  defp lock(ctx), do: [path: lock_path(ctx)]

  # Takes the lock at `path` through util-linux `flock`, as another run's lock process does, and
  # returns its port. Fails the test when the lock is not free.
  defp hold!(path) do
    port =
      Port.open({:spawn_executable, System.find_executable("flock")}, [
        :binary,
        :exit_status,
        line: 1024,
        args: ["-n", path, "sh", "-c", "echo locked; read -r _"]
      ])

    assert_receive {^port, {:data, {:eol, "locked"}}}, 10_000
    port
  end

  defp release!(port) do
    Port.command(port, "\n")
    assert_receive {^port, {:exit_status, 0}}, 10_000
  end

  # Starts a two-partition `run/4` with `opts` in a task whose output goes to a StringIO the test
  # reads while the run waits. The task returns `{:ok, result}`, or `{:raised, message}` on a
  # `Mix.Error`.
  defp start_run(opts) do
    io = start_supervised!(%{id: StringIO, start: {StringIO, :open, [""]}})

    task =
      Task.async(fn ->
        Process.group_leader(self(), io)

        try do
          {:ok, TestPartitions.run([], "2", &{:one_process, &1}, opts)}
        rescue
          error in Mix.Error -> {:raised, error.message}
        end
      end)

    {task, io}
  end

  defp output(io), do: io |> StringIO.contents() |> elem(1)

  # Polls the run's output until it holds `text`, for up to 20 s.
  defp await_output(io, text) do
    await_output(io, text, System.monotonic_time(:millisecond) + 20_000)
  end

  defp await_output(io, text, deadline) do
    cond do
      output(io) =~ text ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the run never printed #{inspect(text)}:\n#{output(io)}")

      true ->
        Process.sleep(50)
        await_output(io, text, deadline)
    end
  end

  defp unexpected_start(_partition, _total, _args), do: flunk("started a partition")
  defp unexpected_one_process(_args), do: flunk("ran one process")

  # A build folder as the gates leave it, with one compiled module.
  defp build!(dir) do
    build = Path.join([dir, "_build", "test"])
    beam = Path.join(build, "lib/cinder/ebin/Elixir.Cinder.beam")
    File.mkdir_p!(Path.dirname(beam))
    File.write!(beam, "beam")
    build
  end

  defp manifest!(dir, name, term) do
    file = Path.join([dir, name, ".mix_test_failures"])
    write_manifest!(file, term)
    file
  end

  defp write_manifest!(file, term) do
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, :erlang.term_to_binary(term))
  end

  defp read_manifest(file), do: file |> File.read!() |> :erlang.binary_to_term()
end
