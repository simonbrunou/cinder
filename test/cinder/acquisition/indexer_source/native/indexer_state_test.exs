defmodule Cinder.Acquisition.IndexerSource.Native.IndexerStateTest do
  # The per-indexer state function, the source's `health/0` and the gate (#1657, #1619 points 6,
  # 13 and 14, #1623 points 1 and 9). Each state is reached through the real status transitions
  # (`IndexerStatus.record/3`), never by writing a row by hand, except the one test that clears
  # `last_test_config_version` as the #1779 migration leaves it. Every expected time is a literal.
  #
  # Not async: Native's clock and the adapter map are global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerState, IndexerStatus}
  alias Cinder.ConfigCase
  alias Cinder.DefinitionFixtures
  alias Cinder.Indexers
  alias Cinder.Indexers.Definitions

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  defp record!(indexer, answers) do
    for {answer, seconds} <- answers do
      assert IndexerStatus.record(indexer, answer, at(seconds)) in [:written, :unchanged]
    end

    indexer
  end

  defp state(indexer, now \\ @now), do: entry(indexer, now).state

  defp entry(indexer, now \\ @now), do: Enum.find(IndexerState.list(now), &(&1.id == indexer.id))

  describe "list/1" do
    test "rejected credentials read who rejected them" do
      for {answer, by} <- [
            {{:rejected_credentials, {:code, 101}}, {:code, 101}},
            {{:rejected_credentials, {:http_status, 401}}, {:http_status, 401}},
            {{:rejected_credentials, {:login_rejected, :post}}, {:login_rejected, :post}},
            {{:rejected_credentials, {:login_rejected, :get}}, {:login_rejected, :get}},
            {{:rejected_credentials, {:login_rejected, :form}}, {:login_rejected, :form}},
            {{:rejected_credentials, {:login_rejected, :cookie}}, {:login_rejected, :cookie}},
            {:indexer_auth_failed, nil}
          ] do
        indexer =
          indexer!(:newznab, "nzb#{System.unique_integer([:positive])}.example")
          |> record!([{answer, 0}])

        assert {answer, state(indexer)} == {answer, {:credentials_rejected, by}}
      end
    end

    test "a config_version rise after failures reads never checked" do
      indexer = indexer!(:newznab, "nzb.example") |> record!([{:success, -60}, {:timeout, 0}])
      {:ok, edited} = Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/v2"})

      assert state(edited) == :never_checked
    end
  end

  describe "list/1: a Test that got no usable answer (#1779)" do
    # A Test answered with a query error starts no backoff and records no success
    # (`IndexerStatus.transition/3`). Under the `config_version` it ran with, the indexer reads
    # that Test instead of never checked.
    defp query_error_test!(indexer) do
      refuse_queries("nzb.example")
      assert Native.test_indexer(indexer.id) == {:ok, %{outcome: {:query_error, 201}, at: @now}}
      indexer
    end

    test "a never-checked indexer whose Test got a query error reads that Test and fails the gate" do
      indexer!(:newznab, "nzb.example") |> query_error_test!()
      [entry] = IndexerState.list(@now)

      assert {entry.state, IndexerState.usable?(entry), IndexerState.passes?(entry),
              IndexerState.needs_admin?(entry.state), IndexerState.passes_gate?(@now)} ==
               {{:tested_without_answer, {:query_error, 201}, @now}, false, false, false, false}
    end

    test "an edit after it reads never checked, until a Test under the new version runs" do
      indexer = indexer!(:newznab, "nzb.example") |> query_error_test!()
      {:ok, edited} = Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/v2"})
      assert state(edited) == :never_checked

      query_error_test!(edited)
      assert state(edited) == {:tested_without_answer, {:query_error, 201}, @now}
    end

    # A partial page after the edit stores the reset row under the new `config_version`, so the
    # row's own version cannot tell that the last Test ran before the edit.
    test "an edit, then a write that stores the reset row, still reads never checked" do
      indexer = indexer!(:newznab, "nzb.example") |> query_error_test!()
      {:ok, edited} = Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/v2"})
      assert IndexerStatus.record(edited, :regex_limit, at(60)) == :written

      assert Repo.get(IndexerStatus, indexer.id).config_version == edited.config_version
      assert state(edited, at(60)) == :never_checked
    end

    # The migration leaves every row written before it with no `last_test_config_version`.
    # This test writes that column by hand, the one row here not reached through a transition.
    test "a last Test with no stored config_version reads never checked" do
      indexer = indexer!(:newznab, "nzb.example") |> query_error_test!()

      {1, _} =
        Repo.update_all(from(s in IndexerStatus, where: s.configured_indexer_id == ^indexer.id),
          set: [last_test_config_version: nil]
        )

      assert state(indexer) == :never_checked
    end
  end

  describe "list/1 precedence: red wins over a wait, disabled over everything" do
    test "not supported wins over rejected credentials and a backoff" do
      indexer =
        indexer!(:torznab, "flare.example", %{flaresolverr: true})
        |> record!([{:timeout, 0}, {:rejected_credentials, 0}])

      assert state(indexer) == {:not_supported, :flaresolverr}
    end

    test "undecryptable wins over not supported and rejected credentials" do
      indexer =
        indexer!(:torznab, "flare.example", %{flaresolverr: true})
        |> record!([{:rejected_credentials, 0}])

      :ok = undecryptable!(indexer)
      assert state(indexer) == :undecryptable
    end
  end

  # Cardigann rows' definition codes (#1668). Only the adapter map's key is read here.
  describe "list/1: Cardigann definition codes" do
    setup do
      ConfigCase.put_env(:indexer_adapters, %{
        newznab: Cinder.Acquisition.Indexer.Newznab,
        torznab: Cinder.Acquisition.Indexer.Torznab,
        cardigann: Cinder.Acquisition.Indexer.Cardigann
      })

      DefinitionFixtures.mirror!(DefinitionFixtures.definition())
      :ok
    end

    defp cardigann!(secrets \\ %{"password" => "hunter2"}),
      do: DefinitionFixtures.cardigann!(DefinitionFixtures.definition(), secrets)

    test "a running copy that reads not supported is red, with its first feature" do
      unsupported = DefinitionFixtures.definition("tracker-ns")
      DefinitionFixtures.mirror!(unsupported)
      row = DefinitionFixtures.cardigann!(unsupported) |> record!([{:success, 0}])

      assert state(row) == {:not_supported, :html_search}
      refute IndexerState.usable?(%{state: state(row)})
    end

    # The gate newly accepts the three definition states: each path into one, with the gate
    # asserted after it, and the config_version rises that end the last success.
    test "each path into a definition state passes the gate; an edit and an Accept end it" do
      base = DefinitionFixtures.definition()

      hosted =
        DefinitionFixtures.definition("tracker", %{"description" => "https://new.invalid/"})

      # An apply that holds an update.
      row = cardigann!() |> record!([{:success, 0}])
      DefinitionFixtures.mirror!(hosted)
      assert {:definition_update_held, :hosts, @now} = state(row)
      assert IndexerState.passes_gate?(@now)

      # An Accept raises config_version: no success under the new copy yet.
      :ok = Definitions.accept(row.id, DefinitionFixtures.blob_sha(hosted), nil)
      assert state(row) == :never_checked
      refute IndexerState.passes_gate?(@now)
      # The Accept raised lock_version too.
      :ok = Indexers.delete(nil, row.id, row.lock_version + 1)

      # A re-check that holds an update: the mirror's copy had no result, then fails.
      DefinitionFixtures.mirror!(base)
      row = cardigann!() |> record!([{:success, 0}])
      unchecked = DefinitionFixtures.definition("tracker", %{"name" => "Unchecked"})

      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, _} =
          DefinitionFixtures.apply_files([{"v11", "tracker.yml", unchecked}],
            check: fn _bytes -> Process.sleep(:infinity) end,
            timeout_ms: 50
          )
      end)

      assert state(row) == {:usable, @now}

      :ok =
        Definitions.store_results([{DefinitionFixtures.blob_sha(unchecked), {:error, :not_utf8}}])

      assert {:definition_update_held, :fails, @now} = state(row)
      assert IndexerState.passes_gate?(@now)

      # An edit that raises config_version ends the last success, so the hold no longer passes.
      fresh = Repo.get!(Cinder.Indexers.ConfiguredIndexer, row.id)

      {:ok, edited} =
        Indexers.update(nil, row.id, fresh.lock_version, %{settings: %{"sort" => "size"}})

      assert state(row) == :never_checked
      refute IndexerState.passes_gate?(@now)
      :ok = Indexers.delete(nil, row.id, edited.lock_version)

      # Removed upstream, then replaced by, through applies.
      DefinitionFixtures.mirror!(base)
      row = cardigann!() |> record!([{:success, 0}])
      {:ok, _} = DefinitionFixtures.apply_files([])
      assert state(row) == {:removed_upstream, @now}
      assert IndexerState.passes_gate?(@now)

      successor = DefinitionFixtures.definition("successor", %{"replaces" => ["tracker"]})
      {:ok, _} = DefinitionFixtures.apply_files([{"v11", "successor.yml", successor}])
      assert state(row) == {:replaced_by, "successor.yml", @now}
      assert IndexerState.passes_gate?(@now)
    end

    test "a held indexer never checked, or in a backoff, reads that state and is not usable" do
      fresh = cardigann!()
      failing = cardigann!() |> record!([{:timeout, 0}])
      DefinitionFixtures.mirror!(DefinitionFixtures.failing("held"))

      assert state(fresh) == :never_checked
      assert {:failure_backoff, _until, :timeout, 1} = state(failing)

      # #1791: the hold rides beside each wait, and neither counts as usable or opens the gate.
      assert entry(fresh).definition_code == {:held, :fails}
      assert entry(failing).definition_code == {:held, :fails}
      refute IndexerState.usable?(entry(fresh))
      refute IndexerState.usable?(entry(failing))
      refute IndexerState.passes_gate?(@now)
    end

    test "removed upstream and replaced by ride beside never checked and a failure backoff" do
      fresh = cardigann!()
      failing = cardigann!() |> record!([{:success, 0}, {:timeout, 0}])
      backoff = {:failure_backoff, ~U[2026-11-26 12:01:00Z], :timeout, 1}

      {:ok, _} = DefinitionFixtures.apply_files([])

      assert {entry(fresh).state, entry(fresh).definition_code} ==
               {:never_checked, :removed_upstream}

      assert {entry(failing).state, entry(failing).definition_code} ==
               {backoff, :removed_upstream}

      successor = DefinitionFixtures.definition("successor", %{"replaces" => ["tracker"]})
      {:ok, _} = DefinitionFixtures.apply_files([{"v11", "successor.yml", successor}])

      assert {entry(fresh).state, entry(fresh).definition_code} ==
               {:never_checked, {:replaced_by, "successor.yml"}}

      assert {entry(failing).state, entry(failing).definition_code} ==
               {backoff, {:replaced_by, "successor.yml"}}

      refute IndexerState.usable?(entry(fresh))
      refute IndexerState.usable?(entry(failing))
    end

    # Each held indexer alone: a code beside a wait never opens the gate.
    test "a lone held indexer never checked, or in a failure backoff, fails the gate" do
      hosted =
        DefinitionFixtures.definition("tracker", %{"description" => "https://new.invalid/"})

      for answers <- [[], [{:success, 0}, {:timeout, 0}]] do
        DefinitionFixtures.mirror!(DefinitionFixtures.definition())
        row = cardigann!() |> record!(answers)
        DefinitionFixtures.mirror!(hosted)

        assert {answers, entry(row).definition_code} == {answers, {:held, :hosts}}
        refute IndexerState.passes_gate?(@now), inspect(answers)
        assert {:error, _reason} = IndexerState.health(IndexerState.list(@now), @now)
        :ok = Indexers.delete(nil, row.id, row.lock_version)
      end
    end
  end

  describe "Native.health/0" do
    test "with one usable and one never checked: a warning naming the never-checked one" do
      indexer!(:newznab, "a.example", %{priority: 1}) |> record!([{:success, 0}])
      b = indexer!(:newznab, "b.example", %{priority: 2})

      assert Native.health() ==
               {:warning, {:native_indexers, [%{name: b.name, state: :never_checked}], 0, @now}}
    end
  end

  describe "passes_gate?/0" do
    test "fails with only never-checked, failure-backoff, retry-due or rejected indexers" do
      indexer!(:newznab, "fresh.example")
      indexer!(:newznab, "fail.example") |> record!([{:success, -60}, {:timeout, 0}])
      indexer!(:newznab, "due.example") |> record!([{:success, -600}, {:timeout, -300}])

      indexer!(:newznab, "rejected.example")
      |> record!([{:success, -60}, {:rejected_credentials, 0}])

      indexer!(:newznab, "locked.example") |> record!([{:success, 0}]) |> undecryptable!()

      refute IndexerState.passes_gate?()
    end
  end
end
