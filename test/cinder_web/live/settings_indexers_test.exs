defmodule CinderWeb.SettingsIndexersTest do
  # The indexers table in the Indexers group of /settings (#1660, #1625 points 1, 3, 11 and 12).
  # The rows read `IndexerState.list/1` with Native's clock pinned, and each Test runs the real
  # `Native.test_indexer/1` through `TestRunner` with the Newznab type on `IndexerAdapterMock`,
  # whose stub blocks until the test answers (`Cinder.TestRunnerHelpers`).
  #
  # Not async: the runner, its supervisor, Native's clock and the adapter map are app-wide, and
  # the LiveView and the Test tasks reach the database through the shared sandbox.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Cinder.NewznabFixtures, only: [indexer!: 2, indexer!: 3, undecryptable!: 1]
  import Cinder.TestRunnerHelpers

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerState, IndexerStatus, TestRunner}
  alias Cinder.Audit.AdminAudit
  alias Cinder.{ConfigCase, DefinitionFixtures}
  alias Cinder.Indexers
  alias Cinder.Indexers.Definitions

  @now ~U[2026-11-26 12:00:00Z]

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

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  defp record!(indexer, answers) do
    for {answer, seconds} <- answers do
      assert IndexerStatus.record(indexer, answer, at(seconds)) in [:written, :unchanged]
    end

    indexer
  end

  defp disable!(indexer) do
    {:ok, row} = Indexers.set_enabled(nil, indexer.id, indexer.lock_version, false)
    row
  end

  defp entry(id), do: Enum.find(IndexerState.list(@now), &(&1.id == id))

  # Polls until `check` holds, up to 5 s: a runner message reaches the page and the test process
  # in no fixed order, so a render right after the test's own copy can come before the page's.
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

  defp click(lv, selector), do: lv |> element(selector) |> render_click()

  # The ids of the table's rows, top to bottom.
  defp row_ids(lv) do
    html = lv |> element("#indexers tbody") |> render()
    for [_match, id] <- Regex.scan(~r/\sid="indexer-(\d+)"/, html), do: String.to_integer(id)
  end

  describe "the rows" do
    # #1668's definition states, built as `Cinder.HealthTest` builds them.
    test "a Cardigann definition that no longer loads reads red, a held update yellow, each with its detail",
         %{conn: conn} do
      ConfigCase.put_env(:indexer_adapters, %{
        newznab: IndexerAdapterMock,
        cardigann: Cinder.Acquisition.Indexer.Cardigann
      })

      base = DefinitionFixtures.definition()
      DefinitionFixtures.mirror!(base)
      broken = DefinitionFixtures.cardigann!(base)
      :written = IndexerStatus.record(broken, :success, @now)
      :ok = Definitions.store_results([{DefinitionFixtures.blob_sha(base), {:error, :not_utf8}}])
      assert {:definition_no_longer_loads, :not_utf8} = entry(broken.id).state

      {:ok, lv, _html} = live(conn, ~p"/settings")
      assert has_element?(lv, "#indexer-#{broken.id}-badge.badge-error", "Needs attention")
      assert has_element?(lv, "#indexer-#{broken.id}", "Cardigann")

      assert has_element?(
               lv,
               "#indexer-#{broken.id}-detail",
               "Running copy no longer loads on this build"
             )

      :ok = Indexers.delete(nil, broken.id, broken.lock_version)
      second = DefinitionFixtures.definition("tracker", %{"name" => "Second"})
      DefinitionFixtures.mirror!(second)
      held = DefinitionFixtures.cardigann!(second, %{"password" => "hunter2"})
      :written = IndexerStatus.record(held, :success, @now)
      DefinitionFixtures.mirror!(DefinitionFixtures.failing("held"))
      assert {:definition_update_held, :fails, _at} = entry(held.id).state

      {:ok, lv, _html} = live(conn, ~p"/settings")
      assert has_element?(lv, "#indexer-#{held.id}-badge.badge-warning", "Warning")

      assert has_element?(
               lv,
               "#indexer-#{held.id}-detail",
               "Definition update held: the new copy fails to load"
             )
    end

    # Each read patches the kept rows in place, so the new row and the new order have to land
    # where the priority puts them.
    test "the next read puts a row added elsewhere in its place, and follows a new priority",
         %{conn: conn} do
      alpha = indexer!(:newznab, "a.example", %{name: "Alpha", priority: 10})
      charlie = indexer!(:newznab, "c.example", %{name: "Charlie", priority: 30})
      {:ok, lv, _html} = live(conn, ~p"/settings")
      assert row_ids(lv) == [alpha.id, charlie.id]

      bravo = indexer!(:newznab, "b.example", %{name: "Bravo", priority: 20})
      click(lv, "#indexer-#{alpha.id}-enabled")
      assert row_ids(lv) == [alpha.id, bravo.id, charlie.id]

      {:ok, _row} = Indexers.update(nil, charlie.id, charlie.lock_version, %{priority: 5})
      click(lv, "#indexer-#{alpha.id}-enabled")
      assert row_ids(lv) == [charlie.id, alpha.id, bravo.id]
    end

    test "a usable indexer reads OK in green and its last Test in the household's time",
         %{conn: conn} do
      ConfigCase.put_env(:household_timezone, "Europe/Paris")
      indexer = indexer!(:newznab, "a.example")
      {:written, _} = IndexerStatus.record_test(indexer, :test_success, at(-3_600))
      earlier = indexer!(:newznab, "b.example")
      {:written, _} = IndexerStatus.record_test(earlier, {:http_status, 503}, at(-86_400))

      {:ok, lv, _html} = live(conn, ~p"/settings")

      assert has_element?(lv, "#indexer-#{indexer.id}-badge.badge-success", "OK")
      assert has_element?(lv, "#indexer-#{indexer.id}-last-test", "Last Test: worked at 12:00")

      assert has_element?(
               lv,
               "#indexer-#{earlier.id}-last-test",
               "Last Test: HTTP 503 on Nov 25 at 13:00"
             )
    end

    # #1779: the detail line names the Test, so the row shows no second line for it. After an
    # edit the Test is from other settings: the row asks for a Test and shows the old one below.
    test "a Test answered with a query error shows in the detail line alone", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      id = indexer.id
      usable = indexer!(:newznab, "b.example")
      {:written, _} = IndexerStatus.record_test(usable, :test_success, @now)
      {:ok, lv, _html} = live(conn, ~p"/settings")

      click(lv, "#indexer-#{id}-test")
      assert_receive {:test_started, task_pid, ^id}
      answer(task_pid, {:query_error, 201})
      assert_receive {TestRunner, :finished, ^id, _result}

      line = "Not answered yet. Last Test at 12:00: Query refused (code 201)"
      eventually(fn -> has_element?(lv, "#indexer-#{id}-detail", line) end)
      assert has_element?(lv, "#indexer-#{id}-badge.badge-warning")
      refute has_element?(lv, "#indexer-#{id}-last-test")
      assert has_element?(lv, "#indexer-#{usable.id}-last-test", "Last Test: worked at 12:00")

      {:ok, _edited} = Indexers.update(nil, id, indexer.lock_version, %{api_path: "/v2"})
      {:ok, lv, _html} = live(conn, ~p"/settings")

      assert has_element?(lv, "#indexer-#{id}-detail", "Not checked yet: press Test in Settings")

      assert has_element?(
               lv,
               "#indexer-#{id}-last-test",
               "Last Test: Query refused (code 201) at 12:00"
             )
    end

    test "an indexer whose secrets do not decrypt says so and cannot be tested", %{conn: conn} do
      locked = indexer!(:newznab, "locked.example")
      :ok = undecryptable!(locked)
      off = indexer!(:newznab, "off.example") |> disable!()
      off_locked = indexer!(:newznab, "off-locked.example")
      :ok = undecryptable!(off_locked)
      disable!(off_locked)

      {:ok, lv, _html} = live(conn, ~p"/settings")

      assert has_element?(
               lv,
               "#indexer-#{locked.id}-detail",
               "Credentials can't be decrypted: re-enter them"
             )

      assert has_element?(lv, "#indexer-#{locked.id}-badge.badge-error", "Needs attention")
      assert has_element?(lv, "#indexer-#{locked.id}-test[disabled]")
      assert has_element?(lv, "#indexer-#{off_locked.id}-test[disabled]")
      assert has_element?(lv, "#indexer-#{off.id}-test")
      refute has_element?(lv, "#indexer-#{off.id}-test[disabled]")

      # A disabled row reads Disabled, and says why its Test is greyed out when the secrets do
      # not decrypt; a disabled row with good secrets shows no detail.
      assert has_element?(lv, "#indexer-#{off_locked.id}-badge", "Disabled")

      assert has_element?(
               lv,
               "#indexer-#{off_locked.id}-detail",
               "Credentials can't be decrypted: re-enter them"
             )

      refute has_element?(lv, "#indexer-#{off.id}-detail")

      # A forged click on the locked row starts no Test either.
      lv |> with_target("#indexers") |> render_click("test", %{"id" => to_string(locked.id)})
      assert TestRunner.running() == MapSet.new()
    end
  end

  describe "the enable switch" do
    test "a save the store refuses says it could not be saved", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      {:ok, lv, _html} = live(conn, ~p"/settings")

      # Another tab's edit leaves this page's lock_version stale.
      {:ok, _row} = Indexers.update(nil, indexer.id, indexer.lock_version, %{priority: 30})
      click(lv, "#indexer-#{indexer.id}-enabled")

      assert has_element?(
               lv,
               "#indexers-notice",
               "Alpha could not be saved. Reload the page."
             )

      assert [%{enabled: true}] = Indexers.list()
    end
  end

  describe "the Test button" do
    test "a runner restart during a Test says the Test did not finish", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      id = indexer.id
      {:ok, lv, _html} = live(conn, ~p"/settings")
      click(lv, "#indexer-#{id}-test")
      assert_receive {:test_started, _task_pid, ^id}

      ref = Process.monitor(TestRunner)
      ExUnit.CaptureLog.capture_log(fn -> Process.exit(Process.whereis(TestRunner), :kill) end)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}
      assert_receive {TestRunner, :reset}

      eventually(fn ->
        has_element?(lv, "#indexers-notice", "Test of Alpha did not finish. Try again.")
      end)

      refute has_element?(lv, "#indexer-#{id}-test[disabled]")
    end

    # A finish the old runner sent before it died can reach the page after the new runner started
    # another Test, so the page's marks hold a Test that still runs when the reset arrives.
    test "a reset names no Test that still runs", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      id = indexer.id
      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = TestRunner.start(id)
      assert_receive {:test_started, task_pid, ^id}
      eventually(fn -> has_element?(lv, "#indexer-#{id}-test[disabled]") end)

      send(lv.pid, {TestRunner, :reset})
      # The first render runs after the page's `handle_info`, which queues the component's
      # `send_update`; the second runs after that update.
      _html = render(lv)
      _html = render(lv)

      refute has_element?(lv, "#indexers-notice", "did not finish")
      assert has_element?(lv, "#indexer-#{id}-test[disabled] .loading-spinner")
      answer(task_pid, :test_success)
    end

    # Another page deleted the indexer, and this page, which no write tells, still lists it.
    test "a Test of an indexer deleted elsewhere says it no longer exists", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      id = indexer.id
      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = Indexers.delete(nil, id, indexer.lock_version)

      click(lv, "#indexer-#{id}-test")

      assert_receive {TestRunner, :finished, ^id, {:error, :not_found}}
      eventually(fn -> has_element?(lv, "#indexers-notice", "Alpha no longer exists.") end)
      refute has_element?(lv, "#indexers-notice", "Try again")
      refute has_element?(lv, "#indexers-notice", "Reload")
      refute has_element?(lv, "#indexer-#{id}")
    end

    test "a Test of an indexer whose secrets stopped decrypting says so", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      id = indexer.id
      {:ok, lv, _html} = live(conn, ~p"/settings")
      :ok = undecryptable!(indexer)

      click(lv, "#indexer-#{id}-test")

      assert_receive {TestRunner, :finished, ^id, {:error, :undecryptable_secrets}}

      eventually(fn ->
        has_element?(
          lv,
          "#indexers-notice",
          "Test of Alpha: Credentials can't be decrypted: re-enter them."
        )
      end)
    end

    test "a delete while the Test runs leaves no outcome and the page answers", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      other = indexer!(:newznab, "b.example")
      id = indexer.id
      {:ok, lv, _html} = live(conn, ~p"/settings")

      click(lv, "#indexer-#{id}-test")
      assert_receive {:test_started, task_pid, ^id}
      click(lv, "#indexer-#{id}-delete")
      answer(task_pid, :test_success)

      assert_receive {TestRunner, :finished, ^id, {:error, :dropped}}
      assert Cinder.Repo.get(IndexerStatus, id) == nil
      eventually(fn -> not has_element?(lv, "#indexer-#{id}") end)
      assert has_element?(lv, "#indexer-#{other.id}")
    end
  end

  describe "Delete" do
    @question "Delete Alpha? Its grabs still waiting to be sent are dropped: movies and episodes search again, books wait for you."
    @only "It is your only working indexer, so after the delete no indexer is known to work."

    # The whole attribute, matched exactly.
    defp confirm?(lv, id, text),
      do: has_element?(lv, ~s(#indexer-#{id}-delete[data-confirm="#{text}"]))

    # #1801: the table's Delete checks the lock_version the row was read with, as the switch does.
    test "a Delete after another tab's edit is refused and keeps the row", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example", %{name: "Alpha"})
      {:ok, lv, _html} = live(conn, ~p"/settings")

      {:ok, _row} = Indexers.update(nil, indexer.id, indexer.lock_version, %{name: "Renamed"})
      click(lv, "#indexer-#{indexer.id}-delete")

      assert has_element?(
               lv,
               "#indexers-notice[role=status]",
               "Alpha could not be saved. Reload the page."
             )

      assert has_element?(lv, "#indexer-#{indexer.id}", "Alpha")
      assert [%{id: id, name: "Renamed"}] = Indexers.list()
      assert id == indexer.id
      refute Enum.any?(Cinder.Repo.all(AdminAudit), &(&1.action == "delete_configured_indexer"))
    end

    # #1800: the warning says no indexer is known to work, not that searches stop. After the
    # delete `IndexerState.passes_gate?/1` is false, yet `Native.search/1` still asks the
    # never-checked indexer.
    test "after deleting the only working indexer, Native.search/1 asks the never-checked one",
         %{conn: conn} do
      ConfigCase.put_env(:indexer_source, Native)
      alpha = indexer!(:newznab, "a.example", %{name: "Alpha"}) |> record!([{:success, 0}])
      fresh = indexer!(:newznab, "fresh.example")
      fresh_id = fresh.id
      test_pid = self()

      Mox.stub(Cinder.Acquisition.IndexerAdapterMock, :search, fn indexer, query, _context ->
        send(test_pid, {:searched, indexer.id, query})
        {[], :asked}
      end)

      {:ok, lv, _html} = live(conn, ~p"/settings")
      assert confirm?(lv, alpha.id, @question <> " " <> @only)

      click(lv, "#indexer-#{alpha.id}-delete")
      assert has_element?(lv, "#indexers-notice", "Alpha deleted.")
      assert [%{id: ^fresh_id}] = Indexers.list()
      refute IndexerState.passes_gate?(@now)

      assert {:ok, [], _report} = Native.search("tt0000001")
      assert_received {:searched, ^fresh_id, {:search, "tt0000001"}}
    end
  end

  describe "forged events" do
    test "an id that is no integer or names no row changes nothing", %{conn: conn} do
      indexer = indexer!(:newznab, "a.example")
      {:ok, lv, _html} = live(conn, ~p"/settings")

      for event <- ~w(toggle test delete), id <- ["abc", "#{indexer.id}x", "999999", 7] do
        lv |> with_target("#indexers") |> render_click(event, %{"id" => id})
      end

      lv |> with_target("#indexers") |> render_click("toggle", %{})
      assert [%{enabled: true}] = Indexers.list()
      assert TestRunner.running() == MapSet.new()
      assert has_element?(lv, "#indexer-#{indexer.id}")
    end

    test "the page still ignores a message it does not know", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")
      send(lv.pid, {:something, :else})
      send(lv.pid, {TestRunner, :unknown})
      assert has_element?(lv, "#indexers")
    end
  end
end
