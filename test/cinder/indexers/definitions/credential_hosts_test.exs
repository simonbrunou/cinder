defmodule Cinder.Indexers.Definitions.CredentialHostsTest do
  # `CredentialHosts.hosts/2` and the effective base URL (#1668; #1616 rule 5, #1620 point 10),
  # on definitions written for Cinder and read by the real loader.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Definitions.{CredentialHosts, Loader}

  defp loaded(extra) do
    %{
      "id" => "hosts",
      "name" => "Cinder Test hosts",
      "description" => "Written for Cinder's tests",
      "language" => "en-US",
      "type" => "private",
      "encoding" => "UTF-8",
      "links" => ["https://current.invalid/"],
      "legacylinks" => ["https://legacy.invalid/"],
      "settings" => [],
      "caps" => %{"modes" => %{"search" => ["q"]}},
      "search" => %{
        "rows" => %{"selector" => "tr"},
        "fields" => %{"title" => %{"selector" => "a"}}
      }
    }
    |> Map.merge(extra)
    |> Jason.encode!()
    |> Loader.load()
    |> then(fn {:ok, definition} -> definition end)
  end

  defp hosts(definition, base_url, settings \\ %{}),
    do:
      definition
      |> CredentialHosts.hosts(%{stored_url: base_url, settings: settings})
      |> Enum.sort()

  describe "hosts/2" do
    # The fill of `{{ .Config.sitelink }}` adds no host of its own: its value is the effective
    # base URL, whose host is always in the set.
    test "{{ .Config.sitelink }} reads the effective base URL, never a stored sitelink value" do
      definition =
        loaded(%{
          "links" => ["https://current.invalid/"],
          "legacylinks" => [],
          "settings" => [%{"name" => "sitelink", "type" => "text"}],
          "description" => "{{ .Config.sitelink }}details.php"
        })

      assert hosts(definition, "https://chosen.invalid/", %{
               "sitelink" => "https://stored-sitelink.invalid/"
             }) == ["chosen.invalid", "current.invalid"]
    end

    test "a filled userinfo never becomes the host, whatever its value holds" do
      definition =
        loaded(%{
          "legacylinks" => [],
          "settings" => [%{"name" => "password", "type" => "password"}],
          "description" => "https://user:{{ .Config.password }}@tracker.invalid/"
        })

      assert hosts(definition, "", %{"password" => "hun/ter2"}) ==
               ["current.invalid", "tracker.invalid"]
    end

    test "userinfo, a port, a trailing dot and upper case are dropped from a host" do
      definition =
        loaded(%{
          "legacylinks" => [],
          "description" =>
            "HTTPS://user:pass@Mixed.invalid:8443/x http://dot.invalid./ https://[::1]:9/ https:///none"
        })

      assert hosts(definition, "") ==
               ["[::1]", "current.invalid", "dot.invalid", "mixed.invalid"]
    end
  end
end
