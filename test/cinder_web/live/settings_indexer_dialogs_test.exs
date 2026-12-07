defmodule CinderWeb.SettingsIndexerDialogsTest do
  # The Add and Edit dialogs of the indexers table in /settings (#1661). Each dialog is a
  # `<.portal>` to `body`, so the view's selectors do not reach its content: a test renders the
  # portal with `render(element(view, "#indexer-dialog"))` and sends its events with
  # `with_target(view, "#indexers")`, the component's root. The names of the submitted fields
  # come from the rendered form (`form_params/2`), so a misnamed input fails here too.
  #
  # Not async: the Test runner, its supervisor, Native's clock, the adapter map and the Logger
  # level are app-wide, and the LiveView and the Test tasks reach the database through the
  # shared sandbox.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Cinder.NewznabFixtures, only: [indexer!: 3, undecryptable!: 1]
  import Cinder.TestRunnerHelpers
  import ExUnit.CaptureLog

  alias Cinder.Acquisition.IndexerSource.{Native, Prowlarr}
  alias Cinder.Acquisition.IndexerSource.Native.TestRunner
  alias Cinder.ConfigCase
  alias Cinder.Indexers
  alias Cinder.Indexers.ConfiguredIndexer

  @now ~U[2026-11-26 12:00:00Z]
  @key "SYNTH-key-5f0e1d2c3b4a"

  setup :register_and_log_in_admin
  setup :reset_cinder_env
  setup {Mox, :set_mox_global}

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    block_tests()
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

  defp target(lv), do: with_target(lv, "#indexers")

  defp open_add(lv, type) do
    lv |> element("#indexers-add") |> render_click()
    lv |> target() |> render_click("pick", %{"type" => type})
  end

  defp open_edit(lv, id), do: lv |> element("#indexer-#{id}-edit") |> render_click()

  # The form's own field names with the values the test types over them: every input of
  # `#indexer-form` must be named in `typed`, or carry its rendered value. A key of `typed` that
  # names no input fails the test.
  defp form_params(lv, typed) do
    inputs =
      lv
      |> dialog_doc()
      |> LazyHTML.query("#indexer-form input[name]")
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

    Enum.reduce(inputs, %{}, fn input, acc ->
      value =
        cond do
          Map.has_key?(typed, input.name) -> Map.fetch!(typed, input.name)
          input.type == "checkbox" -> if input.checked?, do: input.value
          true -> input.value || ""
        end

      if value == nil, do: acc, else: put_param(acc, input.name, value)
    end)
  end

  # "a[b]" puts b under a, as Plug's query decoder does; a later input of the same name wins.
  defp put_param(acc, name, value) do
    case Regex.run(~r/\A([^\[]+)\[([^\]]+)\]\z/, name) do
      [_whole, outer, inner] ->
        Map.update(acc, outer, %{inner => value}, &Map.put(&1, inner, value))

      nil ->
        Map.put(acc, name, value)
    end
  end

  defp submit(lv, typed), do: lv |> target() |> render_submit("save", form_params(lv, typed))

  describe "Add" do
    test "the Add button is a plain button that opens step 1, a search over both types",
         %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      assert has_element?(lv, "#indexers-add[type=button]:not([name])", "Add indexer")
      refute has_element?(lv, "#indexer-dialog")

      lv |> element("#indexers-add") |> render_click()

      assert has_dialog_element?(lv, "label[for=indexer-kind-query]", "Search indexer types")
      assert has_dialog_element?(lv, "#indexer-kind-query[type=search]")

      assert has_dialog_element?(
               lv,
               "#indexer-kind-newznab",
               "Any Usenet indexer with an API key"
             )

      assert has_dialog_element?(
               lv,
               "#indexer-kind-torznab",
               "Any torrent indexer with a Torznab API, or Jackett and Prowlarr"
             )

      lv |> target() |> render_change("search", %{"query" => "torz"})
      assert has_dialog_element?(lv, "#indexer-kind-torznab")
      refute has_dialog_element?(lv, "#indexer-kind-newznab")

      lv |> target() |> render_change("search", %{"query" => "USENET"})
      assert has_dialog_element?(lv, "#indexer-kind-newznab")
      refute has_dialog_element?(lv, "#indexer-kind-torznab")

      lv |> target() |> render_change("search", %{"query" => "nothing like it"})
      refute has_dialog_element?(lv, "#indexer-kinds button")
      assert has_dialog_element?(lv, "#indexer-kinds-none", "No indexer type matches.")
    end

    test "step 2 has Back, Cancel and Save and test; Back returns to step 1", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_add(lv, "torznab")

      assert has_dialog_element?(lv, "#indexer-form-kind", "Torznab")
      assert has_dialog_element?(lv, "#indexer-form-back[type=button]", "Back")
      assert has_dialog_element?(lv, "#indexer-form button[type=button]", "Cancel")
      assert has_dialog_element?(lv, "#indexer-form-save[type=submit]", "Save and test")

      lv |> target() |> render_click("back", %{})
      assert has_dialog_element?(lv, "#indexer-kind-query")
      refute has_dialog_element?(lv, "#indexer-form")

      lv |> target() |> render_click("close", %{})
      refute has_element?(lv, "#indexer-dialog")
    end
  end

  # The typed fields of a valid Newznab or Torznab add, with `overrides` on top.
  defp filled(name, overrides \\ %{}) do
    Map.merge(
      %{
        "indexer[name]" => name,
        "indexer[base_url]" => "https://#{String.downcase(name)}.example",
        "secrets[api_key]" => @key
      },
      Map.new(overrides)
    )
  end

  defp change(lv, typed), do: lv |> target() |> render_change("change", form_params(lv, typed))

  describe "focus on close" do
    test "goes back to the button that opened the dialog, on a close and on a save",
         %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv |> element("#indexers-add") |> render_click()
      lv |> target() |> render_click("close", %{})
      assert_push_event(lv, "focus-invalid", %{id: "indexers-add"})

      open_add(lv, "torznab")
      submit(lv, filled("Added"))
      assert_push_event(lv, "focus-invalid", %{id: "indexers-add"})

      edit = "indexer-#{indexer.id}-edit"
      open_edit(lv, indexer.id)
      lv |> target() |> render_click("close", %{})
      assert_push_event(lv, "focus-invalid", %{id: ^edit})

      open_edit(lv, indexer.id)
      submit(lv, %{"indexer[name]" => "Renamed"})
      assert_push_event(lv, "focus-invalid", %{id: ^edit})
      assert has_element?(lv, "##{edit}")
    end

    test "goes to Add indexer when the edited indexer was deleted, whose row goes",
         %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_edit(lv, indexer.id)
      :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      submit(lv, %{"indexer[name]" => "Mine"})
      assert has_dialog_element?(lv, "#indexer-form-deleted")

      lv |> target() |> render_click("close", %{})
      assert_push_event(lv, "focus-invalid", %{id: "indexers-add"})
      refute has_element?(lv, "#indexer-#{indexer.id}")
    end

    test "a close with no dialog open pushes nothing", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      lv |> target() |> render_click("close", %{})
      refute_push_event(lv, "focus-invalid", %{})
    end
  end

  describe "the API key" do
    setup %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      %{indexer: indexer, lv: lv}
    end

    defp stored_key(indexer) do
      {:ok, row} = Indexers.fetch_with_secrets(indexer.id)
      row.secrets["api_key"]
    end

    # Neither the fixture's stored key nor the typed one shows in the view, the portal or the
    # LiveView's state, assigns included.
    defp refute_key_anywhere(lv, keys) do
      state = inspect(:sys.get_state(lv.pid), limit: :infinity, printable_limit: :infinity)
      # The state holds the indexers component's assigns, its rows included.
      assert state =~ "only_source?:"
      assert state =~ "secrets_readable: true"
      portal = if has_element?(lv, "#indexer-dialog"), do: dialog(lv), else: ""

      for key <- keys do
        refute render(lv) =~ key
        refute portal =~ key
        refute state =~ key
      end
    end

    test "the Add form has no saved placeholder and no Clear box", %{lv: lv} do
      open_add(lv, "torznab")

      [input] =
        lv |> dialog_doc() |> LazyHTML.query("input[name='secrets[api_key]']") |> Enum.to_list()

      assert LazyHTML.attribute(input, "placeholder") in [[], [""]]
      refute has_dialog_element?(lv, "#indexer-form-clear-api-key")
    end

    test "is never rendered or assigned, after a change, a failed submit and a save",
         %{lv: lv, indexer: indexer} do
      keys = [stored_key(indexer), @key]
      open_edit(lv, indexer.id)
      change(lv, %{"secrets[api_key]" => @key, "indexer[name]" => "Typed"})
      assert form_params(lv, %{})["indexer"]["name"] == "Typed"
      refute_key_anywhere(lv, keys)

      submit(lv, %{"secrets[api_key]" => @key, "indexer[priority]" => "0"})
      assert has_dialog_element?(lv, "#indexer-form-priority-error")
      refute_key_anywhere(lv, keys)

      submit(lv, %{"secrets[api_key]" => @key, "indexer[priority]" => "3"})
      assert has_element?(lv, "#indexers-notice", "Typed saved.")
      refute_key_anywhere(lv, keys)
      assert stored_key(indexer) == @key
    end
  end

  describe "refusals" do
    setup %{conn: conn} do
      taken = indexer!(:newznab, "taken.example", %{name: "Taken"})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_add(lv, "newznab")
      %{lv: lv, taken: taken}
    end

    for {label, field, typed, message} <- [
          {"userinfo", "base-url", %{"indexer[base_url]" => "https://u:p@example.com"},
           "Remove the user name and password from the URL."},
          {"a query", "base-url", %{"indexer[base_url]" => "https://example.com?x=1"},
           "Remove the query, from the ? on, from the URL."},
          {"a fragment", "base-url", %{"indexer[base_url]" => "https://example.com#x"},
           "Remove the part from the # on from the URL."},
          {"a blank API path", "api-path", %{"indexer[api_path]" => ""},
           "Enter a path that starts with a single /, such as /api."},
          {"an API path with an authority", "api-path",
           %{"indexer[api_path]" => "//evil.example/api"},
           "Enter a path that starts with a single /, such as /api."},
          {"a credential in additional parameters", "additional-parameters",
           %{"indexer[additional_parameters]" => "&apikey=x"},
           "Put the API key in the API key field, not in additional parameters."},
          {"a credential as a PHP array in additional parameters", "additional-parameters",
           %{"indexer[additional_parameters]" => "&apikey[]=x"},
           "Put the API key in the API key field, not in additional parameters."},
          {"a taken name", "name", %{"indexer[name]" => "Taken"},
           "Another indexer already has this name."},
          {"priority 0", "priority", %{"indexer[priority]" => "0"},
           "Enter a whole number from 1 to 50."},
          {"priority 51", "priority", %{"indexer[priority]" => "51"},
           "Enter a whole number from 1 to 50."},
          {"a blank priority", "priority", %{"indexer[priority]" => ""},
           "Enter a whole number from 1 to 50."},
          {"a priority of spaces", "priority", %{"indexer[priority]" => "   "},
           "Enter a whole number from 1 to 50."}
        ] do
      @typed typed
      test "#{label} shows its message under its field and keeps the typed name", %{lv: lv} do
        typed = Map.merge(filled("Fresh"), @typed)
        submit(lv, typed)

        assert has_dialog_element?(lv, "#indexer-form-#{unquote(field)}-error", unquote(message))
        assert has_dialog_element?(lv, "#indexer-form-#{unquote(field)}[aria-invalid=true]")
        id = "indexer-form-#{unquote(field)}"
        assert_push_event(lv, "focus-invalid", %{id: ^id})
        assert form_params(lv, %{})["indexer"]["name"] == typed["indexer[name]"]
        assert [%{name: "Taken"}] = Indexers.list()
      end
    end

    test "a Torznab settings refusal goes to the messages above the fields" do
      # The Torznab form sends no settings, so no Torznab save gets this refusal today.
      assert CinderWeb.IndexerFormText.errors(
               %Ecto.Changeset{errors: [settings: {"is invalid", validation: :settings_keys}]},
               :torznab
             ) == %{form: ["Enter the parameters as &name=value pairs, such as &cat=2000."]}
    end
  end

  # #1697: a refused base URL, API path or additional parameters value can carry a credential,
  # so a refused submit empties that input; a change keeps what the admin types.
  describe "a refused credential" do
    @credential "SYNTH-cred-d41c3b"

    setup %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      %{indexer: indexer, lv: lv}
    end

    defp open(lv, :add, _indexer), do: open_add(lv, "newznab")
    defp open(lv, :edit, indexer), do: open_edit(lv, indexer.id)

    defp state(lv),
      do: inspect(:sys.get_state(lv.pid), limit: :infinity, printable_limit: :infinity)

    for mode <- [:add, :edit],
        {label, key, value, message} <- [
          {"base URL", "base_url", "https://u:#{@credential}@indexer.example",
           "Remove the user name and password from the URL."},
          {"API path", "api_path", "/api?apikey=#{@credential}",
           "Enter a path that starts with a single /, such as /api."},
          {"additional parameters", "additional_parameters", "&apikey=#{@credential}",
           "Put the API key in the API key field, not in additional parameters."},
          {"PHP array additional parameters", "additional_parameters", "&apikey[]=#{@credential}",
           "Put the API key in the API key field, not in additional parameters."}
        ] do
      @mode mode
      @key_name key
      @value value
      @message message
      test "#{mode}: a refused #{label} renders empty with its error and is held nowhere",
           %{indexer: indexer, lv: lv} do
        open(lv, @mode, indexer)
        id = "indexer-form-" <> String.replace(@key_name, "_", "-")
        typed = %{"indexer[name]" => "Typed name", "indexer[#{@key_name}]" => @value}

        change(lv, typed)
        # The controls: a change keeps the typed value in the form and in the assigns.
        assert form_params(lv, %{})["indexer"][@key_name] == @value
        assert state(lv) =~ @credential

        submit(lv, typed)

        assert has_dialog_element?(lv, "##{id}-error", @message)
        assert form_params(lv, %{})["indexer"][@key_name] == ""
        assert form_params(lv, %{})["indexer"]["name"] == "Typed name"
        refute render(lv) =~ @credential
        refute dialog(lv) =~ @credential
        refute state(lv) =~ @credential
        assert [%{name: "newznab a.example", base_url: "https://a.example"}] = Indexers.list()
      end
    end

    test "a save of an indexer deleted in another tab keeps no typed value",
         %{indexer: indexer, lv: lv} do
      open_edit(lv, indexer.id)
      typed = %{"indexer[base_url]" => "https://u:#{@credential}@indexer.example"}
      change(lv, typed)
      # The control: the change put the credential in the assigns.
      assert state(lv) =~ @credential

      :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      submit(lv, typed)

      assert has_dialog_element?(lv, "#indexer-form-deleted[role=alert]")
      refute state(lv) =~ @credential
      refute render(lv) =~ @credential
    end

    test "the next change keeps what the admin types into the emptied input", %{lv: lv} do
      open_add(lv, "newznab")
      refused = "https://u:#{@credential}@indexer.example"
      submit(lv, %{"indexer[name]" => "Typed name", "indexer[base_url]" => refused})
      assert form_params(lv, %{})["indexer"]["base_url"] == ""

      change(lv, %{"indexer[base_url]" => "https://retyped.example"})

      assert form_params(lv, %{})["indexer"]["base_url"] == "https://retyped.example"
      assert has_dialog_element?(lv, "#indexer-form-base-url-error")
    end

    test "a refusal of another field empties none", %{lv: lv} do
      open_add(lv, "newznab")

      typed = %{
        "indexer[name]" => "Typed name",
        "indexer[base_url]" => "https://typed.example",
        "indexer[api_path]" => "/typed/api",
        "indexer[additional_parameters]" => "&cat=5000",
        "indexer[priority]" => "0"
      }

      submit(lv, typed)

      assert has_dialog_element?(lv, "#indexer-form-priority-error")

      assert Map.take(
               form_params(lv, %{})["indexer"],
               ~w(base_url api_path additional_parameters)
             ) ==
               %{
                 "base_url" => "https://typed.example",
                 "api_path" => "/typed/api",
                 "additional_parameters" => "&cat=5000"
               }
    end
  end

  defp ciphertext(id), do: Cinder.Repo.get!(ConfiguredIndexer, id).secrets_ciphertext

  describe "secrets that do not decrypt" do
    test "the edit dialog asks to re-enter them, and a name-only save keeps the ciphertext",
         %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      :ok = undecryptable!(indexer)
      before = ciphertext(indexer.id)
      {:ok, lv, _html} = live(conn, ~p"/settings")

      open_edit(lv, indexer.id)

      assert has_dialog_element?(
               lv,
               "#indexer-form-unreadable[role=alert]",
               "This indexer's saved secrets can't be decrypted. Type every secret again, or tick its Clear box, before you save a secret."
             )

      assert has_dialog_element?(lv, "#indexer-form-clear-api-key")
      submit(lv, %{"indexer[name]" => "Renamed"})

      assert has_element?(lv, "#indexers-notice", "Renamed saved.")
      assert [%{name: "Renamed"}] = Indexers.list()
      assert ciphertext(indexer.id) == before
    end

    test "a readable indexer's edit shows no such alert", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_edit(lv, indexer.id)
      assert has_dialog_element?(lv, "#indexer-form-name")
      refute has_dialog_element?(lv, "#indexer-form-unreadable")
    end
  end

  describe "races" do
    setup %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_edit(lv, indexer.id)
      %{indexer: indexer, lv: lv}
    end

    test "a save on an older lock_version says the indexer changed and keeps the typed name",
         %{indexer: indexer, lv: lv} do
      {:ok, _row} = Indexers.update(nil, indexer.id, indexer.lock_version, %{name: "Other tab"})

      submit(lv, %{"indexer[name]" => "Mine", "indexer[priority]" => "9"})

      assert has_dialog_element?(
               lv,
               "#indexer-form-stale[role=alert]",
               "This indexer changed in another tab: reload it before saving."
             )

      assert form_params(lv, %{})["indexer"]["name"] == "Mine"
      assert [%{name: "Other tab", priority: 25}] = Indexers.list()
      # The stale line is an alert; no field was refused, so focus stays where it was.
      refute_push_event(lv, "focus-invalid", %{})
    end

    test "an Edit opened after a delete in another tab says so", %{conn: conn} do
      indexer = indexer!(:newznab, "b.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      open_edit(lv, indexer.id)

      assert has_dialog_element?(
               lv,
               "#indexer-form-deleted",
               "This indexer was deleted in another tab."
             )

      refute has_dialog_element?(lv, "#indexer-form")
    end
  end

  describe "through Prowlarr" do
    @prowlarr "https://media.example.com/prowlarr"
    @text "Searched through Prowlarr: Prowlarr drops results that have no size or no categories, and dates undated results now."

    setup do
      ConfigCase.put_config(Prowlarr, base_url: @prowlarr)
      :ok
    end

    test "the text follows the typed base URL and API path", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_add(lv, "torznab")
      refute has_dialog_element?(lv, "#indexer-form-through-prowlarr")

      change(lv, %{"indexer[base_url]" => @prowlarr <> "/", "indexer[api_path]" => "/12/api"})
      assert has_dialog_element?(lv, "#indexer-form-through-prowlarr", @text)

      change(lv, %{"indexer[base_url]" => @prowlarr, "indexer[api_path]" => "/api"})
      refute has_dialog_element?(lv, "#indexer-form-through-prowlarr")

      change(lv, %{
        "indexer[base_url]" => "https://other.example",
        "indexer[api_path]" => "/12/api"
      })

      refute has_dialog_element?(lv, "#indexer-form-through-prowlarr")
    end
  end

  describe "logs" do
    setup do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "Phoenix.Logger filters the whole secrets map" do
      assert Phoenix.Logger.filter_values(%{"secrets" => %{"api_key" => "SYNTH"}}) ==
               %{"secrets" => "[FILTERED]"}
    end

    test "the change and save events log no credential typed into those three fields",
         %{conn: conn} do
      credential = "SYNTH-cred-0e7a52"
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_add(lv, "newznab")

      typed = %{
        "indexer[name]" => "Logged name",
        "indexer[base_url]" => "https://u:#{credential}@indexer.example",
        "indexer[api_path]" => "/api?apikey=#{credential}",
        "indexer[additional_parameters]" => "&apikey=#{credential}"
      }

      log =
        capture_log([level: :debug], fn ->
          change(lv, typed)
          submit(lv, typed)
        end)

      assert log =~ ~s(HANDLE EVENT "change")
      assert log =~ ~s(HANDLE EVENT "save")
      assert log =~ "Logged name"

      for key <- ~w(base_url api_path additional_parameters),
          do: assert(log =~ ~s("#{key}" => "[FILTERED]"))

      refute log =~ credential
      assert has_dialog_element?(lv, "#indexer-form-base-url-error")
      assert Indexers.list() == []
    end

    test "the change and save events log the form without the key", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      open_add(lv, "newznab")

      log =
        capture_log([level: :debug], fn ->
          change(lv, filled("Logged"))
          submit(lv, filled("Logged"))
        end)

      assert log =~ ~s(HANDLE EVENT "change")
      assert log =~ ~s(HANDLE EVENT "save")
      assert log =~ "Logged"
      assert log =~ ~s("secrets" => "[FILTERED]")
      refute log =~ @key
      assert [%{name: "Logged"}] = Indexers.list()
    end

    test "a payload of any other shape raises nothing and logs no key", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      key = stored_key(indexer)
      {:ok, lv, _html} = live(conn, ~p"/settings")

      # A save whose `indexer` or `secrets` is not a map changes nothing and keeps the dialog.
      ignored = [
        %{"indexer" => "x", "secrets" => @key},
        %{"indexer" => ["x"], "secrets" => [@key]},
        %{"indexer" => %{"name" => "Forged"}, "secrets" => "x"},
        %{"secrets" => %{"api_key" => @key}},
        %{}
      ]

      # A save with both maps drops each value that is not text, and each unknown key, and saves
      # the rest as opened. The test encodes a payload as a query, which drops an empty map.
      saved = [
        %{"indexer" => %{"other" => "x"}, "secrets" => %{"api_key" => %{"x" => @key}}},
        %{
          "indexer" => %{"name" => %{"x" => "y"}, "priority" => ["1"]},
          "secrets" => %{"api_key" => [@key], "clear_api_key" => %{"x" => @key}, "other" => @key}
        }
      ]

      log =
        capture_log([level: :debug], fn ->
          for payload <- ignored do
            open_edit(lv, indexer.id)
            lv |> target() |> render_submit("change", payload)
            lv |> target() |> render_submit("save", payload)
            assert has_element?(lv, "#indexer-dialog")
            refute has_dialog_element?(lv, "#indexer-form-stale")
          end

          for payload <- saved do
            open_edit(lv, indexer.id)
            lv |> target() |> render_submit("change", payload)
            lv |> target() |> render_submit("save", payload)
            refute has_element?(lv, "#indexer-dialog")
          end
        end)

      assert Process.alive?(lv.pid)
      assert log =~ ~s(HANDLE EVENT "save")
      refute log =~ @key
      refute render(lv) =~ @key

      assert [%{name: "newznab a.example", priority: 25, lock_version: lock_version}] =
               Indexers.list()

      assert lock_version == indexer.lock_version + length(saved)
      assert stored_key(indexer) == key
    end
  end

  describe "forged events" do
    test "an unknown type, an id with no row and a non-map payload change nothing",
         %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{})
      {:ok, lv, _html} = live(conn, ~p"/settings")

      for raw <- ["abc", "#{indexer.id}x", "999999", 7, nil],
          do: lv |> target() |> render_click("open_edit", %{"id" => raw})

      lv |> target() |> render_click("open_edit", %{})
      refute has_element?(lv, "#indexer-dialog")

      for event <- ~w(change save back pick search),
          do: lv |> target() |> render_click(event, %{"type" => "newznab"})

      refute has_element?(lv, "#indexer-dialog")

      lv |> element("#indexers-add") |> render_click()

      for type <- ["cardigann", "x", 1, nil],
          do: lv |> target() |> render_click("pick", %{"type" => type})

      lv |> target() |> render_click("search", %{"query" => ["x"]})
      assert has_dialog_element?(lv, "#indexer-kind-newznab")
      assert has_dialog_element?(lv, "#indexer-kind-torznab")
      refute has_dialog_element?(lv, "#indexer-form")
      assert [%{name: "newznab a.example"}] = Indexers.list()
    end
  end
end
