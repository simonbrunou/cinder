defmodule CinderWeb.SetupLiveTest do
  # async: false — the wizard saves config (mutating global env) and tests services.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox
  import Cinder.NewznabFixtures, only: [indexer!: 2]
  import Cinder.TestRunnerHelpers

  alias Cinder.Acquisition.IndexerSource
  alias Cinder.Acquisition.IndexerSource.{Native, Prowlarr}
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerState, IndexerStatus, TestRunner}
  alias Cinder.{ConfigCase, Indexers, Settings}

  setup :set_mox_global
  setup :reset_cinder_env

  @coverage "No usable indexer uses the same protocol as a working download client."

  # Stubs every service green. Submitting the setup form saves a choice for the media server,
  # for each download protocol and for the indexer source (the form sends every select's value),
  # which wires the real Jellyfin, qBittorrent, SABnzbd and Prowlarr clients: their health runs
  # through the Req.Test stubs below. TMDB and the library roots stay on their Mox mocks, and the
  # indexer and client mocks answer only before the first save. Each setup target's probe calls
  # `answer` once, on a call its health check makes exactly once, and fails when `answer` returns
  # an error.
  defp stub_all_services_ok(answer \\ fn -> :ok end) do
    stub(Cinder.Catalog.TMDBMock, :health, answer)
    stub(Cinder.Acquisition.IndexerMock, :health, answer)
    stub(Cinder.Download.ClientMock, :health, answer)
    stub(Cinder.Download.SabnzbdClientMock, :health, answer)
    stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> answer.() end)
    stub(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)

    Req.Test.stub(Cinder.QBittorrentStub, fn conn ->
      case conn.request_path do
        "/api/v2/auth/login" ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "SID=testsid; path=/")
          |> Req.Test.text("Ok.")

        "/api/v2/app/webapiVersion" ->
          reply(conn, answer, &Req.Test.text(&1, "2.8.5"))
      end
    end)

    Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
      case conn.params["mode"] do
        "queue" ->
          reply(conn, answer, &Req.Test.json(&1, %{"queue" => %{"slots" => []}}))

        "get_config" ->
          Req.Test.json(conn, %{"config" => %{"misc" => %{}}})
      end
    end)

    Req.Test.stub(Cinder.JellyfinStub, fn conn ->
      reply(conn, answer, &Req.Test.json(&1, %{}))
    end)

    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      reply(conn, answer, &Req.Test.json(&1, []))
    end)
  end

  # Sends the canned response once `answer` returns `:ok`, and a 503 when it returns an error.
  defp reply(conn, answer, respond) do
    case answer.() do
      :ok -> respond.(conn)
      {:error, reason} -> Plug.Conn.send_resp(conn, 503, inspect(reason))
    end
  end

  # Enables qBittorrent + Jellyfin and searches through Prowlarr, so the loop can validate green.
  @valid_params %{
    "torrent_client" => "qbittorrent",
    "media_server_type" => "jellyfin",
    "indexer_source" => "prowlarr"
  }
  # Book/audiobook roots have no env bootstrap (`Cinder.Settings`'s one-time bootstrap snapshot
  # is cached in `:persistent_term` at first read and never refreshed mid-suite, so mutating
  # `Application.put_env(:cinder, :books_library_path, ...)` inside a test is unreliable — the
  # cache may already be frozen at `nil`/`[]` from an earlier, unrelated test). Submitting these
  # through the form instead persists a real `Cinder.Settings` DB row, which
  # `apply_kind_config/2` always reads in preference to the cached bootstrap fallback — the same
  # path a real operator's wizard submission takes.
  @valid_params_with_books Map.merge(@valid_params, %{
                             "books_library_path" => "/tmp/cinder-test-books-library",
                             "audiobooks_library_path" => "/tmp/cinder-test-audiobooks-library"
                           })

  test "an admin validates services and finishes setup", %{conn: conn} do
    admin = Cinder.AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, admin)
    stub_all_services_ok()

    {:ok, lv, _html} = live(conn, ~p"/setup")

    lv |> form("#setup-form", @valid_params_with_books) |> render_submit()
    assert has_element?(lv, "#finish-setup:not([disabled])")

    lv |> element("#finish-setup") |> render_click()
    assert Cinder.Settings.setup_complete?()
  end

  test "a download group whose every client failed reads as none reachable", %{conn: conn} do
    admin = Cinder.AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, admin)
    stub_all_services_ok()
    stub(Cinder.Download.ClientMock, :health, fn -> {:error, :econnrefused} end)
    stub(Cinder.Download.SabnzbdClientMock, :health, fn -> {:error, :econnrefused} end)
    Req.Test.stub(Cinder.QBittorrentStub, &Req.Test.transport_error(&1, :econnrefused))
    Req.Test.stub(Cinder.SabnzbdStub, &Req.Test.transport_error(&1, :econnrefused))

    {:ok, lv, _html} = live(conn, ~p"/setup")
    lv |> form("#setup-form", @valid_params_with_books) |> render_submit()

    assert has_element?(lv, "#setup-check-group-download", "None reachable")
    assert has_element?(lv, "#finish-setup[disabled]")
  end

  test "a Test event for an id no probe target has changes nothing", %{conn: conn} do
    admin = Cinder.AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, admin)

    {:ok, lv, _html} = live(conn, ~p"/setup")
    before = render(lv)

    for forged <- ["nope", %{"x" => 1}] do
      render_hook(lv, "test", %{"target" => forged})
      assert render(lv) == before
    end

    refute has_element?(lv, "#finish-setup:not([disabled])")
  end

  test "invalid setup preserves safe values and opens, describes, and focuses the field", %{
    conn: conn
  } do
    admin = Cinder.AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, admin)

    {:ok, lv, _html} = live(conn, ~p"/setup")

    html =
      lv
      |> form("#setup-form", %{
        "prowlarr_url" => "http://typed:9696",
        "movies_min_size" => "wrong",
        "tmdb_token" => "must-never-echo",
        "media_server_type" => "jellyfin"
      })
      |> render_submit()

    assert has_element?(lv, "#settings-group-releases[open]")
    assert has_element?(lv, ~s|#prowlarr_url[value="http://typed:9696"]|)
    assert has_element?(lv, ~s|#movies_min_size[value="wrong"][aria-invalid="true"]|)
    assert has_element?(lv, "#movies_min_size-error")
    refute html =~ "must-never-echo"
    flash = lv |> element("#flash-error") |> render()
    refute flash =~ "movies_min_size"
    assert flash =~ "Movies: Min size (GB)"
    assert_push_event(lv, "focus-invalid", %{id: "movies_min_size"})
  end

  # `validate` is the other caller of Settings.save_form/1, which reaches into the payload's
  # VALUES — String.trim/1 and String.split/2 both raise on a non-binary, past the point where
  # the clause matched and so past the catch-all. First-run-only, but same admin threat model.
  test "a forged validate payload is ignored rather than crashing the wizard", %{conn: conn} do
    admin = Cinder.AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, admin)

    {:ok, lv, _html} = live(conn, ~p"/setup")
    prowlarr_before = Cinder.Settings.get("prowlarr_url")

    assert render_hook(lv, "validate", ["forged"])

    for forged <- [%{"forged" => true}, ["x"], 7] do
      assert render_hook(lv, "validate", %{"tv_max_size" => forged})
      assert render_hook(lv, "validate", %{"import_roots" => forged})
      assert render_hook(lv, "validate", %{"prowlarr_url" => forged})
    end

    assert Process.alive?(lv.pid)
    assert Cinder.Settings.get("prowlarr_url") == prowlarr_before
  end

  test "non-admins cannot reach /setup", %{conn: conn} do
    user = Cinder.AccountsFixtures.user_fixture()
    conn = log_in_user(conn, user)
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/setup")
  end

  describe "the Indexers step" do
    # #1689: with no stored source and no Prowlarr env var, a fresh install preselects Built-in,
    # and a Save & validate that leaves the select alone stores it.
    test "preselects Built-in on a fresh install, and an untouched select saves it",
         %{conn: conn} do
      ConfigCase.put_prowlarr_env(nil, nil)
      conn = log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())
      stub_all_services_ok()
      {:ok, lv, _html} = live(conn, ~p"/setup")

      assert has_element?(lv, ~s(#indexer_source option[value="native"][selected]), "Built-in")
      refute has_element?(lv, ~s(#indexer_source option[value="prowlarr"][selected]))

      lv
      |> form("#setup-form", Map.delete(@valid_params_with_books, "indexer_source"))
      |> render_submit()

      assert Cinder.Repo.get_by!(Cinder.Settings.Setting, key: "indexer_source").value ==
               "native"
    end

    test "Save & validate stores Built-in with no working indexer, and refuses nothing",
         %{conn: conn} do
      conn = log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())
      stub_all_services_ok()
      {:ok, lv, _html} = live(conn, ~p"/setup")

      validate(lv, "native")

      assert Settings.indexer_source() == "native"
      assert has_element?(lv, ~s|#setup-form[data-form-revision="1"]|)
      refute has_element?(lv, "#flash-error")
      refute has_element?(lv, "#indexer_source-error")
      assert has_element?(lv, "#setup-check-indexer .hero-x-circle")
      assert has_element?(lv, "#setup-check-indexer .text-error", "No indexer added")
      assert has_element?(lv, "#finish-setup[disabled]")
    end
  end

  describe "on Built-in" do
    @now ~U[2026-11-26 12:00:00Z]
    @key "SYNTH-key-setup-1663"

    setup %{conn: conn} do
      ConfigCase.put_env(Native, clock: fn -> @now end)
      block_tests()
      stop_tests_on_exit()
      :ok = TestRunner.subscribe()
      stub_all_services_ok()
      %{conn: log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())}
    end

    test "Test-on-save of the first indexer unlocks Finish, and disabling it locks it again",
         %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")
      assert has_element?(lv, "#finish-setup[disabled]")

      add_indexer(lv, "Usenet One")
      assert [%{id: id}] = Indexers.list()
      assert_receive {:test_started, task_pid, ^id}
      # The Test still runs: nothing passes yet.
      render(lv)
      assert has_element?(lv, "#finish-setup[disabled]")

      answer(task_pid, :test_success)
      eventually(fn -> has_element?(lv, "#finish-setup:not([disabled])") end)
      assert has_element?(lv, "#setup-check-indexer .hero-check-circle.text-success")

      lv |> element("#indexer-#{id}-enabled") |> render_click()
      assert has_element?(lv, "#finish-setup[disabled]")
      assert has_element?(lv, "#setup-check-indexer .text-error", "No indexer is enabled")

      render_hook(lv, "finish", %{})
      refute Settings.setup_complete?()
    end

    # The badge shows once a save or a Test checked the indexers on this page.
    test "an indexer change shows no Indexers check before one ran on the page", %{conn: conn} do
      {:ok, saved, _html} = live(conn, ~p"/setup")
      validate(saved, "native")
      assert IndexerSource.configured() == Native
      assert has_element?(saved, "#test-target-indexer ~ .badge")

      {:ok, lv, _html} = live(conn, ~p"/setup")
      send(lv.pid, {CinderWeb.IndexersComponent, :indexers_changed})
      assert has_element?(lv, "#setup-check-indexer .text-error", "No indexer added")
      refute has_element?(lv, "#test-target-indexer ~ .badge")
    end

    test "a refused save starts no Test and leaves Finish locked", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")

      add_indexer(lv, "Broken", %{"base_url" => "not a url"})
      assert Indexers.list() == []
      assert TestRunner.running() == MapSet.new()
      refute_received {:test_started, _task_pid, _id}
      assert has_element?(lv, "#finish-setup[disabled]")
    end

    test "a Test that ends after a newer edit does not unlock Finish", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")
      add_indexer(lv, "Usenet One")
      assert [%{id: id}] = Indexers.list()
      assert_receive {:test_started, task_pid, ^id}

      # The edit raises `config_version` while the Test runs, so its answer is dropped.
      lv |> element("#indexer-#{id}-edit") |> render_click()
      save_dialog(lv, %{"base_url" => "https://moved.example"})
      assert [%{config_version: 2}] = Indexers.list()

      answer(task_pid, :test_success)
      assert_receive {TestRunner, :finished, ^id, {:error, :dropped}}
      eventually(fn -> has_element?(lv, "#indexers-notice", "stored nothing") end)
      # The table sent its host notice before it showed that result, so this render comes after
      # the host's recompute.
      render(lv)
      assert has_element?(lv, "#finish-setup[disabled]")
      assert has_element?(lv, "#setup-check-indexer .hero-x-circle")
    end

    test "an import whose created indexer's Test passes unlocks Finish with no other click",
         %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")
      assert has_element?(lv, "#finish-setup[disabled]")

      import_from_prowlarr(lv, Cinder.ProwlarrApiFixtures.newznab(1, name: "Imported"), %{
        "secrets[1][api_key]" => @key
      })

      assert [%{id: id, enabled: true}] = Indexers.list()
      assert_receive {:test_started, task_pid, ^id}
      answer(task_pid, :test_success)
      eventually(fn -> has_element?(lv, "#finish-setup:not([disabled])") end)
      assert has_element?(lv, "#setup-check-indexer .hero-check-circle.text-success")
    end

    # An indexer created disabled starts no Test, so only the import's own notice to the host
    # moves the gate's line off "No indexer added".
    test "an import tells the host, which reads the gate again", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")
      assert has_element?(lv, "#setup-check-indexer .text-error", "No indexer added")

      import_from_prowlarr(lv, Cinder.ProwlarrApiFixtures.newznab(1, name: "Imported"), %{})

      assert [%{enabled: false}] = Indexers.list()
      refute_received {:test_started, _task_pid, _id}
      render(lv)
      assert has_element?(lv, "#setup-check-indexer .text-error", "No indexer is enabled")
      assert has_element?(lv, "#finish-setup[disabled]")
    end

    test "the import button opens its dialog outside the setup form", %{conn: conn} do
      ConfigCase.put_config(Prowlarr, base_url: "https://prowlarr.example", api_key: "k")
      Cinder.ProwlarrApiFixtures.stub_api([Cinder.ProwlarrApiFixtures.newznab(1)])
      {:ok, lv, _html} = live(conn, ~p"/setup")

      assert has_element?(
               lv,
               "#setup-form #settings-group-indexer #indexers #indexers-import",
               "Import from Prowlarr"
             )

      lv |> element("#indexers-import") |> render_click()
      render_async(lv)
      refute has_element?(lv, "#setup-form #indexer-import-form")
      assert lv |> element("#indexer-dialog") |> render() =~ ~s(id="indexer-import-form")
    end

    test "a never-checked indexer does not pass", %{conn: conn} do
      indexer!(:newznab, "nzb.example")
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")

      assert has_element?(lv, "#finish-setup[disabled]")
      assert has_element?(lv, "#setup-check-indexer .hero-x-circle")
    end

    test "a Usenet indexer with only the torrent client working keeps Finish locked",
         %{conn: conn} do
      usable!(:newznab, "nzb.example")
      Req.Test.stub(Cinder.SabnzbdStub, &Req.Test.transport_error(&1, :econnrefused))
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")

      assert has_element?(lv, "#setup-check-group-download .hero-check-circle")
      assert has_element?(lv, "#setup-check-indexer .hero-x-circle")
      assert has_element?(lv, "#setup-check-indexer .text-error", @coverage)
      # The Indexers Test badge shows the requirement the row shows, not the source's health.
      assert has_element?(lv, "#test-reason-indexer.text-error", @coverage)
      refute has_element?(lv, "#test-target-indexer ~ .badge-success")
      assert has_element?(lv, "#finish-setup[disabled]")
    end

    test "a limit that ends while the page is open locks Finish", %{conn: conn} do
      indexer!(:newznab, "nzb.example") |> record!({:limit, DateTime.add(@now, 600)})
      [%{state: {:limit_backoff, until}}] = IndexerState.list(@now)
      # The table reads its rows again just past the limit's end, from a real timer: the page
      # opens one second before that end.
      ConfigCase.put_env(Native, clock: fn -> DateTime.add(until, -1) end)
      {:ok, lv, _html} = live(conn, ~p"/setup")
      validate(lv, "native")
      assert has_element?(lv, "#finish-setup:not([disabled])")

      ConfigCase.put_env(Native, clock: fn -> DateTime.add(until, 1) end)
      eventually(fn -> has_element?(lv, "#finish-setup[disabled]") end)
      assert has_element?(lv, "#setup-check-indexer .hero-x-circle")
    end
  end

  test "the SABnzbd Test button shows its warning yellow, in its badge and the download row",
       %{conn: conn} do
    conn = log_in_user(conn, Cinder.AccountsFixtures.admin_fixture())
    stub_all_services_ok()
    {:ok, lv, _html} = live(conn, ~p"/setup")
    validate(lv, "prowlarr")
    assert has_element?(lv, "#setup-check-group-download .hero-check-circle")

    stub_sabnzbd_warning()
    lv |> element("#test-target-usenet") |> render_click()

    assert has_element?(lv, "#test-reason-usenet.text-warning", "Folder name limit is 60")
    assert has_element?(lv, "#setup-check-group-download .hero-exclamation-triangle.text-warning")
    assert has_element?(lv, "#finish-setup:not([disabled])")
  end

  # SABnzbd answers its queue and reports a folder name limit too short for Cinder's job names:
  # its check passes with a warning.
  defp stub_sabnzbd_warning do
    Req.Test.stub(Cinder.SabnzbdStub, fn conn ->
      case conn.params["mode"] do
        "queue" ->
          Req.Test.json(conn, %{"queue" => %{"slots" => []}})

        "get_config" ->
          Req.Test.json(conn, %{"config" => %{"misc" => %{"folder_max_length" => 60}}})
      end
    end)
  end

  defp validate(lv, source) do
    lv
    |> form("#setup-form", Map.put(@valid_params_with_books, "indexer_source", source))
    |> render_submit()
  end

  defp usable!(type, host), do: indexer!(type, host) |> record!(:success)

  defp record!(indexer, answer) do
    assert IndexerStatus.record(indexer, answer, @now) in [:written, :unchanged]
    indexer
  end

  # Adds a Newznab indexer through the Add dialog: its form starts with the default API path,
  # priority and enabled box, which a save merges under the typed values.
  defp add_indexer(lv, name, typed \\ %{}) do
    lv |> element("#indexers-add") |> render_click()
    lv |> with_target("#indexers") |> render_click("pick", %{"type" => "newznab"})

    save_dialog(
      lv,
      Map.merge(
        %{
          "name" => name,
          "base_url" => "https://#{String.downcase(name) |> String.replace(" ", "-")}.example"
        },
        typed
      ),
      %{"api_key" => @key}
    )
  end

  # Imports `indexer` from a Prowlarr the test stubs, through the import dialog, its row ticked
  # under Prowlarr's name with the `typed` secrets params.
  defp import_from_prowlarr(lv, indexer, typed) do
    ConfigCase.put_config(Prowlarr, base_url: "https://prowlarr.example", api_key: "stored-key")
    Cinder.ProwlarrApiFixtures.stub_api([indexer])
    lv |> element("#indexers-import") |> render_click()
    render_async(lv)

    rows = %{"1" => %{"ticked" => "true", "name" => indexer["name"]}}

    secrets =
      for {"secrets[1][api_key]", key} <- typed, into: %{}, do: {"1", %{"api_key" => key}}

    params =
      if secrets == %{}, do: %{"rows" => rows}, else: %{"rows" => rows, "secrets" => secrets}

    lv |> with_target("#indexers") |> render_submit("import_submit", params)
    render_async(lv)
  end

  # The secrets map always holds a key: an empty map would leave the payload (testing.md).
  defp save_dialog(lv, typed, secrets \\ %{"unused" => ""}) do
    lv
    |> with_target("#indexers")
    |> render_submit("save", %{"indexer" => typed, "secrets" => secrets})
  end

  # Polls until `check` holds, up to 5 s: a runner message reaches the page, the component and the
  # page again in turn.
  defp eventually(check, rounds \\ 250) do
    cond do
      check.() ->
        :ok

      rounds == 0 ->
        flunk("the page never matched")

      true ->
        Process.sleep(20)
        eventually(check, rounds - 1)
    end
  end
end
