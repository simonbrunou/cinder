defmodule Cinder.CodeHealth.BrowserLifecycleCleanupTest do
  # #1967: a browser lifecycle case cleaned up in a `finally` block. When the case had already
  # failed and a cleanup step raised too, the cleanup error replaced the case's own failure in
  # `main()`'s `FAIL:` line and summary, except for case 15's source restore (#1966). The steps
  # after it in that `finally` never ran, and a case that seeded indexers or stubbed the Prowlarr
  # API before `new_context` undid nothing when `new_context` raised.
  #
  # Each test runs the script's real `main()` under `python3` with one case, as
  # `browser_lifecycle_rpc_test.exs` runs `rpc()`: the driver stubs `playwright.sync_api` before
  # it loads the script, hands `main()` a fake `sync_playwright` whose pages and `expect` are
  # `MagicMock`s, and puts a fake `docker` first on PATH, so the real `rpc()` runs and no
  # container or browser is needed.
  use Cinder.CodeHealthCase, async: true

  @moduletag :tmp_dir

  @script Path.expand(".github/scripts/browser_lifecycle.py")

  # The fake `docker` appends the expression it got, on one line, to $FAKE_DOCKER_CALLS. An
  # indexer create answers that line's number as the new id. A delete, each `setup_complete`
  # write, case 15's write of the Prowlarr source, case 17's restore and the poller's resume each
  # act on their own variable: `ok`, `fail` (exit 3) or `slow` (outlasts the driver's rpc bound).
  # Any other call answers `ok`, and the stored indexer source reads `nil`.
  @fake_docker ~S'''
  #!/bin/sh
  expr="$5"
  printf '%s\n' "$expr" | tr '\n' ' ' >> "$FAKE_DOCKER_CALLS"
  echo >> "$FAKE_DOCKER_CALLS"
  act() {
    case "$1" in
      fail) echo boom >&2; exit 3 ;;
      slow) exec sleep 30 ;;
      *) echo "RPCRESULT:ok" ;;
    esac
  }
  case "$expr" in
    *Cinder.Indexers.create*) echo "RPCRESULT:$(wc -l < "$FAKE_DOCKER_CALLS" | tr -d ' ')" ;;
    *Cinder.Indexers.delete*) act "$FAKE_DELETE" ;;
    *'"setup_complete", "true"'*) act "$FAKE_SETUP_TRUE" ;;
    *'"setup_complete", "false"'*) act "$FAKE_SETUP_FALSE" ;;
    *'Settings.put("indexer_source", "prowlarr")'*) act "$FAKE_SOURCE_PUT" ;;
    *':persistent_term.get(:ci_case_17)'*) act "$FAKE_RESTORE" ;;
    *':sys.resume'*) act "$FAKE_RESUME" ;;
    *'Settings.get("indexer_source")'*) echo "RPCRESULT:nil" ;;
    *) echo "RPCRESULT:ok" ;;
  esac
  '''

  # The scenario's keys name where a fault fires, each set to the message of the `CaseFailure`
  # it raises, or to "interrupt" for a `KeyboardInterrupt`: `new_context`, `new_page`, `close`
  # (the case's context), `goto` (with `goto_suffix`, a case page's `goto` to a URL ending in
  # it), `body` (the synthetic `poller_case`) and `seed_movie`. `routes` stalled routes, whose
  # `abort` raises "ABORT FAILURE <n>", wait for case 10; the abort of route `stall_on_abort`
  # first stalls route 99, whose abort passes. `slow_rpc` names the rpc expected to time out.
  @driver ~S'''
  import importlib.util, json, sys, types
  from unittest import mock

  class Error(Exception):
      pass

  class TimeoutError(Error):
      pass

  stub = types.ModuleType("playwright.sync_api")
  stub.expect = stub.sync_playwright = None
  stub.Error = Error
  stub.TimeoutError = TimeoutError
  sys.modules["playwright"] = types.ModuleType("playwright")
  sys.modules["playwright.sync_api"] = stub

  spec = importlib.util.spec_from_file_location("browser_lifecycle", sys.argv[1])
  lifecycle = importlib.util.module_from_spec(spec)
  spec.loader.exec_module(lifecycle)

  scenario = json.loads(sys.argv[2])

  def fault(where):
      message = scenario.get(where)
      if message == "interrupt":
          raise KeyboardInterrupt
      if message:
          raise lifecycle.CaseFailure(message)

  def goto(url, **_):
      if url.endswith(scenario.get("goto_suffix", "\0")):
          fault("goto")
      return mock.MagicMock()

  def new_page():
      fault("new_page")
      page = mock.MagicMock()
      page.goto.side_effect = goto
      # What case 16's form check reads. Case 11 calls `evaluate` only on its failure path.
      page.evaluate.return_value = {"names": [], "nested": False, "source": True, "total": 3}
      return page

  def new_context(**_):
      fault("new_context")
      context = mock.MagicMock()
      context.new_page.side_effect = new_page
      context.close.side_effect = lambda: fault("close")
      return context

  main_page = mock.MagicMock()
  main_page.context.browser.new_context.side_effect = new_context
  browser = mock.MagicMock()
  browser.new_page.return_value = main_page
  playwright = mock.MagicMock()
  playwright.chromium.launch.return_value = browser

  class SyncPlaywright:
      def __enter__(self):
          return playwright

      def __exit__(self, *exc):
          return False

  lifecycle.sync_playwright = SyncPlaywright
  lifecycle.expect = mock.MagicMock()

  # Only the call the scenario expects to time out gets a 2 s bound, so the test waits that
  # long on it. Every other call keeps `rpc()`'s 60 s, headroom for a loaded host.
  real_rpc = lifecycle.rpc

  def rpc(expr, timeout=None):
      if scenario.get("slow_rpc", "\0") in expr:
          return real_rpc(expr, timeout=2)
      return real_rpc(expr)

  lifecycle.rpc = rpc

  if "seed_movie" in scenario:
      def seed_movie(*_args, **_kwargs):
          fault("seed_movie")
      lifecycle.seed_movie = seed_movie

  aborted = []
  for n in range(1, scenario.get("routes", 0) + 1):
      route = mock.MagicMock()
      def abort(n=n):
          aborted.append(n)
          if n == scenario.get("stall_on_abort"):
              late = mock.MagicMock()
              late.abort.side_effect = lambda: aborted.append(99)
              lifecycle.STALLED_ROUTES.append(late)
          raise lifecycle.CaseFailure(f"ABORT FAILURE {n}")
      route.abort.side_effect = abort
      lifecycle.STALLED_ROUTES.append(route)

  def poller_case(page):
      with lifecycle.SuspendedPoller():
          fault("body")

  if scenario["case"] == "poller_case":
      lifecycle.CASES = [("poller_case", poller_case)]
  else:
      lifecycle.CASES = [c for c in lifecycle.CASES if c[0] == scenario["case"]]
  assert len(lifecycle.CASES) == 1, scenario["case"]

  try:
      lifecycle.main()
  finally:
      print(f"ABORTED:{aborted}", flush=True)
  '''

  @case10 "case10_stalled_poster_stays_revealed_across_live_rerender"
  @case11 "case11_passkey_add_then_sign_in"
  @case12 "case12_indexer_switches_in_the_settings_form"
  @case16 "case16_setup_dialog_outside_the_setup_form"
  @timed_out "rpc call timed out after "
  @exit_3 "rpc call failed (exit 3) after "

  describe "a case whose body fails and whose cleanup fails too reports the body's failure first" do
    test "with an indexer delete that outlasts its rpc bound, and each delete is sent once",
         %{tmp_dir: dir} do
      {out, status, calls} =
        run_case(
          dir,
          %{case: @case12, new_page: "BODY FAILURE", slow_rpc: "Cinder.Indexers.delete"},
          FAKE_DELETE: "slow"
        )

      assert status == 1

      assert_reason(out, @case12, [
        "BODY FAILURE",
        "cleanup error: " <> @timed_out,
        "cleanup error: " <> @timed_out
      ])

      assert deleted(calls) == created(calls)
      assert length(deleted(calls)) == 2
    end

    test "with case 16's set_setup_complete(True) exiting non-zero, and its delete is still sent",
         %{tmp_dir: dir} do
      {out, status, calls} =
        run_case(
          dir,
          %{case: @case16, goto: "BODY FAILURE", goto_suffix: "/setup"},
          FAKE_SETUP_TRUE: "fail"
        )

      assert status == 1
      assert_reason(out, @case16, ["BODY FAILURE", "cleanup error: " <> @exit_3])
      assert Enum.any?(calls, &(&1 =~ ~s|"setup_complete", "false"|))
      assert deleted(calls) == created(calls)
      assert length(deleted(calls)) == 1
    end

    test "with case 11's context.close() raising", %{tmp_dir: dir} do
      {out, status, _} =
        run_case(dir, %{
          case: @case11,
          new_page: "BODY FAILURE",
          close: "CLOSE FAILURE"
        })

      assert status == 1
      assert_reason(out, @case11, ["BODY FAILURE", "cleanup error: CLOSE FAILURE"])
    end

    test "with the first cleanup step raising, every later step is still called and reported",
         %{tmp_dir: dir} do
      {out, status, calls} =
        run_case(
          dir,
          %{case: @case12, new_page: "BODY FAILURE", close: "CLOSE FAILURE"},
          FAKE_DELETE: "fail"
        )

      assert status == 1

      assert_reason(out, @case12, [
        "BODY FAILURE",
        "cleanup error: CLOSE FAILURE",
        "cleanup error: " <> @exit_3,
        "cleanup error: " <> @exit_3
      ])

      assert deleted(calls) == created(calls)
      assert length(deleted(calls)) == 2
    end

    test "with case 10's stalled routes failing to abort, each route's abort is tried, also one stalled during an earlier abort",
         %{tmp_dir: dir} do
      {out, status, _} =
        run_case(dir, %{case: @case10, seed_movie: "BODY FAILURE", routes: 2, stall_on_abort: 2})

      assert status == 1

      assert_reason(out, @case10, [
        "BODY FAILURE",
        "cleanup error: ABORT FAILURE 2",
        "cleanup error: ABORT FAILURE 1"
      ])

      assert out =~ "ABORTED:[2, 99, 1]"
    end

    for {name, mode, error} <- [
          {"exits non-zero", "fail", @exit_3},
          {"times out", "slow", @timed_out}
        ] do
      test "with SuspendedPoller's resume rpc that #{name}", %{tmp_dir: dir} do
        {out, status, _} =
          run_case(dir, %{case: "poller_case", body: "BODY FAILURE", slow_rpc: ":sys.resume"},
            FAKE_RESUME: unquote(mode)
          )

        assert status == 1
        assert_reason(out, "poller_case", ["BODY FAILURE", "cleanup error: " <> unquote(error)])
      end
    end
  end

  describe "a case whose body passes and whose cleanup fails still fails" do
    test "with case 11's context.close() raising", %{tmp_dir: dir} do
      {out, status, _} = run_case(dir, %{case: @case11, close: "CLOSE FAILURE"})

      assert status == 1
      assert out =~ "FAIL: #{@case11}\n"
      assert out =~ ~r/^1\/1 lifecycle case\(s\) failed:\n - #{@case11}: /m
      assert out =~ "CLOSE FAILURE"
      refute out =~ "PASS: "
    end

    test "with case 16's set_setup_complete(True) exiting non-zero", %{tmp_dir: dir} do
      {out, status, _} = run_case(dir, %{case: @case16}, FAKE_SETUP_TRUE: "fail")

      assert status == 1
      assert out =~ "FAIL: #{@case16}\n"
      assert out =~ @exit_3
      refute out =~ "PASS: "
    end

    test "with SuspendedPoller's resume rpc exiting non-zero", %{tmp_dir: dir} do
      {out, status, _} = run_case(dir, %{case: "poller_case"}, FAKE_RESUME: "fail")

      assert status == 1
      assert out =~ "FAIL: poller_case\n"
      assert out =~ @exit_3
      refute out =~ "PASS: "
    end
  end

  test "a case whose body passes and whose cleanup passes passes", %{tmp_dir: dir} do
    for case_name <- [@case11, @case16, "poller_case"] do
      {out, status, _} = run_case(dir, %{case: case_name})

      assert status == 0, out
      assert out =~ "PASS: #{case_name}\n"
      assert out =~ "All 1 lifecycle cases passed."
    end
  end

  describe "a case whose new_context raises sends the undo of the setup it did before" do
    for {case_name, indexers} <- [
          {"case12_indexer_switches_in_the_settings_form", 2},
          {"case13_indexer_dialogs", 2},
          {"case14_refused_credential_clears_the_focused_input", 1},
          {"case15_refused_source_switch_reopens_its_group", 1},
          {"case16_setup_dialog_outside_the_setup_form", 1}
        ] do
      test "#{case_name} sends a delete for each indexer it seeded", %{tmp_dir: dir} do
        {out, status, calls} =
          run_case(dir, %{case: unquote(case_name), new_context: "NEW CONTEXT FAILURE"})

        assert status == 1
        assert_reason(out, unquote(case_name), ["NEW CONTEXT FAILURE"])
        assert length(created(calls)) == unquote(indexers)
        assert deleted(calls) == created(calls)
      end
    end

    test "case 17 sends the restore of the Prowlarr API it stubbed", %{tmp_dir: dir} do
      case_name = "case17_prowlarr_import_dialog"

      {out, status, calls} =
        run_case(dir, %{case: case_name, new_context: "NEW CONTEXT FAILURE"})

      assert status == 1
      assert_reason(out, case_name, ["NEW CONTEXT FAILURE"])
      assert Enum.count(calls, &(&1 =~ "defmodule CinderCi.ProwlarrStub")) == 1
      assert Enum.count(calls, &(&1 =~ ":persistent_term.get(:ci_case_17)")) == 1
    end
  end

  # The command inside the container can still run after the docker client's timeout, so a write
  # that timed out gets its undo like one that landed.
  describe "a write whose rpc times out gets its undo sent" do
    test "case 16 sends setup_complete true after its reopen timed out", %{tmp_dir: dir} do
      {out, status, calls} =
        run_case(dir, %{case: @case16, slow_rpc: ~s|"setup_complete", "false"|},
          FAKE_SETUP_FALSE: "slow"
        )

      assert status == 1
      assert_reason(out, @case16, [@timed_out])
      assert Enum.count(calls, &(&1 =~ ~s|"setup_complete", "true"|)) == 1
    end

    test "case 15 sends the stored source back after its Prowlarr write timed out",
         %{tmp_dir: dir} do
      case_name = "case15_refused_source_switch_reopens_its_group"

      {out, status, calls} =
        run_case(dir, %{case: case_name, slow_rpc: ~s|"indexer_source", "prowlarr"|},
          FAKE_SOURCE_PUT: "slow"
        )

      assert status == 1
      assert_reason(out, case_name, [@timed_out])
      # The stored source read `nil`, so the restore deletes the row.
      assert Enum.count(calls, &(&1 =~ ~s|Cinder.Settings.delete("indexer_source")|)) == 1
    end
  end

  test "a KeyboardInterrupt in a case body still stops the run when a cleanup step fails",
       %{tmp_dir: dir} do
    {out, status, _} =
      run_case(dir, %{case: @case11, new_page: "interrupt", close: "CLOSE FAILURE"})

    assert status != 0
    assert out =~ "KeyboardInterrupt"
    refute out =~ "FAIL: "
    refute out =~ "lifecycle case(s) failed"
  end

  # The case's `FAIL:` line is followed by the reason's lines, and the summary line repeats the
  # reason after the case name. Each expected line starts a line of the reason, in this order;
  # an rpc error's own indented detail lines may sit between them.
  defp assert_reason(out, case_name, [first | _] = lines) do
    body = Enum.map_join(lines, "\n(?:  .*\n)*", &(Regex.escape(&1) <> ".*"))
    assert out =~ ~r/^FAIL: #{Regex.escape(case_name)}\n#{body}/m

    assert out =~ ~r/^ - #{Regex.escape(case_name)}: #{Regex.escape(first)}/m
  end

  defp created(calls) do
    for {call, line} <- Enum.with_index(calls, 1), call =~ "Cinder.Indexers.create", do: line
  end

  defp deleted(calls) do
    calls
    |> Enum.flat_map(&Regex.scan(~r/&1\.id == (\d+)\)\) do .*Cinder\.Indexers\.delete\(/, &1))
    |> Enum.map(fn [_, id] -> String.to_integer(id) end)
    |> Enum.sort()
  end

  defp run_case(dir, scenario, docker_env \\ []) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    docker = Path.join(bin, "docker")
    File.write!(docker, @fake_docker)
    File.chmod!(docker, 0o755)
    calls = Path.join(dir, "calls")
    File.write!(calls, "")

    env =
      for {key, value} <- docker_env, do: {Atom.to_string(key), value}

    {out, status} =
      System.cmd("python3", ["-I", "-c", @driver, @script, JSON.encode!(scenario)],
        env:
          [
            {"PATH", bin <> ":" <> System.get_env("PATH")},
            {"FAKE_DOCKER_CALLS", calls},
            {"CINDER_SMOKE_EMAIL", "cleanup-test@example.invalid"},
            {"CINDER_SMOKE_PASSWORD", "cleanup-test"}
          ] ++ env,
        stderr_to_stdout: true
      )

    {out, status, calls |> File.read!() |> String.split("\n", trim: true)}
  end
end
