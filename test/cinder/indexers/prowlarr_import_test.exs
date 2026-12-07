defmodule Cinder.Indexers.ProwlarrImportTest do
  # The Prowlarr import's preview and commit (#1673), against `Cinder.Indexers.ProwlarrApiMock`
  # answering as `Cinder.ProwlarrApiFixtures` shapes Prowlarr 3.1.0.5799's answers.
  #
  # Not async: the Prowlarr source's config, the import lock, the Test runner and the adapter map
  # are app-wide, and the Test tasks reach the database through the shared sandbox.
  use Cinder.DataCase, async: false

  import Ecto.Query
  import Mox
  import Cinder.ProwlarrApiFixtures
  import Cinder.TestRunnerHelpers

  alias Cinder.Acquisition.IndexerAdapterMock
  alias Cinder.Acquisition.IndexerSource.Native.TestRunner
  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.ConfigCase
  alias Cinder.Indexers
  alias Cinder.Indexers.{ConfiguredIndexer, ProwlarrApiMock, ProwlarrImport}
  alias Cinder.Indexers.ProwlarrImport.{Preview, Row}

  @prowlarr_url "https://media.example.com/prowlarr"
  @prowlarr_key "stored-prowlarr-key-3e9a"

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

  defp preview! do
    assert {:ok, %Preview{} = preview} = ProwlarrImport.preview()
    preview
  end

  defp row(%Preview{rows: rows}, id), do: Enum.find(rows, &(&1.prowlarr_id == id))

  defp tick(id, name, extra \\ %{}),
    do: {id, Map.merge(%{ticked: true, name: name, via_prowlarr: false, secrets: %{}}, extra)}

  defp configured, do: Repo.all(from c in ConfiguredIndexer, order_by: c.id)

  # Everything the preview holds, as `inspect/1` shows it, lists and strings uncut.
  defp shown(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  describe "preview/0" do
    test "the host config's key and proxy password are kept nowhere in the preview or the log" do
      stub_api([newznab(1)], [], host(true, "host-key-SENTINEL-1", "host-pw-SENTINEL-2"))

      {preview, log} = ExUnit.CaptureLog.with_log([level: :debug], &preview!/0)
      text = shown(preview) <> log

      assert text =~ "global_proxy: true"
      refute text =~ "SENTINEL"

      # Also after a commit, through the re-read and the report.
      {result, log} =
        ExUnit.CaptureLog.with_log([level: :debug], fn ->
          ProwlarrImport.commit(preview, Map.new([tick(1, "One", %{via_prowlarr: true})]))
        end)

      assert {:ok, report} = result
      refute shown(report) <> log =~ "SENTINEL"
    end

    for {name, overrides} <- [
          {"no URL", [base_url: nil]},
          {"no API key", [api_key: nil]},
          {"a blank key", [api_key: ""]}
        ] do
      @overrides overrides

      test "#{name}: :not_configured and no request" do
        ConfigCase.put_config(Prowlarr, @overrides)
        expect(ProwlarrApiMock, :get, 0, fn _connection, _path, _query -> {:ok, []} end)

        assert {:error, :not_configured} = ProwlarrImport.preview()
      end
    end

    test "an answer of an unknown shape refuses the whole preview" do
      stub_api([newznab(1), Map.delete(newznab(2), "implementation")])
      assert {:error, :unexpected_response} = ProwlarrImport.preview()

      stub_api(%{"indexers" => [newznab(1)]})
      assert {:error, :unexpected_response} = ProwlarrImport.preview()

      stub_api([newznab(1)], [], %{"proxy" => false})
      assert {:error, :unexpected_response} = ProwlarrImport.preview()
    end

    test "a through-Prowlarr offer of protocol unknown is refused" do
      stub_api([csharp(1, "Mystery", "unknown")])

      assert %Row{state: :refused, reasons: [:protocol_unknown], tickable: false} =
               row(preview!(), 1)

      # A Newznab or Torznab one too, whatever its own type says.
      for {indexer, proxies, host} <- [
            {newznab(2, protocol: "unknown"), [], host(true)},
            {torznab(3, protocol: "unknown", tags: [1]), [proxy(1, "Http", [1])], host(false)}
          ] do
        stub_api([indexer], proxies, host)
        id = indexer["id"]

        assert {^id, %Row{state: :refused, reasons: [:protocol_unknown], type: nil}} =
                 {id, row(preview!(), id)}
      end
    end

    # A Torznab configured indexer stores no additional parameters, and Prowlarr adds them to
    # each search of its own `/<id>/api`, so the row keeps them only through Prowlarr. They pass
    # the checks a Newznab row's parameters pass, so a credential in them is refused.
    test "a Torznab indexer's additional parameters make it an unticked through-Prowlarr offer, or refuse it when they fail the Newznab checks" do
      stub_api([
        torznab(1, additional_parameters: "&cat=5000"),
        torznab(2, additional_parameters: "&apikey=x"),
        torznab(3, additional_parameters: "  "),
        newznab(4, additional_parameters: "&cat=2000"),
        torznab(5, additional_parameters: "&cat=1#x"),
        torznab(6, additional_parameters: "&apikey[]=x"),
        newznab(7, additional_parameters: "&apikey[]=x"),
        newznab(8, additional_parameters: "&passkey[0]=x")
      ])

      preview = preview!()

      assert for(r <- preview.rows, do: {r.prowlarr_id, r.state, r.reasons, r.tickable}) ==
               [
                 {1, :via_prowlarr, [:additional_parameters], true},
                 {2, :refused, [{:settings, :credential_parameter}], false},
                 {3, :direct, [], true},
                 {4, :direct, [], true},
                 {5, :refused, [{:settings, :parameter_format}], false},
                 {6, :refused, [{:settings, :credential_parameter}], false},
                 {7, :refused, [{:settings, :credential_parameter}], false},
                 {8, :refused, [{:settings, :credential_parameter}], false}
               ]

      assert row(preview, 1).default_ticked == false
      assert Enum.sort(Map.keys(row(preview, 2).plan)) == [:reasons, :state]

      assert row(preview, 1).plan.attrs["settings"] == %{}
      assert row(preview, 3).plan.attrs["settings"] == %{}

      for value <- ["apikey=x", "apikey[]=x", "passkey[0]=x"],
          do: refute(shown(preview) =~ value, "#{inspect(value)} in the preview")

      assert {:ok, _} =
               ProwlarrImport.commit(preview, Map.new([tick(1, "T", %{via_prowlarr: true})]))

      assert [%{base_url: @prowlarr_url, api_path: "/1/api", settings: %{}}] = configured()
    end

    test "a through-Prowlarr row whose created settings fail the checks is refused and keeps none of them" do
      stub_api([csharp(1, "BroadcastheNet", "torrent", priority: 51)])

      assert %Row{
               state: :refused,
               reasons: [{:priority, :number}],
               type: nil,
               key: nil,
               tickable: false,
               plan: plan
             } = row(preview!(), 1)

      assert Enum.sort(Map.keys(plan)) == [:reasons, :state]
    end

    test "a set limit, query timeout, app profile or seed setting is listed as not carried" do
      limited =
        newznab(1,
          fields: [],
          appProfileId: 0
        )
        |> put_field("baseSettings.queryLimit", 100)
        |> put_field("baseSettings.grabLimit", 5)
        |> put_field("baseSettings.queryTimeout", 30)

      seeded =
        torznab(2)
        |> Map.update!("fields", &(&1 ++ [field("torrentBaseSettings.seedRatio", 1.5)]))

      stub_api([limited, seeded, newznab(3, appProfileId: 0)])
      preview = preview!()

      assert row(preview, 1).not_carried == [:grab_limit, :query_limit, :query_timeout]
      assert row(preview, 2).not_carried == [:app_profile, :seed_settings]
      assert row(preview, 3).not_carried == []
    end
  end

  # Sets the value of the `fields` entry `name`.
  defp put_field(indexer, name, value) do
    Map.update!(indexer, "fields", fn fields ->
      Enum.map(fields, fn
        %{"name" => ^name} = entry -> Map.put(entry, "value", value)
        entry -> entry
      end)
    end)
  end

  describe "commit/3" do
    test "every created row is linked, and indexer_source is unchanged" do
      source = Application.get_env(:cinder, :indexer_source)
      stub_api([newznab(1), csharp(2, "BroadcastheNet")])

      assert {:ok, _} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([tick(1, "One"), tick(2, "Two", %{via_prowlarr: true})])
               )

      assert for(c <- configured(), do: c.prowlarr_indexer_id) == [1, 2]
      assert Application.get_env(:cinder, :indexer_source) == source
    end

    test "a second import skips each linked indexer and changes no field of it" do
      stub_api([newznab(1), newznab(2)])
      assert {:ok, _} = ProwlarrImport.commit(preview!(), Map.new([tick(1, "First")]))
      [before] = configured()

      stub_api([newznab(1, base_url: "https://moved.example", priority: 3), newznab(2)])
      preview = preview!()

      assert %Row{state: :already_imported, tickable: false, type: nil} = row(preview, 1)
      assert %Row{state: :direct} = row(preview, 2)

      assert {:error, {:rows, %{1 => [:not_importable]}}} =
               ProwlarrImport.commit(preview, Map.new([tick(1, "Again"), tick(2, "Second")]))

      assert {:ok, %{created: [%{prowlarr_id: 2}]}} =
               ProwlarrImport.commit(preview, Map.new([tick(2, "Second")]))

      assert hd(configured()) == before
    end

    test "a name another configured indexer holds is a row error, and nothing is created" do
      {:ok, _} =
        Indexers.create(nil, %{
          name: "Taken",
          type: :newznab,
          base_url: "https://t.example",
          api_path: "/api"
        })

      stub_api([newznab(1), newznab(2)])

      assert {:error, {:rows, errors}} =
               ProwlarrImport.commit(preview!(), Map.new([tick(1, "  Taken "), tick(2, "Free")]))

      assert errors == %{1 => [:name_taken]}
      assert length(configured()) == 1
    end

    test "every ticked row's error comes back in one answer" do
      {:ok, _} =
        Indexers.create(nil, %{
          name: "Taken",
          type: :newznab,
          base_url: "https://t.example",
          api_path: "/api"
        })

      stub_api([newznab(1), newznab(2), newznab(3), newznab(4), csharp(5, "BroadcastheNet")])

      assert {:error, {:rows, errors}} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([
                   tick(1, "Taken"),
                   tick(2, " "),
                   tick(3, "Twice"),
                   tick(4, "Twice", %{via_prowlarr: true, secrets: %{"api_key" => <<0xFF>>}}),
                   tick(5, "Five")
                 ])
               )

      assert errors == %{
               1 => [:name_taken],
               2 => [:name_required],
               3 => [:name_duplicate],
               4 => [:via_prowlarr_not_offered, :name_duplicate, :secret_invalid],
               5 => [:via_prowlarr_not_chosen]
             }

      assert length(configured()) == 1
    end

    test "two ticked rows with one name each get a row error, and nothing is created" do
      stub_api([newznab(1), newznab(2), newznab(3)])

      assert {:error, {:rows, errors}} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([tick(1, "Same"), tick(2, " Same"), tick(3, "Other")])
               )

      assert errors == %{1 => [:name_duplicate], 2 => [:name_duplicate]}
      assert configured() == []
    end

    test "a secret that is not text, or not a map, is a row error" do
      stub_api([newznab(1), newznab(2)])

      assert {:error, {:rows, errors}} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([
                   tick(1, "A", %{secrets: %{"api_key" => <<0xFF>>}}),
                   tick(2, "B", %{secrets: "key"})
                 ])
               )

      assert errors == %{1 => [:secret_invalid], 2 => [:secret_invalid]}
    end

    test "typed secrets are read for ticked rows only" do
      stub_api([newznab(1), newznab(2)])

      assert {:ok, _} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([
                   tick(1, "A"),
                   {2, %{ticked: false, name: "B", secrets: %{"api_key" => <<0xFF>>}}}
                 ])
               )

      assert [%{prowlarr_indexer_id: 1}] = configured()
    end

    test "choices that tick nothing are refused before any request" do
      stub_api([newznab(1)])
      preview = preview!()
      expect(ProwlarrApiMock, :get, 0, fn _c, _p, _q -> {:ok, []} end)

      assert {:error, :nothing_ticked} = ProwlarrImport.commit(preview, %{})

      assert {:error, :nothing_ticked} =
               ProwlarrImport.commit(preview, %{1 => %{ticked: false, name: "A"}})
    end

    test "an unchanged Prowlarr commits, and a change to an unticked row does not refuse it" do
      stub_api([newznab(1, api_key: "same-secret"), newznab(2)])
      preview = preview!()

      stub_api([
        newznab(1, api_key: "same-secret"),
        newznab(2, base_url: "https://moved.example"),
        newznab(3)
      ])

      assert {:ok, %{created: [%{prowlarr_id: 1}]}} =
               ProwlarrImport.commit(preview, Map.new([tick(1, "One")]))
    end

    test "a refused audit row rolls the import back with :audit_refused" do
      stub_api([newznab(1)])

      assert {:error, :audit_refused} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([tick(1, "One")]),
                 %Cinder.Accounts.User{id: "not-an-id"}
               )

      assert configured() == []
    end
  end
end
