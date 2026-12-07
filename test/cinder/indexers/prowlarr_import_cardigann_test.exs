defmodule Cinder.Indexers.ProwlarrImportCardigannTest do
  # The Prowlarr import of Cardigann indexers (#1675): each Prowlarr Cardigann indexer maps, by
  # its definition file, to a native Cardigann configured indexer pinned to the mirror's copy, or
  # to the through-Prowlarr offer with its reason. Prowlarr's answers are hand-written
  # (`Cinder.ProwlarrApiFixtures`), and so are the definitions (`Cinder.DefinitionFixtures`), as
  # #1616's rule 14 asks.
  #
  # Not async: the Prowlarr source's config, the import lock and the Test runner are app-wide.
  use Cinder.DataCase, async: false

  import Ecto.Query
  import Mox
  import Cinder.ProwlarrApiFixtures
  import Cinder.TestRunnerHelpers

  alias Cinder.Acquisition.IndexerSource.Native.TestRunner
  alias Cinder.Acquisition.IndexerSource.Prowlarr
  alias Cinder.ConfigCase
  alias Cinder.DefinitionFixtures
  alias Cinder.Indexers
  alias Cinder.Indexers.{ConfiguredIndexer, ProwlarrImport}
  alias Cinder.Indexers.Definitions.LoadResult
  alias Cinder.Indexers.ProwlarrImport.{Answer, Preview}

  @prowlarr_url "https://media.example.com/prowlarr"
  @prowlarr_key "stored-prowlarr-key-3e9a"
  @link DefinitionFixtures.link()
  @password "clear-password-SENTINEL-41"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    ConfigCase.put_config(Prowlarr, base_url: @prowlarr_url, api_key: @prowlarr_key)
    block_tests()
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

  defp secrets(%ConfiguredIndexer{id: id}) do
    {:ok, %{secrets: secrets}} = Indexers.fetch_with_secrets(id)
    secrets
  end

  # The settings of `DefinitionFixtures.definition/1` as Prowlarr answers them: `sort` sorted by
  # key reads Date at 0 and Size at 1.
  defp tracker_fields(overrides \\ []) do
    values =
      Keyword.merge(
        [
          username: "alice",
          password: @password,
          apikey: nil,
          freeleech: true,
          sort: {1, ["Date", "Size"]}
        ],
        overrides
      )

    [
      field("username", values[:username]),
      field("password", values[:password]),
      field("apikey", values[:apikey]),
      field("freeleech", values[:freeleech]),
      select_field("sort", elem(values[:sort], 0), elem(values[:sort], 1))
    ]
  end

  defp tracker(id, opts \\ []) do
    {fields, opts} = Keyword.pop(opts, :fields, tracker_fields())
    cardigann(id, "tracker", Keyword.merge([name: "Tracker #{id}", fields: fields], opts))
  end

  defp definition(extra \\ %{}), do: DefinitionFixtures.definition("tracker", extra)

  defp mirror!(bytes \\ definition(), more \\ []), do: DefinitionFixtures.mirror!(bytes, more)

  defp via(preview, id) do
    row = row(preview, id)
    {row.state, row.type, row.tickable, row.default_ticked, row.reasons}
  end

  describe "a definition that loads" do
    test "maps by Prowlarr's definitionFile, never by definitionName" do
      # The decoy carries the definitionName's file name, with a link of its own.
      decoy =
        DefinitionFixtures.definition("tracker-api", %{"links" => ["https://decoy.invalid/"]})

      bytes = DefinitionFixtures.definition("tracker-api")

      DefinitionFixtures.apply_files([
        {"v11", "tracker.yml", bytes},
        {"v11", "tracker-api.yml", decoy}
      ])

      stub_api([tracker(1, definitionName: "tracker-api")])

      preview = preview!()
      assert row(preview, 1).plan.attrs["definition"] == "tracker.yml"

      assert row(preview, 1).plan.attrs["definition_blob_sha"] ==
               DefinitionFixtures.blob_sha(bytes)

      assert row(preview, 1).plan.attrs["base_url"] == @link
    end
  end

  describe "a definition that cannot be used" do
    test "a copy that fails to load" do
      mirror!(DefinitionFixtures.failing("tracker"))
      stub_api([tracker(1)])

      assert via(preview!(), 1) ==
               {:via_prowlarr, :torznab, true, false, [:definition_not_available]}
    end

    test "a copy whose stored load result fails reads not available, even when it parses" do
      bytes = definition()

      check = fn
        ^bytes -> {:error, :refused_by_check}
        other -> DefinitionFixtures.check(other)
      end

      assert {:ok, {:loaded, _}} =
               DefinitionFixtures.apply_files([{"v11", "tracker.yml", bytes}], check: check)

      stub_api([tracker(1)])

      assert via(preview!(), 1) ==
               {:via_prowlarr, :torznab, true, false, [:definition_not_available]}
    end

    test "a copy with no load result yet stays held, so no link is made for good" do
      mirror!()
      Repo.delete_all(LoadResult)
      stub_api([tracker(1)])

      assert via(preview!(), 1) == {:held, nil, false, false, [:definitions_not_loaded]}
    end
  end

  describe "proxies" do
    test "a proxy on another tag changes nothing" do
      mirror!()
      stub_api([tracker(1, tags: [3])], [proxy(1, "Http", [4])])

      assert row(preview!(), 1).state == :direct
    end
  end

  describe "select settings" do
    defp sort_definition(options, default) do
      setting =
        %{"name" => "sort", "type" => "select", "label" => "Sort order", "options" => options}

      setting = if default, do: Map.put(setting, "default", default), else: setting
      settings = Enum.reject(DefinitionFixtures.settings(), &(&1["name"] == "sort"))
      definition(%{"settings" => settings ++ [setting]})
    end

    @options %{"date" => "Date", "size" => "Size", "seeders" => "Seeders"}

    test "a select Prowlarr holds no value for takes the default with no note" do
      mirror!(sort_definition(@options, "date"))
      stub_api([tracker(1, fields: tracker_fields(sort: {nil, ["Date", "Seeders", "Size"]}))])

      row = row(preview!(), 1)
      assert {row.state, row.notes} == {:direct, []}
    end

    test "a select with no label and no setting label is named by its setting name" do
      setting = %{"name" => "order", "type" => "select", "options" => %{"a" => "A", "b" => "A"}}
      mirror!(definition(%{"settings" => [setting]}))
      stub_api([tracker(1, fields: [select_field("order", 0, ["A", "A"])])])

      assert via(preview!(), 1) ==
               {:via_prowlarr, :torznab, true, false, [{:select_no_default, "order"}]}
    end
  end

  describe "masked secrets" do
    test "a masked secret left blank creates the indexer disabled with no value" do
      mirror!()
      stub_api([tracker(1, fields: tracker_fields(password: masked()))])

      preview = preview!()
      assert row(preview, 1).secret_inputs == [%{field: "password", label: "Password"}]

      assert {:ok, report} =
               ProwlarrImport.commit(
                 preview,
                 Map.new([tick(1, "Blank", %{secrets: %{"password" => ""}})])
               )

      assert [%{enabled: false, notes: [{:secrets_not_entered, ["Password"]}]}] = report.created
      assert report.tests_started == []
      assert [indexer] = configured()
      refute indexer.enabled
      assert secrets(indexer)["password"] == ""
      assert secrets(indexer)["username"] == "alice"
    end

    test "one of two masked secrets typed names only the blank one" do
      mirror!()
      stub_api([tracker(1, fields: tracker_fields(password: masked(), username: masked()))])

      assert {:ok, report} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([tick(1, "Half", %{secrets: %{"password" => "typed-pw"}})])
               )

      assert [%{enabled: false, notes: [{:secrets_not_entered, ["Username"]}]}] = report.created
    end

    test "a typed value for a secret Prowlarr answered in clear is refused" do
      mirror!()
      stub_api([tracker(1, fields: tracker_fields(password: masked()))])

      assert {:error, {:rows, %{1 => [:settings_invalid]}}} =
               ProwlarrImport.commit(
                 preview!(),
                 Map.new([tick(1, "Forged", %{secrets: %{"username" => "mallory"}})])
               )

      assert configured() == []
    end

    for {name, secrets} <- [
          {"secrets that are not a map", :invalid},
          {"a typed secret that is not text", %{"password" => %{"x" => "y"}}},
          {"a typed secret that is not UTF-8", %{"password" => <<0xFF, 0xFE>>}},
          {"a clear_ key beside a masked secret", %{"clear_password" => "true"}}
        ] do
      @secrets secrets

      test "#{name} are refused" do
        mirror!()
        stub_api([tracker(1, fields: tracker_fields(password: masked()))])

        assert {:error, {:rows, %{1 => [:settings_invalid]}}} =
                 ProwlarrImport.commit(
                   preview!(),
                   Map.new([tick(1, "Bad", %{secrets: @secrets})])
                 )

        assert configured() == []
      end
    end
  end

  describe "preview to commit" do
    test "a clear secret changed in Prowlarr between preview and commit refuses the batch" do
      mirror!()
      stub_api([tracker(1)])
      preview = preview!()

      stub_api([tracker(1, fields: tracker_fields(password: "changed-pw"))])

      assert {:error, {:changed, _fresh}} =
               ProwlarrImport.commit(preview, Map.new([tick(1, "One")]))

      assert configured() == []
    end

    test "a blank clear secret is no value, so blanking it again in Prowlarr changes nothing" do
      mirror!()
      stub_api([tracker(1, fields: tracker_fields(apikey: "  "))])
      preview = preview!()

      stub_api([tracker(1, fields: tracker_fields(apikey: ""))])

      assert {:ok, _report} = ProwlarrImport.commit(preview, Map.new([tick(1, "Blank")]))
      assert [indexer] = configured()
      assert secrets(indexer)["apikey"] == "public-key"
    end

    test "an import of the same Prowlarr indexer again shows already imported and changes nothing" do
      mirror!()
      stub_api([tracker(1)])
      assert {:ok, _report} = ProwlarrImport.commit(preview!(), Map.new([tick(1, "Once")]))
      before = configured()

      preview = preview!()
      assert via(preview, 1) == {:already_imported, nil, false, false, []}

      assert {:error, {:rows, %{1 => [:not_importable]}}} =
               ProwlarrImport.commit(preview, Map.new([tick(1, "Twice")]))

      assert configured() == before
    end
  end

  describe "Answer" do
    test "Cardigann clear values never show in inspect, generic field names included" do
      url = "https://alice:url-SENTINEL@tracker.invalid/"
      fields = tracker_fields() ++ [field("apiKey", "apikey-SENTINEL")]

      assert {:ok, [indexer]} = Answer.indexers([tracker(1, fields: fields, base_url: url)])
      assert indexer.cardigann.values["password"] == @password
      assert indexer.cardigann.values["apiKey"] == "apikey-SENTINEL"
      assert indexer.cardigann.values["baseUrl"] == url

      shown = inspect(indexer, limit: :infinity, printable_limit: :infinity)
      refute shown =~ @password
      refute shown =~ "SENTINEL"
    end

    test "a selectOptions that is not a list of labelled positions reads as no options" do
      broken = %{"value" => "x", "name" => "Size"}

      fields =
        tracker_fields()
        |> Enum.map(fn
          %{"name" => "sort"} = f -> Map.put(f, "selectOptions", [broken])
          %{"name" => "username"} = f -> Map.put(f, "selectOptions", "not a list")
          f -> f
        end)

      assert {:ok, [indexer]} = Answer.indexers([tracker(1, fields: fields)])
      assert indexer.cardigann.select_options == %{}

      unnamed =
        Enum.map(tracker_fields(), fn
          %{"name" => "sort"} = f ->
            Map.put(f, "selectOptions", [
              %{"value" => 0, "name" => 5},
              %{"value" => 1, "name" => "Size"}
            ])

          f ->
            f
        end)

      assert {:ok, [indexer]} = Answer.indexers([tracker(1, fields: unnamed)])
      assert indexer.cardigann.select_options == %{}

      assert {:ok, [indexer]} = Answer.indexers([tracker(1)])
      assert indexer.cardigann.select_options == %{"sort" => [{0, "Date"}, {1, "Size"}]}
    end
  end
end
