defmodule CinderWeb.SettingsProwlarrImportTest do
  # The Import from Prowlarr dialog of the indexers table (#1674), on /settings. The dialog is a
  # `<.portal>` to `body`, so a test renders it with `render(element(view, "#indexer-dialog"))`
  # and sends its events with `with_target(view, "#indexers")`, the component's root. Prowlarr's
  # answers come from `Cinder.Indexers.ProwlarrApiMock`, shaped by `Cinder.ProwlarrApiFixtures`.
  #
  # Not async: the Prowlarr source's config, the import lock, the Test runner, its supervisor and
  # the adapter map are app-wide, and the LiveView and the Test tasks reach the database through
  # the shared sandbox.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox
  import Cinder.ProwlarrApiFixtures
  import Cinder.TestRunnerHelpers

  alias Cinder.Accounts.User
  alias Cinder.Acquisition.IndexerAdapterMock
  alias Cinder.Acquisition.IndexerSource.Native.TestRunner
  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.{CallTrace, ConfigCase}
  alias Cinder.Indexers
  alias Cinder.Indexers.{ProwlarrApiMock, ProwlarrImport}
  alias Plug.Conn.Query

  @prowlarr_url "https://media.example.com/prowlarr"
  @prowlarr_key "stored-prowlarr-key-3e9a"

  setup :register_and_log_in_admin
  setup :reset_cinder_env
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    ConfigCase.put_config(Prowlarr, base_url: @prowlarr_url, api_key: @prowlarr_key)
    block_tests()

    ConfigCase.put_env(:indexer_adapters, %{
      newznab: IndexerAdapterMock,
      torznab: IndexerAdapterMock
    })

    stop_tests_on_exit()
    :ok = TestRunner.subscribe()
    :ok
  end

  defp dialog(lv), do: lv |> element("#indexer-dialog") |> render()

  # The portal's content as a parsed tree: a `<template>`'s content is inert, so LazyHTML finds
  # nothing inside it until the wrapper is dropped.
  defp dialog_doc(lv) do
    lv
    |> dialog()
    |> String.replace(~r/\A\s*<template[^>]*>/, "")
    |> String.replace(~r/<\/template>\s*\z/, "")
    |> LazyHTML.from_fragment()
  end

  defp has_dialog_element?(lv, selector, text \\ nil) do
    nodes = lv |> dialog_doc() |> LazyHTML.query(selector)
    Enum.any?(nodes, &(text == nil or LazyHTML.text(&1) =~ text))
  end

  # The preview and the commit answer from their own tasks, so each helper that starts one waits
  # for its answer.
  defp open_import(lv) do
    lv |> element("#indexers-import") |> render_click()
    render_async(lv)
  end

  # The commit runs in a task of this supervisor, so a test traces its calls there.
  defp commits, do: [pid: Process.whereis(ProwlarrImport.TaskSupervisor), spawned: true]

  defp target(lv), do: with_target(lv, "#indexers")

  # The import form's own inputs, in document order, with the values the test types over them:
  # a key of `typed` that names no input fails the test. A box posts its hidden "false", then
  # "true" when checked; Plug's decoder keeps the later value of a name, as the browser's
  # submit does.
  defp form_params(lv, typed) do
    inputs =
      lv
      |> dialog_doc()
      |> LazyHTML.query("#indexer-import-form input[name]")
      |> Enum.map(fn input ->
        attribute = &(input |> LazyHTML.attribute(&1) |> List.first())

        %{
          name: attribute.("name"),
          type: attribute.("type"),
          value: attribute.("value"),
          checked?: LazyHTML.attribute(input, "checked") != []
        }
      end)

    names = Enum.map(inputs, & &1.name)

    for name <- Map.keys(typed),
        name not in names,
        do: flunk("no input named #{name} in the form: #{inspect(names)}")

    inputs
    |> Enum.flat_map(&posted(&1, typed))
    |> URI.encode_query()
    |> Query.decode()
  end

  # What one input posts: a hidden input its value, a box "true" when ticked, a text its value.
  defp posted(%{type: "hidden"} = input, _typed), do: [{input.name, input.value}]

  defp posted(%{type: "checkbox"} = input, typed) do
    ticked? = Map.get(typed, input.name, if(input.checked?, do: "true", else: "false")) == "true"
    if ticked?, do: [{input.name, "true"}], else: []
  end

  defp posted(input, typed), do: [{input.name, Map.get(typed, input.name, input.value || "")}]

  defp change(lv, typed),
    do: lv |> target() |> render_change("import_change", form_params(lv, typed))

  defp submit(lv, typed) do
    lv |> target() |> render_submit("import_submit", form_params(lv, typed))
    render_async(lv)
  end

  defp configured, do: Enum.sort_by(Indexers.list(), & &1.id)

  # Every byte the view process holds, the component's assigns included, as one binary.
  defp view_state(lv), do: :erlang.term_to_binary(:sys.get_state(lv.pid))

  describe "with no Prowlarr saved" do
    for {name, overrides} <- [
          {"no URL", [base_url: nil]},
          {"no API key", [api_key: nil]},
          {"a blank key", [api_key: " "]}
        ] do
      @overrides overrides

      test "#{name}: asks to save Prowlarr first, with Close, and reads nothing", %{conn: conn} do
        ConfigCase.put_config(Prowlarr, @overrides)
        expect(ProwlarrApiMock, :get, 0, fn _connection, _path, _query -> {:ok, []} end)
        {:ok, lv, _html} = live(conn, ~p"/settings")
        open_import(lv)

        assert has_dialog_element?(
                 lv,
                 "#import-message",
                 "Save Prowlarr's URL and API key first"
               )

        assert has_dialog_element?(lv, "#import-close[type=button]", "Close")
        refute has_dialog_element?(lv, "#indexer-import-form")
        assert Indexers.list() == []
      end
    end
  end

  describe "the preview" do
    test "with no row to tick, the dialog offers Cancel and no Import", %{conn: conn} do
      stub_api([
        cardigann(1, "nyaasi", name: "Nyaa"),
        newznab(2, name: "Evil", api_path: "//e.example/api")
      ])

      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      assert has_dialog_element?(lv, "#import-close", "Cancel")
      refute has_dialog_element?(lv, "#import-submit")
    end

    test "a row behind a proxy, Torznab parameters or the global proxy says why it goes through Prowlarr",
         %{conn: conn} do
      stub_api(
        [
          newznab(1, name: "Http", tags: [1]),
          newznab(2, name: "Socks", tags: [2]),
          newznab(3, name: "Flare", tags: [3]),
          torznab(4, name: "Params", additional_parameters: "&cat=5000")
        ],
        [proxy(11, "Http", [1]), proxy(12, "Socks5", [2]), proxy(13, "FlareSolverr", [3])]
      )

      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      for {id, text} <- [
            {1, "It goes through an HTTP proxy in Prowlarr."},
            {2, "It goes through a SOCKS proxy in Prowlarr."},
            {3,
             "It goes through FlareSolverr in Prowlarr, which Cinder uses for Cardigann only."},
            {4, "It has additional parameters, which Cinder keeps for Newznab only."}
          ] do
        assert has_dialog_element?(lv, "#import-row-#{id}-reasons", text)
        assert has_dialog_element?(lv, "#import-row-#{id}-via")
      end

      lv |> target() |> render_click("close", %{})
      stub_api([newznab(1, name: "Global")], [], host(true))
      open_import(lv)

      assert has_dialog_element?(lv, "#import-row-1-reasons", "Prowlarr's global proxy is on.")
      assert has_dialog_element?(lv, "#import-row-1-via")
    end

    test "a through-Prowlarr row's box imports it through Prowlarr; unticked, it creates nothing",
         %{conn: conn} do
      stub_api([csharp(2, "BroadcastheNet", "torrent", name: "BTN"), newznab(3, name: "Three")])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      submit(lv, %{})
      assert for(c <- configured(), do: c.prowlarr_indexer_id) == [3]

      lv |> target() |> render_click("close", %{})
      stub_api([csharp(2, "BroadcastheNet", "torrent", name: "BTN"), newznab(3, name: "Three")])
      open_import(lv)
      submit(lv, %{"rows[2][via_prowlarr]" => "true"})

      assert [_three, btn] = configured()
      assert {btn.prowlarr_indexer_id, btn.name, btn.type} == {2, "BTN", :torznab}
      assert btn.base_url == @prowlarr_url
      assert btn.api_path == "/2/api"
    end

    test "the notes list the settings the import does not carry", %{conn: conn} do
      # The fixture's own limit fields are unset, and a second field of one name makes the
      # answer unreadable, so the test sets their values in place.
      stub_api([
        Map.update!(newznab(1), "fields", fn fields ->
          Enum.map(fields, fn
            %{"name" => "baseSettings.queryLimit"} = f -> Map.put(f, "value", 100)
            %{"name" => "baseSettings.queryTimeout"} = f -> Map.put(f, "value", 30)
            f -> f
          end)
        end)
      ])

      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      assert has_dialog_element?(
               lv,
               "#import-row-1-notes",
               "Not carried: app profile, query limit, query timeout."
             )
    end
  end

  describe "names" do
    test "two ticked rows with one name show an error on each and create nothing; a rename creates both",
         %{conn: conn} do
      stub_api([newznab(1, name: "Same", api_key: nil), newznab(2, name: "Same", api_key: nil)])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      submit(lv, %{})
      assert configured() == []

      for id <- [1, 2] do
        assert has_dialog_element?(
                 lv,
                 "#import-row-#{id}-errors[role=alert] > ul > li",
                 "Another ticked indexer has this name."
               )

        assert has_dialog_element?(
                 lv,
                 "#import-row-#{id}-name[aria-describedby=import-row-#{id}-errors][aria-invalid=true]"
               )
      end

      assert_push_event(lv, "focus-invalid", %{id: "import-row-1-name"})

      submit(lv, %{"rows[2][name]" => "Other"})
      assert for(c <- configured(), do: c.name) == ["Same", "Other"]
    end
  end

  describe "keys" do
    @key "SYNTH-import-key-7a1c"
    @other_key "SYNTH-import-key-unticked-4e2d"

    test "a key typed in an unticked row reaches no commit call and no assign", %{conn: conn} do
      stub_api([newznab(1, name: "One"), newznab(2, name: "Two")])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      typed = %{
        "secrets[1][api_key]" => @key,
        "secrets[2][api_key]" => @other_key,
        "rows[2][ticked]" => "false",
        "rows[1][name]" => "Typed name"
      }

      change(lv, typed)
      # The positive control: the typed name is in the view's state, the keys are not.
      assert view_state(lv) =~ "Typed name"
      refute view_state(lv) =~ @key
      refute view_state(lv) =~ @other_key

      {_html, [call]} =
        CallTrace.calls(
          {ProwlarrImport, :commit, 4},
          fn -> submit(lv, typed) end,
          commits()
        )

      assert [_preview, choices, actor, [save_flaresolverr_url: false]] = call.args
      assert %User{} = actor

      assert choices == %{
               1 => %{
                 ticked: true,
                 name: "Typed name",
                 via_prowlarr: false,
                 secrets: %{"api_key" => @key}
               },
               2 => %{ticked: false, name: "Two", via_prowlarr: false, secrets: %{}}
             }

      assert for(c <- configured(), do: c.name) == ["Typed name"]
      refute view_state(lv) =~ @key
      refute view_state(lv) =~ @other_key
    end

    test "a forged secret reaches the commit only as the api_key of a row with a key input",
         %{conn: conn} do
      stub_api([
        newznab(1, name: "Masked"),
        newznab(2, name: "No key", api_key: nil),
        csharp(3, "BroadcastheNet", "torrent", name: "BTN")
      ])

      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      params =
        lv
        |> form_params(%{"secrets[1][api_key]" => @key, "rows[3][via_prowlarr]" => "true"})
        |> put_in(["secrets", "1", "clear_api_key"], "true")
        |> put_in(["secrets", "2"], %{"api_key" => @other_key})
        |> put_in(["secrets", "3"], %{"api_key" => @other_key})

      {_html, [call]} =
        CallTrace.calls(
          {ProwlarrImport, :commit, 4},
          fn ->
            lv |> target() |> render_submit("import_submit", params)
            render_async(lv)
          end,
          commits()
        )

      assert [_preview, choices, _actor, _opts] = call.args

      assert for({id, choice} <- choices, into: %{}, do: {id, choice.secrets}) == %{
               1 => %{"api_key" => @key},
               2 => %{},
               3 => %{}
             }

      assert [masked, no_key, btn] = configured()
      assert {:ok, %{secrets: %{"api_key" => @key}}} = Indexers.fetch_with_secrets(masked.id)
      assert {:ok, %{secrets: no_key_secrets}} = Indexers.fetch_with_secrets(no_key.id)
      assert no_key_secrets == %{}

      assert {:ok, %{secrets: %{"api_key" => @prowlarr_key}}} =
               Indexers.fetch_with_secrets(btn.id)
    end
  end

  describe "a refused batch" do
    test "a change in Prowlarr shows the alert and the new preview, whose key inputs are new",
         %{conn: conn} do
      stub_api([newznab(1, name: "One")])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      [old_id] = key_ids(lv)
      stub_api([newznab(1, name: "One", base_url: "https://moved.example")])
      submit(lv, %{"secrets[1][api_key]" => @key})

      assert configured() == []

      assert has_dialog_element?(
               lv,
               "#import-alert[role=alert]",
               "Prowlarr or a definition changed: check the preview again."
             )

      assert_push_event(lv, "focus-invalid", %{id: "import-alert"})
      assert [new_id] = key_ids(lv)
      assert new_id != old_id
      refute has_dialog_element?(lv, "#import-row-1 input[name^=secrets][value]")
      refute render(lv) =~ @key
      refute dialog(lv) =~ @key
      refute view_state(lv) =~ @key

      submit(lv, %{"secrets[1][api_key]" => @key})
      assert [%{base_url: "https://moved.example"}] = configured()
    end

    test "another import running shows its text and keeps the preview", %{conn: conn} do
      stub_api([newznab(1, name: "One", api_key: nil)])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      test_pid = self()

      holder =
        start_supervised!(
          {Task,
           fn ->
             true = :global.set_lock({ProwlarrImport, self()}, [node()], 0)
             send(test_pid, :locked)

             receive do
               :release -> :ok
             end
           end},
          id: make_ref()
        )

      assert_receive :locked
      submit(lv, %{})
      send(holder, :release)

      assert has_dialog_element?(
               lv,
               "#import-alert",
               "Another import is running. Try again when it ends."
             )

      assert has_dialog_element?(lv, "#import-row-1")
      assert configured() == []
    end
  end

  defp key_ids(lv) do
    lv
    |> dialog_doc()
    |> LazyHTML.query("#indexer-import-form input[name^=secrets]")
    |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> List.first()))
  end

  describe "errors" do
    for {tag, text} <- [
          {:timeout, "Couldn't reach Prowlarr. Try again."},
          {:transport, "Couldn't reach Prowlarr. Try again."},
          {{:http_status, 401}, "Prowlarr refused the API key. Check it in the Indexers group."},
          {{:http_status, 500}, "Prowlarr gave an answer Cinder can't read."},
          {:too_large, "Prowlarr gave an answer Cinder can't read."},
          {:invalid_json, "Prowlarr gave an answer Cinder can't read."}
        ] do
      @tag_answer tag
      @text text

      test "a preview read answering #{inspect(tag)} shows its text", %{conn: conn} do
        stub_api(fn -> {:error, @tag_answer} end)
        {:ok, lv, _html} = live(conn, ~p"/settings")
        open_import(lv)

        assert has_dialog_element?(lv, "#import-message[role=alert]", @text)
        refute has_dialog_element?(lv, "#indexer-import-form")
      end
    end

    test "an answer the import cannot read shows its text", %{conn: conn} do
      stub_api([%{"id" => "not an indexer"}])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      assert has_dialog_element?(
               lv,
               "#import-message",
               "Prowlarr gave an answer Cinder can't read."
             )
    end

    test "a commit with nothing ticked says so", %{conn: conn} do
      stub_api([newznab(1, name: "One")])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)
      submit(lv, %{"rows[1][ticked]" => "false"})

      assert has_dialog_element?(lv, "#import-alert", "Tick at least one indexer to import.")
      assert configured() == []
    end
  end

  describe "forged events" do
    test "an unknown id, a row with no tick, and non-map values change nothing", %{conn: conn} do
      stub_api([
        newznab(1, name: "One", api_key: nil),
        cardigann(2, "nyaasi", name: "Nyaa"),
        newznab(3, name: "Three", api_key: nil)
      ])

      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      for params <- [
            %{"rows" => "x"},
            %{"rows" => %{"1" => "x"}},
            %{"rows" => %{"01" => %{"name" => "Leading zero"}}},
            %{"rows" => %{"1" => %{"name" => %{"a" => "b"}, "ticked" => "maybe"}}},
            %{"rows" => %{"99" => %{"ticked" => "true", "name" => "Ghost"}}},
            %{"rows" => %{"2" => %{"ticked" => "true", "name" => "Held"}}}
          ] do
        lv |> target() |> render_change("import_change", params)
      end

      assert has_dialog_element?(lv, "#import-row-1-name[value=One]")

      lv
      |> target()
      |> render_submit("import_submit", %{
        "rows" => %{
          "1" => %{"ticked" => "true", "via_prowlarr" => "true"},
          "2" => %{"ticked" => "true", "name" => "Held"},
          "99" => %{"ticked" => "true", "name" => "Ghost"},
          "3" => %{"ticked" => "false"}
        },
        "secrets" => "not a map"
      })

      render_async(lv)
      assert for(c <- configured(), do: {c.prowlarr_indexer_id, c.name}) == [{1, "One"}]
      assert Process.alive?(lv.pid)

      # The report holds no preview: another submit, and a change, change nothing.
      lv
      |> target()
      |> render_submit("import_submit", %{"rows" => %{"3" => %{"ticked" => "true"}}})

      render_async(lv)
      lv |> target() |> render_change("import_change", %{"rows" => %{"3" => %{"name" => "X"}}})
      assert length(configured()) == 1
      assert has_dialog_element?(lv, "#import-dialog-report")
    end

    test "secrets that are not a map, or an api_key that is not text, are refused on a key row",
         %{conn: conn} do
      stub_api([newznab(1, name: "One")])
      {:ok, lv, _html} = live(conn, ~p"/settings")

      for secrets <- ["flat", %{"1" => "flat"}, %{"1" => %{"api_key" => %{"x" => "y"}}}] do
        open_import(lv)

        lv
        |> target()
        |> render_submit("import_submit", %{
          "rows" => %{"1" => %{"ticked" => "true", "name" => "One"}},
          "secrets" => secrets
        })

        render_async(lv)
        assert has_dialog_element?(lv, "#import-row-1-errors", "Enter the API key as plain text.")
        assert configured() == []
        lv |> target() |> render_click("close")
      end
    end

    test "with no dialog open, an import event changes nothing", %{conn: conn} do
      stub_api([newznab(1, name: "One", api_key: nil)])
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv
      |> target()
      |> render_submit("import_submit", %{"rows" => %{"1" => %{"ticked" => "true"}}})

      render_async(lv)
      lv |> target() |> render_change("import_change", %{"rows" => %{}})
      refute has_element?(lv, "#indexer-dialog")
      assert configured() == []
    end
  end

  # Prowlarr's indexer list answers only once the test sends `:release` to the process reading
  # it, which first sends the test `{:reading, pid}`. A read never released answers `:timeout`
  # after 15 s.
  defp block_indexers(indexers) do
    test_pid = self()

    stub_api(fn ->
      send(test_pid, {:reading, self()})

      receive do
        :release -> {:ok, indexers}
      after
        15_000 -> {:error, :timeout}
      end
    end)
  end

  # The enable switch's click answers while a read is blocked, and its row reads disabled. A page
  # that waits for the read gives no answer within the 2 s.
  defp switch_answers(lv, indexer) do
    task = Task.async(fn -> lv |> element("#indexer-#{indexer.id}-enabled") |> render_click() end)
    assert {:ok, _html} = Task.yield(task, 2_000), "the switch got no answer while the read ran"
    assert has_element?(lv, "#indexer-#{indexer.id}-enabled[aria-checked=false]")
  end

  # The page's process waits on nothing while Prowlarr's reads run (#1852): a page that blocked
  # on them stopped answering every event and live update, for up to three 60 s reads.
  describe "while Prowlarr's reads run" do
    # A test that fails with a commit's read still blocked leaves that commit holding the import
    # lock, which would refuse the next test's commit: each commit still running is killed.
    setup do
      on_exit(fn ->
        supervisor = ProwlarrImport.TaskSupervisor
        for pid <- Task.Supervisor.children(supervisor), do: Process.exit(pid, :kill)
      end)
    end

    test "the page answers, Close drops the preview, and only the newest open counts",
         %{conn: conn} do
      indexer = Cinder.NewznabFixtures.indexer!(:newznab, "nzb.example")
      block_indexers([newznab(1, name: "One")])
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv |> element("#indexers-import") |> render_click()
      assert_receive {:reading, first}
      assert has_dialog_element?(lv, "#import-loading[role=status]", "Loading…")
      assert has_dialog_element?(lv, "#import-close", "Cancel")
      switch_answers(lv, indexer)

      # Close, then open again: the first read's answer is dropped, the second one's shown.
      lv |> target() |> render_click("close", %{})
      lv |> element("#indexers-import") |> render_click()
      assert_receive {:reading, second}
      released(lv, first)
      assert has_dialog_element?(lv, "#import-loading")

      send(second, :release)
      render_async(lv)
      assert has_dialog_element?(lv, "#import-row-1")

      # Close with the read blocked: no dialog. Then Add: it stays as it was.
      lv |> target() |> render_click("close", %{})
      lv |> element("#indexers-import") |> render_click()
      assert_receive {:reading, third}
      lv |> target() |> render_click("close", %{})
      released(lv, third)
      refute has_element?(lv, "#indexer-dialog")

      lv |> element("#indexers-import") |> render_click()
      assert_receive {:reading, fourth}
      lv |> target() |> render_click("close", %{})
      lv |> element("#indexers-add") |> render_click()
      add = dialog(lv)
      released(lv, fourth)
      assert dialog(lv) == add
      refute has_dialog_element?(lv, "#indexer-import-form")
      refute has_dialog_element?(lv, "#import-message")
    end

    test "the page answers while a commit runs, holds no typed key, and a closed dialog still gets the rows",
         %{conn: conn} do
      indexer = Cinder.NewznabFixtures.indexer!(:newznab, "nzb.example")
      stub_api([newznab(1, name: "One")])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)
      params = form_params(lv, %{"secrets[1][api_key]" => @key})

      block_indexers([newznab(1, name: "One")])
      lv |> target() |> render_submit("import_submit", params)
      assert_receive {:reading, reader}
      assert_push_event(lv, "focus-invalid", %{id: "import-close"})
      assert has_dialog_element?(lv, "#import-loading[role=status]", "Importing…")
      assert has_dialog_element?(lv, "#import-close", "Cancel")
      assert has_dialog_element?(lv, "#import-submit[disabled]")
      assert has_dialog_element?(lv, "#indexer-import-form fieldset[disabled] #import-row-1")
      refute view_state(lv) =~ @key
      switch_answers(lv, indexer)

      # A second submit, and a change, while the commit runs leave the dialog as it is.
      lv |> target() |> render_submit("import_submit", params)
      lv |> target() |> render_change("import_change", %{"rows" => %{"1" => %{"name" => "X"}}})
      assert has_dialog_element?(lv, "#import-loading", "Importing…")
      assert has_dialog_element?(lv, "#import-row-1-name[value=One]")

      lv |> target() |> render_click("close", %{})

      {_html, calls} =
        CallTrace.calls(
          {CinderWeb.SettingsLive, :handle_info, 2},
          fn ->
            send(reader, :release)
            render_async(lv)
            # The notice the answer's handler sends the page itself.
            render(lv)
          end,
          pid: lv.pid
        )

      notice = {CinderWeb.IndexersComponent, :indexers_changed}
      assert Enum.any?(calls, &match?(%{args: [^notice, _socket]}, &1))
      refute has_element?(lv, "#indexer-dialog")
      assert [%{id: id}, %{prowlarr_indexer_id: 1} = one] = configured()
      assert id == indexer.id
      assert has_element?(lv, "#indexer-#{one.id}")
      assert {:ok, %{secrets: %{"api_key" => @key}}} = Indexers.fetch_with_secrets(one.id)
    end

    test "a commit runs to its end when the page's process stops", %{conn: conn} do
      stub_api([newznab(1, name: "One", api_key: nil)])
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_import(lv)

      block_indexers([newznab(1, name: "One", api_key: nil)])
      lv |> target() |> render_submit("import_submit", form_params(lv, %{}))
      assert_receive {:reading, reader}
      reading = Process.monitor(reader)

      # A closed tab stops the page's process with `{:shutdown, :closed}`, which stops its linked
      # tasks at once. A test's page waits up to 5 s for them first, since only
      # `Phoenix.LiveViewTest`'s proxy sets `await_asyncs_on_graceful_shutdown`, so the test kills
      # it, which stops them at once too.
      Process.flag(:trap_exit, true)
      page = Process.monitor(lv.pid)
      Process.exit(lv.pid, :kill)
      assert_receive {:DOWN, ^page, :process, _pid, :killed}
      assert Process.alive?(reader)
      send(reader, :release)
      assert_receive {:DOWN, ^reading, :process, ^reader, _reason}, 5_000

      assert [%{prowlarr_indexer_id: 1, name: "One"}] = configured()
      assert :global.set_lock({ProwlarrImport, self()}, [node()], 0)
      :global.del_lock({ProwlarrImport, self()}, [node()])
    end

    test "a preview or a commit task that crashes shows the failure text, and the page lives",
         %{conn: conn} do
      indexer = Cinder.NewznabFixtures.indexer!(:newznab, "nzb.example")
      stub_api(fn -> raise "Prowlarr stub crash" end)
      {:ok, lv, _html} = live(conn, ~p"/settings")

      ExUnit.CaptureLog.capture_log(fn -> open_import(lv) end)

      assert has_dialog_element?(
               lv,
               "#import-message[role=alert]",
               "The import failed. Try again."
             )

      lv |> element("#indexer-#{indexer.id}-enabled") |> render_click()
      assert has_element?(lv, "#indexer-#{indexer.id}-enabled[aria-checked=false]")

      lv |> target() |> render_click("close", %{})
      stub_api([newznab(1, name: "One")])
      open_import(lv)
      # A commit can crash after it wrote, so the page reads the rows again: the stub writes a
      # row, as a commit would, then raises.
      stub_api(fn ->
        Cinder.NewznabFixtures.indexer!(:newznab, "late.example", %{name: "Written"})
        raise "Prowlarr stub crash"
      end)

      log = ExUnit.CaptureLog.capture_log(fn -> submit(lv, %{"secrets[1][api_key]" => @key}) end)
      # The crash's own report is logged, and the typed key is in none of its lines.
      assert log =~ "Prowlarr stub crash"
      refute log =~ @key

      assert has_dialog_element?(lv, "#import-alert[role=alert]", "The import failed. Try again.")
      assert has_dialog_element?(lv, "#import-row-1")
      assert has_dialog_element?(lv, "#import-submit:not([disabled])")
      assert [%{id: id}, %{name: "Written"} = written] = configured()
      assert id == indexer.id
      assert has_element?(lv, "#indexer-#{written.id}")
    end
  end

  # Releases the blocked read of `reader` and waits for its task to end, then for the page to
  # handle the answer the task sent before it ended.
  defp released(lv, reader) do
    ref = Process.monitor(reader)
    send(reader, :release)
    assert_receive {:DOWN, ^ref, :process, ^reader, _reason}
    render(lv)
  end
end
