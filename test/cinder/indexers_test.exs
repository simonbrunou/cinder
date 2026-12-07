defmodule Cinder.IndexersTest do
  use Cinder.DataCase, async: true

  alias Cinder.Audit.AdminAudit
  alias Cinder.Indexers
  alias Cinder.Indexers.ConfiguredIndexer
  alias Cinder.SecretCodec
  alias Cloak.Ciphers.AES.GCM
  alias Phoenix.Component
  alias Phoenix.HTML.Form

  @key "nzb-api-key-0123456789"

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        name: "Indexer #{System.unique_integer([:positive])}",
        type: :newznab,
        base_url: "https://indexer.example",
        api_path: "/api"
      },
      overrides
    )
  end

  defp create!(overrides \\ %{}, secrets \\ %{"api_key" => @key}) do
    {:ok, row} = Indexers.create(nil, attrs(overrides), secrets)
    row
  end

  defp stored(id), do: Repo.get!(ConfiguredIndexer, id)

  # Each refusal's {message, validation tag} on `field`.
  defp refusals(changeset, field) do
    for {^field, {message, opts}} <- changeset.errors, do: {message, opts[:validation]}
  end

  defp envelope(id) do
    {:ok, json} = SecretCodec.decode(stored(id).secrets_ciphertext)
    Jason.decode!(json)
  end

  # A ciphertext made under another Vault key, as after a SECRET_KEY_BASE change.
  defp other_key_ciphertext(plaintext) do
    {:ok, ciphertext} =
      GCM.encrypt(plaintext,
        key: :crypto.hash(:sha256, "another secret_key_base"),
        tag: "AES.GCM.V1"
      )

    Base.encode64(ciphertext)
  end

  defp put_ciphertext!(id, ciphertext) do
    {1, _} =
      Repo.update_all(from(c in ConfiguredIndexer, where: c.id == ^id),
        set: [secrets_ciphertext: ciphertext]
      )
  end

  defp undecryptable!(overrides \\ %{}) do
    row = create!(overrides)

    other_key_ciphertext(
      Jason.encode!(%{"scope" => "indexer_secrets", "id" => row.id, "values" => %{}})
    )
    |> then(&put_ciphertext!(row.id, &1))

    stored(row.id)
  end

  defp audits, do: Repo.all(from(a in AdminAudit, order_by: a.id))

  describe "create/3" do
    test "an API key is optional: a row without one stores no ciphertext" do
      row = create!(%{}, %{})

      assert stored(row.id).secrets_ciphertext == nil
      assert {:ok, %ConfiguredIndexer{secrets: %{}}} = Indexers.fetch_with_secrets(row.id)
    end

    # Cardigann creates pin a definition copy: `Cinder.IndexersCardigannTest` covers them.
    test "a Cardigann create with no mirror copy is refused on its definition" do
      cardigann = %{type: :cardigann, definition: "nyaasi.yml", api_path: nil}
      assert {:error, changeset} = Indexers.create(nil, attrs(cardigann), %{})

      assert refusals(changeset, :type) == []
      assert refusals(changeset, :definition) == [{"is invalid", :definition_not_in_mirror}]
      assert Repo.aggregate(ConfiguredIndexer, :count) == 0
    end

    test "refuses a missing API path and a definition on a Newznab or Torznab row" do
      for type <- [:newznab, :torznab] do
        assert {:error, changeset} = Indexers.create(nil, attrs(%{type: type, api_path: nil}))
        assert refusals(changeset, :api_path) == [{"can't be blank", :required}]

        assert {:error, changeset} =
                 Indexers.create(nil, attrs(%{type: type, definition: "nyaasi"}))

        assert refusals(changeset, :definition) == [{"is invalid", :definition_type}]
      end
    end

    test "an unknown secret field, or a value that is not text, is refused on secrets" do
      for secrets <- [%{"password" => "x"}, %{"api_key" => 42}] do
        assert {:error, changeset} = Indexers.create(nil, attrs(), secrets)
        assert refusals(changeset, :secrets) == [{"is invalid", :secret_fields}]
      end

      assert Repo.aggregate(ConfiguredIndexer, :count) == 0
    end
  end

  defp refused_on_create(field, value) do
    {:error, changeset} = Indexers.create(nil, attrs(%{field => value}))
    refusals(changeset, field)
  end

  describe "validation" do
    test "base URL: refuses userinfo, a query, a fragment, another scheme and no host" do
      for {url, tag} <- [
            {"https://user:pw@indexer.example", :base_url_userinfo},
            {"https://indexer.example/?apikey=x", :base_url_query},
            {"https://indexer.example?", :base_url_query},
            {"https://indexer.example/#f", :base_url_fragment},
            {"ftp://indexer.example", :base_url_scheme},
            {"indexer.example/api", :base_url_scheme},
            {"https://", :base_url_host},
            {"http:///path", :base_url_host},
            {"http://indexer.example:0", :base_url_port},
            {"http://indexer.example:65536", :base_url_port},
            {"https://indexer .example", :base_url_format},
            {<<"https://indexer.example/", 0xFF>>, :base_url_format}
          ] do
        assert {url, refused_on_create(:base_url, url)} == {url, [{"is invalid", tag}]}
      end

      for url <- [
            "https://indexer.example",
            "http://prowlarr:9696/3/",
            "http://indexer.example:1",
            "http://indexer.example:65535"
          ] do
        assert {:ok, %ConfiguredIndexer{base_url: ^url}} =
                 Indexers.create(nil, attrs(%{base_url: url}))
      end
    end

    test "API path: refuses a host, a scheme, no leading slash, a query and a fragment" do
      for {path, tag} <- [
            {"//evil.example/api", :api_path_authority},
            {"http://x/api", :api_path_plain},
            {"api", :api_path_plain},
            {"/api?x=1", :api_path_plain},
            {"/api#f", :api_path_plain},
            {"/a pi", :api_path_format}
          ] do
        assert {path, refused_on_create(:api_path, path)} == {path, [{"is invalid", tag}]}
      end

      assert {:ok, %ConfiguredIndexer{api_path: "/api"}} =
               Indexers.create(nil, attrs(%{api_path: "/api"}))
    end

    test "additional parameters: refuses apikey and passkey in any case or encoding" do
      for params <- [
            "&apikey=x",
            "&ApiKey=x",
            "&passkey=x",
            "&cat=2000&APIKEY=x",
            "&%61pikey=x",
            "& apikey =x",
            "?apikey=x",
            "cat=2000;apikey=x"
          ] do
        settings = %{"additional_parameters" => params}

        assert {params, refused_on_create(:settings, settings)} ==
                 {params, [{"is invalid", :credential_parameter}]}
      end

      assert {:ok, %ConfiguredIndexer{}} =
               Indexers.create(nil, attrs(%{settings: %{"additional_parameters" => "&cat=2000"}}))
    end

    # #1924: a PHP indexer reads `apikey[]=x` as its `apikey`, so a name whose part before its
    # first `[`, trimmed, is a credential name is one too, as the request path's drop reads it.
    test "additional parameters: refuses apikey and passkey as a PHP array name too" do
      for value <- [
            "&apikey[]=x",
            "&ApiKey[0]=x",
            "&%61pikey%5B%5D=x",
            "&passkey[x]=x",
            "&+apikey+[]=x",
            "&apikey%20[]=x",
            "&cat=2000;passkey[0]=x"
          ] do
        assert {value, ConfiguredIndexer.parameters_refusal(value)} ==
                 {value, :credential_parameter}
      end

      # Another name, or one that only starts or ends with a credential name, passes.
      for value <- ["&tags[]=a", "&apikeys[]=x", "&xapikey[]=x", "&passkeys[0]=x", "&api[key]=x"] do
        assert {value, ConfiguredIndexer.parameters_refusal(value)} == {value, nil}
      end
    end

    # A row stored before #1924 with such a value keeps it, and an edit or a toggle that leaves
    # the field as stored is refused until the admin clears it.
    test "additional parameters: a row stored with apikey[] refuses an edit and a toggle until cleared" do
      row = create!(%{settings: %{"additional_parameters" => "&cat=2000"}})

      Repo.update_all(from(c in ConfiguredIndexer, where: c.id == ^row.id),
        set: [settings: %{"additional_parameters" => "&apikey[]=x&maxage=5"}]
      )

      assert {:error, edited} = Indexers.update(nil, row.id, 1, %{name: "Typed"})
      assert {:error, toggled} = Indexers.set_enabled(nil, row.id, 1, false)

      for changeset <- [edited, toggled],
          do: assert(refusals(changeset, :settings) == [{"is invalid", :credential_parameter}])

      assert %{lock_version: 1, enabled: true} = stored(row.id)

      assert {:ok, %{settings: %{"additional_parameters" => ""}}} =
               Indexers.update(nil, row.id, 1, %{settings: %{"additional_parameters" => ""}})

      assert {:ok, %{enabled: false}} = Indexers.set_enabled(nil, row.id, 2, false)
    end
  end

  describe "secrets at rest" do
    test "the ciphertext's plaintext names scope indexer_secrets and the row's id" do
      row = create!()

      assert envelope(row.id) == %{
               "scope" => "indexer_secrets",
               "id" => row.id,
               "values" => %{"api_key" => @key}
             }

      refute stored(row.id).secrets_ciphertext =~ @key
    end

    test "a ciphertext copied from row A to row B reads as unreadable on B" do
      a = create!()
      b = create!(%{}, %{"api_key" => "b-key"})
      put_ciphertext!(b.id, stored(a.id).secrets_ciphertext)

      assert {:ok, %{secrets: %{"api_key" => @key}}} = Indexers.fetch_with_secrets(a.id)
      assert Indexers.fetch_with_secrets(b.id) == {:error, :undecryptable_secrets}
    end

    test "a ciphertext of another scope, or with values that are not text, reads as unreadable" do
      row = create!()

      for envelope <- [
            %{"scope" => "indexer_cookies", "id" => row.id, "values" => %{"api_key" => @key}},
            %{"scope" => "indexer_secrets", "id" => row.id, "values" => %{"api_key" => 1}},
            %{"scope" => "indexer_secrets", "id" => row.id, "values" => "x"},
            %{"scope" => "indexer_secrets", "values" => %{"api_key" => @key}}
          ] do
        put_ciphertext!(row.id, SecretCodec.encode(Jason.encode!(envelope)))

        assert {envelope, Indexers.fetch_with_secrets(row.id)} ==
                 {envelope, {:error, :undecryptable_secrets}}
      end

      put_ciphertext!(row.id, SecretCodec.encode("not json"))
      assert Indexers.fetch_with_secrets(row.id) == {:error, :undecryptable_secrets}
    end

    test "a ciphertext made under another Vault key reads as unreadable" do
      row = undecryptable!()
      assert Indexers.fetch_with_secrets(row.id) == {:error, :undecryptable_secrets}
    end

    test "inspect/1 of a configured indexer and of its changeset shows no key and no ciphertext" do
      row = create!()
      ciphertext = stored(row.id).secrets_ciphertext
      {:ok, read} = Indexers.fetch_with_secrets(row.id)

      # The controls: the struct holds both values.
      assert read.secrets == %{"api_key" => @key}
      assert read.secrets_ciphertext == ciphertext
      refute inspect(read) =~ @key
      refute inspect(read) =~ ciphertext

      changeset =
        Ecto.Changeset.change(%ConfiguredIndexer{},
          secrets_ciphertext: ciphertext,
          secrets: %{"api_key" => @key}
        )

      # The controls: the changeset carries both as changes.
      assert changeset.changes.secrets_ciphertext == ciphertext
      assert changeset.changes.secrets == %{"api_key" => @key}
      refute inspect(changeset) =~ @key
      refute inspect(changeset) =~ ciphertext
    end
  end

  describe "update/5 and the ciphertext" do
    test "an edit of the name, the priority, the enable toggle or the base URL keeps the ciphertext" do
      for edit <- [
            %{name: "Renamed"},
            %{priority: 3},
            %{enabled: false},
            %{base_url: "https://moved.example"}
          ] do
        row = create!()
        before = stored(row.id).secrets_ciphertext

        assert {:ok, _} = Indexers.update(nil, row.id, 1, edit)
        assert {edit, stored(row.id).secrets_ciphertext} == {edit, before}
      end
    end

    test "a blank key keeps the stored one, byte for byte" do
      row = create!()
      before = stored(row.id).secrets_ciphertext

      for secrets <- [%{"api_key" => ""}, %{"api_key" => "   "}, %{"api_key" => nil}] do
        assert {:ok, _} = Indexers.update(nil, row.id, stored(row.id).lock_version, %{}, secrets)
        assert stored(row.id).secrets_ciphertext == before
      end
    end

    # Re-entering a key the indexer had rejected is how an admin says it works again, so the
    # counters a rejection waits on must rise.
    test "re-entering the stored key counts as a key set" do
      row = create!()
      before = stored(row.id)

      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{}, %{"api_key" => @key})

      after_edit = stored(row.id)
      refute after_edit.secrets_ciphertext == before.secrets_ciphertext
      assert envelope(row.id)["values"] == %{"api_key" => @key}
      assert %{credentials_version: 2, config_version: 2, lock_version: 2} = after_edit
      assert [%AdminAudit{detail: %{"secrets" => ["api_key"]}}] = audits()
    end

    test "a clear of a row with no key changes nothing" do
      row = create!(%{}, %{})

      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{}, %{"clear_api_key" => "true"})

      assert %{secrets_ciphertext: nil, credentials_version: 1, config_version: 1} =
               stored(row.id)

      assert audits() == []
    end

    test "a key that is not UTF-8 text is refused on secrets and named nowhere" do
      row = create!()
      key = <<0xFF>> <> "SECRET-BYTES"

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{}, %{"api_key" => key})
      assert refusals(changeset, :secrets) == [{"is invalid", :secret_fields}]
      refute inspect(changeset, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
      assert envelope(row.id)["values"] == %{"api_key" => @key}
    end

    test "an edit that fails validation gets no new ciphertext in its changes" do
      row = create!()

      assert {:error, changeset} =
               Indexers.update(nil, row.id, 1, %{base_url: "ftp://x"}, %{"api_key" => "new-key"})

      refute Map.has_key?(changeset.changes, :secrets_ciphertext)
    end

    test "an edit the database refuses on a taken name returns no new ciphertext" do
      taken = create!()
      row = create!()

      assert {:error, changeset} =
               Indexers.update(nil, row.id, 1, %{name: taken.name}, %{"api_key" => "new-key"})

      assert [{"has already been taken", _}] = Keyword.get_values(changeset.errors, :name)
      refute Map.has_key?(changeset.changes, :secrets_ciphertext)
      assert stored(row.id).secrets_ciphertext == row.secrets_ciphertext
    end

    test "a secrets key among the plain attrs stays out of the changeset" do
      row = create!()

      for attrs <- [%{"secrets" => %{"api_key" => "smuggled"}}, %{secrets: %{"api_key" => "s"}}] do
        changeset = ConfiguredIndexer.edit_changeset(row, attrs)
        refute Map.has_key?(changeset.params, "secrets")
      end
    end

    test "a key set decrypts, merges and encrypts again; a clear empties it" do
      row = create!()

      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{}, %{"api_key" => "new-key"})
      assert envelope(row.id)["values"] == %{"api_key" => "new-key"}

      assert {:ok, _} = Indexers.update(nil, row.id, 2, %{}, %{"clear_api_key" => "true"})
      assert stored(row.id).secrets_ciphertext == nil
      assert {:ok, %{secrets: %{}}} = Indexers.fetch_with_secrets(row.id)
    end

    test "a typed key wins over a ticked clear; an unticked clear keeps the key" do
      row = create!()

      assert {:ok, _} =
               Indexers.update(nil, row.id, 1, %{}, %{
                 "api_key" => "typed",
                 "clear_api_key" => "true"
               })

      assert envelope(row.id)["values"] == %{"api_key" => "typed"}

      assert {:ok, _} = Indexers.update(nil, row.id, 2, %{}, %{"clear_api_key" => "false"})
      assert envelope(row.id)["values"] == %{"api_key" => "typed"}
    end

    test "the type and the definition are fixed at create" do
      row = create!()

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{type: :torznab})
      assert refusals(changeset, :type) == [{"is invalid", :fixed_at_create}]

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{definition: "nyaasi"})
      assert {"is invalid", :fixed_at_create} in refusals(changeset, :definition)

      assert stored(row.id).type == :newznab
    end

    test "an edit runs the same validation as a create" do
      row = create!()

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{priority: 51})
      assert [{_, :number}] = refusals(changeset, :priority)

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{api_path: "//evil/api"})
      assert refusals(changeset, :api_path) == [{"is invalid", :api_path_authority}]

      assert stored(row.id).priority == 25
    end
  end

  describe "update/5 on secrets that do not decrypt" do
    test "a key set writes a new ciphertext, and a key clear leaves none" do
      row = undecryptable!()
      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{}, %{"api_key" => "fresh"})
      assert envelope(row.id)["values"] == %{"api_key" => "fresh"}

      row = undecryptable!()
      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{}, %{"clear_api_key" => "on"})
      assert stored(row.id).secrets_ciphertext == nil
    end

    test "a name edit succeeds and keeps the ciphertext" do
      row = undecryptable!()

      assert {:ok, _} = Indexers.update(nil, row.id, 1, %{name: "Renamed"}, %{"api_key" => ""})
      assert stored(row.id).name == "Renamed"
      assert stored(row.id).secrets_ciphertext == row.secrets_ciphertext
    end
  end

  describe "saves and races" do
    test "two edits opened with the same lock_version: the second is refused and writes nothing" do
      row = create!()

      assert {:ok, %{lock_version: 2}} = Indexers.update(nil, row.id, 1, %{name: "First"})

      assert {:error, changeset} =
               Indexers.update(nil, row.id, 1, %{name: "Second"}, %{"api_key" => "k"})

      assert [{"is invalid", opts}] = for({:lock_version, error} <- changeset.errors, do: error)
      assert opts[:stale] == true
      assert %{name: "First", lock_version: 2} = stored(row.id)
      assert envelope(row.id)["values"] == %{"api_key" => @key}
      assert audits() == []
    end

    test "a no-op save advances the lock, and a stale no-op is refused" do
      row = create!()

      assert {:ok, %{lock_version: 2}} = Indexers.update(nil, row.id, 1, %{})
      assert stored(row.id).lock_version == 2

      assert {:error, changeset} = Indexers.update(nil, row.id, 1, %{})
      assert [{"is invalid", [stale: true]}] = for({:lock_version, e} <- changeset.errors, do: e)
      assert stored(row.id).lock_version == 2
    end
  end

  # #1697: a refused base URL, API path or settings value can carry a credential, so the
  # returned changeset holds none of it. `inspect/1` of a changeset omits its params, so each
  # case reads `params` apart.
  describe "a refused value" do
    @credential "SYNTH-cred-6b2f9a"

    @refused [
      {:base_url, "https://u:#{@credential}@indexer.example", :base_url_userinfo},
      {:base_url, "https://indexer.example/?apikey=#{@credential}", :base_url_query},
      {:base_url, "https://indexer.example/##{@credential}", :base_url_fragment},
      {:base_url, "ftp://u:#{@credential}@indexer.example", :base_url_scheme},
      {:base_url, "http://u:#{@credential}@/path", :base_url_host},
      {:base_url, "https://u:#{@credential}@indexer.example:99999", :base_url_port},
      {:base_url, "https://u:#{@credential}@indexer example", :base_url_format},
      {:api_path, "/api?apikey=#{@credential}", :api_path_plain},
      {:settings, %{"additional_parameters" => "&apikey=#{@credential}"}, :credential_parameter},
      {:settings, %{"additional_parameters" => "&passkey=#{@credential}"}, :credential_parameter},
      {:settings, %{"additional_parameters" => "&ApiKey=#{@credential}"}, :credential_parameter},
      {:settings, %{"additional_parameters" => "&apikey[]=#{@credential}"},
       :credential_parameter},
      {:settings, %{"additional_parameters" => "&ApiKey[0]=#{@credential}"},
       :credential_parameter},
      {:settings, %{"additional_parameters" => "&%61pikey%5B%5D=#{@credential}"},
       :credential_parameter},
      {:settings, %{"additional_parameters" => "&passkey[x]=#{@credential}"},
       :credential_parameter},
      {:settings, %{"additional_parameters" => "&apikey=#{@credential}#x"}, :parameter_format},
      {:settings, %{"additional_parameters" => "&apikey=#{@credential}\r\n"}, :settings_values},
      {:settings, %{"additional_parameters" => "&apikey=#{@credential}", "other" => "x"},
       :settings_keys}
    ]

    # The case's tag is among the field's refusals, and neither the params, the changes nor
    # inspect/1 of the changeset holds the credential. The field's param stays as "", so a form
    # renders it empty rather than the stored value.
    defp assert_dropped(changeset, {field, value, tag}) do
      label = "#{field} #{inspect(tag)}"
      assert {label, tag in Enum.map(refusals(changeset, field), &elem(&1, 1))} == {label, true}
      assert {label, Map.fetch!(changeset.params, Atom.to_string(field))} == {label, ""}
      refute Map.has_key?(changeset.changes, field), label
      # The control: the case typed the credential.
      assert inspect(value) =~ @credential, label

      for {part, text} <- [
            params: inspect(changeset.params, limit: :infinity, printable_limit: :infinity),
            changes: inspect(changeset.changes, limit: :infinity, printable_limit: :infinity),
            changeset: inspect(changeset, limit: :infinity, printable_limit: :infinity)
          ] do
        refute text =~ @credential, "#{label}: #{part}"
      end
    end

    test "a create holds no part of it and writes nothing" do
      for {field, value, _tag} = refused <- @refused do
        assert {:error, changeset} = Indexers.create(nil, attrs(%{field => value}), %{})
        assert_dropped(changeset, refused)
      end

      assert Repo.aggregate(ConfiguredIndexer, :count) == 0
    end

    test "an edit holds no part of it and writes nothing" do
      row =
        create!(%{
          base_url: "https://saved.example",
          settings: %{"additional_parameters" => "&cat=2000"}
        })

      before = stored(row.id)

      for {field, value, _tag} = refused <- @refused do
        assert {:error, changeset} =
                 Indexers.update(nil, row.id, row.lock_version, %{field => value, name: "Typed"})

        assert_dropped(changeset, refused)
        # The control: the changes hold the edit's other typed field.
        assert changeset.changes.name == "Typed"
      end

      assert stored(row.id) == before
    end

    test "the changeset's form reads a refused base URL as \"\", never the saved value" do
      row = create!(%{base_url: "https://saved.example"})
      refused = "https://u:#{@credential}@indexer.example"

      assert {:error, created} = Indexers.create(nil, attrs(%{base_url: refused}))

      assert {:error, edited} =
               Indexers.update(nil, row.id, row.lock_version, %{base_url: refused})

      for changeset <- [created, edited] do
        assert Form.input_value(Component.to_form(changeset), :base_url) == ""
      end
    end

    test "a stale save and a secrets error keep both refusals and hold no part of it" do
      refused = {:base_url, "https://u:#{@credential}@indexer.example", :base_url_userinfo}
      {field, value, _tag} = refused
      row = create!()
      {:ok, _} = Indexers.update(nil, row.id, row.lock_version, %{name: "Moved on"})

      assert {:error, stale} = Indexers.update(nil, row.id, row.lock_version, %{field => value})
      assert [{"is invalid", [stale: true]}] = for({:lock_version, e} <- stale.errors, do: e)
      assert_dropped(stale, refused)

      fresh = stored(row.id)

      for result <- [
            Indexers.create(nil, attrs(%{field => value}), %{"nosuch" => "x"}),
            Indexers.update(nil, fresh.id, fresh.lock_version, %{field => value}, %{
              "nosuch" => "x"
            })
          ] do
        assert {:error, changeset} = result
        assert refusals(changeset, :secrets) == [{"is invalid", :secret_fields}]
        assert_dropped(changeset, refused)
      end

      assert stored(row.id) == fresh
      assert Repo.aggregate(ConfiguredIndexer, :count) == 1
    end

    # #1821: a write refused on its type holds neither its typed API path nor its settings,
    # whatever they hold: a create with a missing or unknown type runs no check on them.
    @unchecked %{
      api_path: "/api?apikey=#{@credential}",
      settings: %{"additional_parameters" => "&apikey=#{@credential}"}
    }

    defp tags(changeset),
      do:
        Enum.sort(
          for {field, {_message, opts}} <- changeset.errors, do: {field, opts[:validation]}
        )

    test "a write refused on its type holds no part of its API path or settings" do
      row = create!()
      before = stored(row.id)
      typed = Map.put(@unchecked, :name, "Typed")

      edit = fn type ->
        Indexers.update(nil, row.id, row.lock_version, Map.put(typed, :type, type))
      end

      for {label, write, tags} <- [
            {"create, no type", fn -> Indexers.create(nil, Map.delete(attrs(typed), :type)) end,
             [type: :required]},
            {"create, nil", fn -> Indexers.create(nil, attrs(Map.put(typed, :type, nil))) end,
             [type: :required]},
            {"create, unknown",
             fn -> Indexers.create(nil, attrs(Map.put(typed, :type, "nosuch"))) end,
             [type: :inclusion]},
            {"create_imported, nil",
             fn -> Indexers.create_imported(nil, attrs(Map.put(typed, :type, nil)), %{}, 7) end,
             [type: :required]},
            {"update, nil", fn -> edit.(nil) end, [type: :fixed_at_create]},
            {"update, cardigann", fn -> edit.("cardigann") end,
             [definition: :required, type: :fixed_at_create]},
            {"update, unknown", fn -> edit.("nosuch") end,
             [api_path: :api_path_plain, settings: :credential_parameter, type: :inclusion]},
            {"update, torznab", fn -> edit.("torznab") end,
             [api_path: :api_path_plain, settings: :settings_keys, type: :fixed_at_create]}
          ] do
        assert {:error, changeset} = write.()
        assert {label, tags(changeset)} == {label, tags}

        assert {label, changeset.params["api_path"], changeset.params["settings"]} ==
                 {label, "", ""}

        refute Map.has_key?(changeset.changes, :api_path), label
        refute Map.has_key?(changeset.changes, :settings), label

        for {part, text} <- [
              params: inspect(changeset.params, limit: :infinity, printable_limit: :infinity),
              changes: inspect(changeset.changes, limit: :infinity, printable_limit: :infinity),
              changeset: inspect(changeset, limit: :infinity, printable_limit: :infinity)
            ] do
          refute text =~ @credential, "#{label}: #{part}"
        end

        # The control: the changes keep the write's other typed field.
        assert {label, changeset.changes.name} == {label, "Typed"}
      end

      assert stored(row.id) == before
      assert Repo.aggregate(ConfiguredIndexer, :count) == 1
    end
  end

  describe "reads" do
    test "searchable/0: enabled rows only, by priority then id, without undecryptable ones" do
      b = create!(%{priority: 10})
      a = create!(%{priority: 5})
      c = create!(%{priority: 10})
      _disabled = create!(%{priority: 1, enabled: false})
      _unreadable = undecryptable!(%{priority: 1})

      assert [a.id, b.id, c.id] == Enum.map(Indexers.searchable(), & &1.id)
      assert Enum.all?(Indexers.searchable(), &(&1.secrets == %{"api_key" => @key}))
    end

    test "list/0: every row without secret values, each marked when they do not decrypt" do
      readable = create!(%{priority: 2})
      no_key = create!(%{priority: 3}, %{})
      unreadable = undecryptable!(%{priority: 1, enabled: false})

      assert [
               {unreadable.id, false, nil},
               {readable.id, true, nil},
               {no_key.id, true, nil}
             ] ==
               Enum.map(Indexers.list(), &{&1.id, &1.secrets_readable, &1.secrets})
    end
  end
end
