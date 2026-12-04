defmodule Cinder.CodeHealth.BrowserLifecycleAddDialogTest do
  # #2024: once, in CI, case 13 of the browser lifecycle smoke pressed Enter on `#indexers-add`
  # and `#indexer-kind-query` got no focus within 5 s, and the job log could not say why. The
  # step now goes through `expect_add_dialog_focus/2`, which keeps the 5 s bound and the failure.
  # On a failure it adds one read of the page and the ms from Enter until a further wait saw the
  # kind query.
  #
  # The function's tests run it under `python3` with a fake page, a fake `expect` and a fixed
  # clock, so no browser or Playwright install is needed: the driver stubs `playwright.sync_api`
  # before it loads the script, as `browser_lifecycle_rpc_test.exs` does. The page-read tests run
  # the script's JavaScript under `node` against a fake `document`, and check it returns the
  # shape the function's tests feed it.
  use Cinder.CodeHealthCase, async: true

  @script Path.expand(".github/scripts/browser_lifecycle.py")

  @load ~S'''
  import importlib.util, json, sys, types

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
  '''

  @driver @load <>
            ~S'''
            scenario = json.loads(sys.argv[2])
            calls = []

            class FakeLocator:
                def __init__(self, selector):
                    self.selector = selector

            class FakeAssertions:
                def __init__(self, locator):
                    self.locator = locator

                def to_be_focused(self, timeout):
                    calls.append(["to_be_focused", self.locator.selector, timeout])
                    if not scenario["focused"]:
                        raise AssertionError("Locator expected to be focused\nCall log:\n  - waiting")

            def raise_error(spec):
                raise {"timeout": TimeoutError, "error": Error}[spec["raise"]](spec["message"])

            class FakePage:
                url = "http://127.0.0.1:4000/settings?group=indexer"

                def locator(self, selector):
                    return FakeLocator(selector)

                def evaluate(self, script):
                    calls.append(["evaluate", script == lifecycle.ADD_DIALOG_STATE_SCRIPT])
                    state = scenario["state"]
                    if "raise" in state:
                        raise_error(state)
                    return state

                def wait_for_selector(self, selector, state, timeout):
                    calls.append(["wait_for_selector", selector, state, timeout])
                    clock[0] = scenario["wait"].get("returns_at", clock[0])
                    if "raise" in scenario["wait"]:
                        raise_error(scenario["wait"])

            # The clock reads `now` until a wait with `returns_at` returns, then that time.
            clock = [scenario["now"]]
            lifecycle.expect = FakeAssertions
            lifecycle.time = types.SimpleNamespace(monotonic=lambda: clock[0])
            result = {"failure": None, "type": None, "cause": None}
            try:
                lifecycle.expect_add_dialog_focus(FakePage(), scenario["pressed_at"])
            except Exception as e:
                result = {"failure": str(e), "type": type(e).__name__, "cause": type(e.__cause__).__name__}
            result["calls"] = calls
            print(json.dumps(result))
            '''

  @print_state_script @load <> ~S'print(json.dumps(lifecycle.ADD_DIALOG_STATE_SCRIPT))'

  # A fake `document` and `window` for the state script: `elements` lists `[id, tag, classes]`,
  # `active` is an id of `elements`, a `{"id", "tag"}` element outside them or null, and `socket`
  # is what `isConnected()` answers, or null for no `window.liveSocket`.
  @fake_dom ~S'''
  const script = JSON.parse(process.argv[1]);
  const page = JSON.parse(process.argv[2]);
  const element = (id, tag, classes) =>
    ({id, tagName: tag, classList: {contains: (name) => classes.includes(name)}});
  const elements = new Map(page.elements.map(([id, tag, classes]) => [id, element(id, tag, classes)]));
  const active = page.active;
  globalThis.document = {
    activeElement: typeof active === "string" ? elements.get(active)
      : active && element(active.id, active.tag, []),
    getElementById: (id) => elements.get(id) ?? null,
  };
  globalThis.window = page.socket === null ? {} : {liveSocket: {isConnected: () => page.socket}};
  console.log(JSON.stringify((0, eval)(script)()));
  '''

  @closed %{
    "focus" => %{"tag" => "button", "id" => "indexers-add"},
    "dialog" => false,
    "box" => false,
    "pick" => false,
    "query" => false,
    "add_loading" => false,
    "connected" => true
  }

  @never %{"raise" => "timeout", "message" => "Timeout 30000ms exceeded."}

  test "case 13 reads the clock right before Enter and checks the Add step through the function" do
    [_head, case_13] = @script |> File.read!() |> String.split("\ndef case_13_indexer_dialogs(")
    [case_13 | _later] = String.split(case_13, "\ndef ")

    assert case_13 =~
             """
                     add.focus()
                     pressed_at = time.monotonic()
                     settings.keyboard.press("Enter")
                     expect_add_dialog_focus(settings, pressed_at)
             """

    refute case_13 =~ ~s|locator("#indexer-kind-query")).to_be_focused|
  end

  test "a focused kind query passes after one 5 s check, with no evaluate or wait" do
    result = run(%{"focused" => true, "pressed_at" => 100.0, "now" => 100.1, "wait" => %{}})

    assert result["failure"] == nil
    assert result["calls"] == [["to_be_focused", "#indexer-kind-query", 5000]]
  end

  test "a click that never opens the dialog fails with the state and never" do
    result = failed_run(@closed, @never)

    assert result["type"] == "CaseFailure"
    assert result["cause"] == "AssertionError"

    assert result["calls"] == [
             ["to_be_focused", "#indexer-kind-query", 5000],
             ["evaluate", true],
             ["wait_for_selector", "#indexer-kind-query", "attached", 30_000]
           ]

    assert result["failure"] ==
             """
             case 13 (Add): Enter on #indexers-add left #indexer-kind-query unfocused for 5 s
               url: http://127.0.0.1:4000/settings?group=indexer
               focus: button#indexers-add
               #indexer-dialog: absent, #indexer-dialog-box: absent, #indexer-dialog-pick: absent
               #indexers-add phx-click-loading: no
               liveSocket connected: yes
               #indexer-kind-query appeared: never, waited 30 s more
               expect: Locator expected to be focused
                 Call log:
                   - waiting\
             """
  end

  test "a dialog that opens late fails with the ms from Enter until the wait saw the kind query" do
    assert failed_run(@closed, %{"returns_at" => 107.2346})["failure"] =~
             "\n  #indexer-kind-query appeared: within 7235 ms of Enter\n"

    assert failed_run(@closed, %{"returns_at" => 112.0})["failure"] =~
             "\n  #indexer-kind-query appeared: within 12000 ms of Enter\n"
  end

  test "a kind query already there after the failed check reads as such" do
    state = %{@closed | "dialog" => true, "box" => true, "pick" => true, "query" => true}
    failure = failed_run(state, %{"returns_at" => 105.2})["failure"]

    assert failure =~
             "\n  #indexer-dialog: present, #indexer-dialog-box: present, #indexer-dialog-pick: present\n"

    assert failure =~
             "\n  #indexer-kind-query appeared: already there after the failed check, within 5200 ms of Enter\n"
  end

  test "a loading class, a lost socket and a body focus read as such" do
    state = %{
      @closed
      | "focus" => %{"tag" => "body", "id" => ""},
        "add_loading" => true,
        "connected" => false
    }

    failure = failed_run(state, @never)["failure"]

    assert failure =~ "\n  focus: body\n"
    assert failure =~ "\n  #indexers-add phx-click-loading: yes\n"
    assert failure =~ "\n  liveSocket connected: no\n"
  end

  test "a missing Add button, a missing liveSocket and no active element read as missing" do
    state = %{@closed | "focus" => nil, "add_loading" => nil, "connected" => nil}
    failure = failed_run(state, @never)["failure"]

    assert failure =~ "\n  focus: none\n"
    assert failure =~ "\n  #indexers-add phx-click-loading: no #indexers-add on the page\n"
    assert failure =~ "\n  liveSocket connected: no window.liveSocket\n"
  end

  test "a page that cannot be read or waited on still fails with the expect error" do
    state = %{"raise" => "error", "message" => "Execution context was destroyed\nmore"}
    wait = %{"raise" => "error", "message" => "Target page, context or browser has been closed"}
    result = failed_run(state, wait)

    assert result["type"] == "CaseFailure"
    assert result["cause"] == "AssertionError"

    assert result["failure"] =~
             "\n  page state: unreadable, Execution context was destroyed\n    more\n"

    assert result["failure"] =~
             "\n  #indexer-kind-query appeared: unknown, the wait failed: Target page, context or browser has been closed\n"

    assert result["failure"] =~ "\n  expect: Locator expected to be focused\n"
  end

  test "the page read finds a closed dialog with focus back on the Add button" do
    page = %{"elements" => [["indexers-add", "BUTTON", []]], "active" => "indexers-add"}

    assert read_page(Map.put(page, "socket", true)) == @closed
  end

  test "the page read finds every dialog node, the loading class and a lost socket" do
    ids = ~w(indexer-dialog indexer-dialog-box indexer-dialog-pick indexer-kind-query)

    elements = [
      ["indexers-add", "BUTTON", ["phx-click-loading"]] | for(id <- ids, do: [id, "DIV", []])
    ]

    page = %{
      "elements" => elements,
      "active" => %{"id" => "", "tag" => "BODY"},
      "socket" => false
    }

    assert read_page(page) == %{
             "focus" => %{"tag" => "body", "id" => ""},
             "dialog" => true,
             "box" => true,
             "pick" => true,
             "query" => true,
             "add_loading" => true,
             "connected" => false
           }
  end

  test "the page read gives null for no active element, no Add button and no liveSocket" do
    page = %{"elements" => [], "active" => nil, "socket" => nil}

    assert read_page(page) == %{
             @closed
             | "focus" => nil,
               "add_loading" => nil,
               "connected" => nil
           }
  end

  # The check fails 5.1 s after Enter.
  defp failed_run(state, wait),
    do:
      run(%{
        "focused" => false,
        "pressed_at" => 100.0,
        "now" => 105.1,
        "state" => state,
        "wait" => wait
      })

  defp run(scenario), do: python(@driver, [Jason.encode!(scenario)])

  defp read_page(page) do
    node =
      System.find_executable("node") ||
        flunk("no node on PATH: run `mix test` in the flake's dev shell (`nix develop`)")

    script = @print_state_script |> python([]) |> Jason.encode!()
    {out, status} = System.cmd(node, ["-e", @fake_dom, script, Jason.encode!(page)])
    assert status == 0, out
    Jason.decode!(out)
  end

  defp python(code, args) do
    {out, status} =
      System.cmd("python3", ["-I", "-c", code, @script | args],
        env: [
          {"CINDER_SMOKE_EMAIL", "add-dialog-test@example.invalid"},
          {"CINDER_SMOKE_PASSWORD", "add-dialog-test"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, out
    out |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
  end
end
