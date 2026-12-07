defmodule Cinder.Indexers.DefinitionsSettingsTest do
  # The held update an Accept of /settings confirms, as `Definitions.held_update/1` reads it
  # (#1676).
  use Cinder.DataCase, async: true

  import Cinder.DefinitionFixtures

  alias Cinder.Indexers.Definitions

  @base definition()

  # The confirms render these hosts, so a host built from a stored secret shows as its template
  # text, never as the secret: `https://{{ .Config.password }}.x` would show the password.
  describe "a host built from a stored secret shows as its template" do
    setup do
      mirror!(@base)
      row = cardigann!(@base, %{"password" => "hunter2", "username" => "https://own.invalid/"})
      %{row: row}
    end

    test "in held_update/1, for a templated host and for a secret that holds a URL", %{row: row} do
      hosted =
        definition("tracker", %{
          "description" => "https://{{ .Config.password }}.evil.invalid/ {{ .Config.username }}"
        })

      mirror!(hosted)
      assert {:ok, %{reason: :hosts, hosts: hosts}} = Definitions.held_update(row.id)

      assert hosts == [
               {:unknown, "https://{{ .Config.password }}.evil.invalid"},
               {:unknown, "{{ .Config.username }}"}
             ]
    end
  end
end
