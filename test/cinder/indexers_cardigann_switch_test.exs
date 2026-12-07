defmodule Cinder.IndexersCardigannSwitchTest do
  # Switch to %{name} (#1907; #1616 rule 7): `Cinder.Indexers.update/5` with a `definition` the
  # mirror names as the replacer of the indexer's file moves it onto that file's copy, once the
  # host list the form showed (`switch_hosts_digest`) still holds. Definitions come from
  # `Cinder.DefinitionFixtures`.
  use Cinder.DataCase, async: true

  import Cinder.DefinitionFixtures

  alias Cinder.Audit.AdminAudit
  alias Cinder.Indexers
  alias Cinder.Indexers.{ConfiguredIndexer, Definitions}

  @base definition()

  defp stored(id), do: Repo.get!(ConfiguredIndexer, id)
  defp secrets(id), do: elem(Indexers.fetch_with_secrets(id), 1).secrets

  defp refusals(changeset, field) do
    for {^field, {_message, opts}} <- changeset.errors, do: opts[:validation]
  end

  defp audits(action),
    do: Repo.all(from(a in AdminAudit, where: a.action == ^action, order_by: a.id))

  # The replacer's settings: `apikey` gone, `sort`'s options without the stored "date", and a
  # new secret with a default.
  defp replacer_settings do
    settings()
    |> Enum.reject(&(&1["name"] == "apikey"))
    |> Enum.map(fn
      %{"name" => "sort"} = sort ->
        %{sort | "default" => "size", "options" => %{"size" => "Size", "seeders" => "Seeders"}}

      setting ->
        setting
    end)
    |> Kernel.++([
      %{"name" => "passkey", "type" => "text", "label" => "Passkey", "default" => "d"}
    ])
  end

  # A mirror where `newer.yml` replaces `tracker.yml`, which leaves it.
  defp replace!(extra \\ %{}) do
    newer =
      definition(
        "newer",
        Map.merge(%{"replaces" => ["tracker"], "settings" => replacer_settings()}, extra)
      )

    assert {:ok, {:loaded, _}} = apply_files([{"v11", "newer.yml", newer}])
    assert Definitions.name_status("tracker.yml") == {:replaced_by, "newer.yml"}
    newer
  end

  defp switch_attrs(row, newer, attrs),
    do:
      Map.merge(
        %{definition: "newer.yml", definition_blob_sha: blob_sha(newer), base_url: row.base_url},
        attrs
      )

  # A save that sends the digest of the list the form would show for the same input.
  defp switch(row, newer, attrs \\ %{}, secrets \\ %{}) do
    attrs = switch_attrs(row, newer, attrs)

    digest =
      case Indexers.switch_hosts(row.id, row.lock_version, attrs, secrets) do
        {:ok, hosts} -> Indexers.hosts_digest(hosts)
        {:error, _refused} -> nil
      end

    Indexers.update(
      nil,
      row.id,
      row.lock_version,
      Map.put(attrs, :switch_hosts_digest, digest),
      secrets
    )
  end

  defp indexer!(secrets \\ %{"password" => "hunter2"}, settings \\ %{"freeleech" => true}) do
    mirror!(@base)
    row = cardigann!(@base, secrets, %{settings: settings})
    stored(row.id)
  end

  describe "a Switch" do
    # With stored secrets that do not decrypt, a copy that declares no secret needs none typed,
    # and the Switch writes no ciphertext.
    test "a Switch of undecryptable secrets to a copy that declares none drops the ciphertext" do
      row = indexer!()
      plain = Enum.reject(settings(), &(&1["type"] in ["text", "password"]))
      newer = replace!(%{"settings" => plain})
      :ok = undecryptable!(row)

      assert {:ok, _} = switch(row, newer)
      assert stored(row.id).definition == "newer.yml"
      assert stored(row.id).secrets_ciphertext == nil
      assert [audit] = audits("switch_configured_indexer_definition")
      assert audit.detail["secrets"] == []
    end

    test "a select value carries only to a select: an option named true never ticks a checkbox" do
      base =
        definition("tracker", %{
          "settings" =>
            Enum.map(settings(), fn
              %{"name" => "sort"} = sort ->
                %{sort | "options" => %{"true" => "Yes", "date" => "Date"}}

              setting ->
                setting
            end)
        })

      mirror!(base)

      row =
        cardigann!(base, %{}, %{
          definition_blob_sha: blob_sha(base),
          settings: %{"sort" => "true"}
        })

      newer =
        replace!(%{
          "settings" =>
            Enum.map(settings(), fn
              %{"name" => "sort"} ->
                %{"name" => "sort", "type" => "checkbox", "default" => "false"}

              setting ->
                setting
            end)
        })

      assert {:ok, _} = switch(stored(row.id), newer)
      assert stored(row.id).settings["sort"] == false
    end
  end

  describe "a refused Switch changes nothing" do
    setup do
      row = indexer!()
      %{row: row}
    end

    defp unchanged!(row) do
      assert stored(row.id).definition == "tracker.yml"
      assert stored(row.id).lock_version == row.lock_version
      assert pin(row).running == blob_sha(@base)
      assert audits("switch_configured_indexer_definition") == []
    end

    test "to a file that does not replace the indexer's", %{row: row} do
      # tracker.yml is still in the mirror, so newer.yml replaces nothing yet.
      newer = definition("newer", %{"replaces" => ["tracker"]})
      mirror!(@base, [{"v11", "newer.yml", newer}])

      assert {:error, changeset} = switch(row, newer)
      assert refusals(changeset, :definition) == [:fixed_at_create]
      unchanged!(row)
    end

    test "with secrets that do not decrypt, unless every secret is typed or cleared",
         %{row: row} do
      newer = replace!()
      :ok = undecryptable!(row)

      for input <- [%{}, %{"password" => "typed"}] do
        assert {:error, changeset} = switch(row, newer, %{}, input)
        assert refusals(changeset, :secrets) == [:secrets_unreadable]
        refute inspect(changeset) =~ "typed"
        unchanged!(row)
      end

      # As an Edit's "re-enter every secret" rule: a Clear box stores the new copy's default.
      every = %{"username" => "me", "password" => "typed", "clear_passkey" => "true"}
      assert {:ok, _} = switch(row, newer, %{}, every)
      assert stored(row.id).definition == "newer.yml"
      assert secrets(row.id) == %{"username" => "me", "password" => "typed", "passkey" => "d"}
    end

    test "with a base URL outside the new copy's links, even unchanged", %{row: row} do
      newer = replace!(%{"links" => ["https://moved.invalid/"]})

      assert {:error, changeset} = switch(row, newer)
      assert refusals(changeset, :base_url) == [:base_url_links]
      unchanged!(row)
    end

    # #1821: a Cardigann row has no API path.
    test "with an API path, holding no part of it", %{row: row} do
      newer = replace!()

      assert {:error, changeset} = switch(row, newer, %{api_path: "/api?apikey=SYNTH-cred-5e"})
      assert refusals(changeset, :api_path) == [:api_path_type]
      assert changeset.params["api_path"] == ""
      refute Map.has_key?(changeset.changes, :api_path)
      refute inspect(changeset, limit: :infinity, printable_limit: :infinity) =~ "SYNTH-cred-5e"
      unchanged!(row)
    end

    test "with a hash the mirror does not hold", %{row: row} do
      replace!()

      assert {:error, changeset} = switch(row, @base)
      assert refusals(changeset, :definition) == [:definition_not_in_mirror]
      unchanged!(row)
    end

    test "with a stale lock", %{row: row} do
      newer = replace!()
      {:ok, _} = Indexers.update(nil, row.id, row.lock_version, %{name: "Renamed"})

      assert {:error, changeset} = switch(row, newer)
      assert {_message, [stale: true]} = changeset.errors[:lock_version]
      assert stored(row.id).definition == "tracker.yml"
      assert pin(row).running == blob_sha(@base)
    end

    # The save reads the host list again and refuses when it is not the one the form showed:
    # here the form showed none, while the typed secret fills a host of the new copy.
    test "when the host list differs from the one the form showed", %{row: row} do
      newer = replace!(%{"description" => "https://{{ .Config.passkey }}.x.invalid/"})
      attrs = switch_attrs(row, newer, %{})
      secret_input = %{"passkey" => "typed"}

      assert {:ok, [_ | _] = hosts} =
               Indexers.switch_hosts(row.id, row.lock_version, attrs, secret_input)

      for digest <- [Indexers.hosts_digest([]), nil] do
        attrs = Map.put(attrs, :switch_hosts_digest, digest)

        assert {:error, changeset} =
                 Indexers.update(nil, row.id, row.lock_version, attrs, secret_input)

        assert refusals(changeset, :definition) == [:switch_hosts_changed]
        refute inspect(changeset) =~ "typed"
        unchanged!(row)
      end

      attrs = Map.put(attrs, :switch_hosts_digest, Indexers.hosts_digest(hosts))
      assert {:ok, _} = Indexers.update(nil, row.id, row.lock_version, attrs, secret_input)
    end
  end
end
