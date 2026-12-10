defmodule Cinder.Indexers.DefinitionsSettingsTest do
  # The held update an Accept of /settings confirms, as `Definitions.held_update/1` reads it
  # (#1676).
  use Cinder.DataCase, async: true

  import Cinder.DefinitionFixtures

  alias Cinder.Indexers.Definitions

  @base definition()

  # The confirms render these hosts, so a host built from a stored secret that differs from the
  # copies' defaults shows as its template text, never as the secret:
  # `https://{{ .Config.password }}.x` would show the password.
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

  # #1792: the host is masked by where its text came from, so a secret cut at a stop character,
  # a `text` setting's secret and a secret the held copy no longer declares are masked too.
  describe "held_hosts/1 masks each host a stored secret other than a default fills" do
    @tracker "https://{{ .Config.password }}.tracker.invalid/"

    for {name, secrets, extra, masked} <- [
          {"a secret cut at a stop character", %{"password" => "Hun/ter2"}, %{},
           "https://{{ .Config.password }}.tracker.invalid"},
          {"a text setting's secret", %{"apikey" => "Mine"},
           %{"description" => "https://{{ .Config.apikey }}.api.invalid/"},
           "https://{{ .Config.apikey }}.api.invalid"},
          {"a secret the held copy no longer declares", %{"password" => "hunter2"},
           %{"settings" => Enum.reject(settings(), &(&1["name"] == "password"))},
           "https://{{ .Config.password }}.tracker.invalid"}
        ] do
      @secrets secrets
      @extra extra
      @masked masked
      test name do
        mirror!(@base)
        row = cardigann!(@base, @secrets)
        mirror!(definition("tracker", Map.merge(%{"description" => @tracker}, @extra)))

        assert Definitions.held_hosts(row.id) == {:ok, [{:unknown, @masked}]}
      end
    end
  end
end
