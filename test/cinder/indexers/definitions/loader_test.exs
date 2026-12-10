defmodule Cinder.Indexers.Definitions.LoaderTest do
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Definitions.Loader

  # The smallest definition that loads: every required key, `settings: []` so that Prowlarr's
  # username and password settings stay out, and a search with no path, so no feature is in use.
  @base %{
    "id" => "cindertest",
    "name" => "Cinder Test",
    "description" => "Written for Cinder's tests",
    "language" => "en-US",
    "type" => "public",
    "encoding" => "UTF-8",
    "links" => ["https://tracker.invalid/"],
    "settings" => [],
    "caps" => %{
      "modes" => %{"search" => ["q"]},
      "categorymappings" => [%{"id" => "1", "cat" => "Movies"}]
    },
    "search" => %{"rows" => %{"selector" => "tr"}, "fields" => %{"title" => %{"selector" => "a"}}}
  }

  # JSON is YAML, so a map written as JSON loads; its order is not file order.
  defp yaml(map), do: Jason.encode!(map)

  describe "the size cap" do
    test "a file one byte over the cap fails with :too_large, one at the cap loads" do
      text = yaml(@base) <> "\n#"
      at_cap = text <> String.duplicate("x", 524_288 - byte_size(text))

      assert byte_size(at_cap) == 524_288
      assert {:ok, %{unsupported: []}} = Loader.load(at_cap)
      assert Loader.load(at_cap <> "x") == {:error, :too_large}
    end
  end

  # The same definition as @base, written as block YAML, so a case can append lines to it.
  @base_yaml """
  ---
  id: cindertest
  name: Cinder Test
  description: Written for Cinder's tests
  language: en-US
  type: public
  encoding: UTF-8
  links:
    - https://tracker.invalid/
  caps:
    modes:
      search: [q]
    categorymappings:
      - {id: 1, cat: Movies}
  search:
    rows:
      selector: tr
    fields:
      title:
        selector: a
  """

  describe "refused YAML" do
    test "a second document fails with :yaml_second_document" do
      assert Loader.load(@base_yaml <> "---\nextra: 1\n") == {:error, :yaml_second_document}
      assert Loader.load(@base_yaml <> "...\n---\nextra: 1\n") == {:error, :yaml_second_document}
    end
  end

  describe "YAML that fails to load" do
    test "a top level that is not a mapping fails with :not_a_mapping" do
      for text <- ["", "# only a comment\n", "- a\n", "just text\n"] do
        assert {text, Loader.load(text)} == {text, {:error, :not_a_mapping}}
      end
    end
  end

  describe "slot typing" do
    test "a collection used as a key of a free-form mapping fails with {:wrong_type, path}" do
      text =
        String.replace(
          @base_yaml,
          "    title:\n      selector: a\n",
          "    ? [a]\n    : {selector: a}\n"
        )

      assert Loader.load(text) == {:error, {:wrong_type, [:search, :fields, 0]}}
    end
  end

  describe "the defaults Prowlarr fills in after reading the file" do
    test "no settings, or a null settings, reads Prowlarr's username and password settings" do
      for settings <- [:absent, nil] do
        base =
          if settings == :absent,
            do: Map.delete(@base, "settings"),
            else: put_in(@base, ["settings"], nil)

        assert {:ok, definition} = Loader.load(yaml(base))

        assert [
                 %{name: "username", label: "Username", type: "text", default: nil, options: []},
                 %{name: "password", label: "Password", type: "password", default: nil}
               ] = definition.settings

        assert definition.unsupported == []
      end
    end
  end

  describe "a definition with every recognised key" do
    # Every key of every record, each with a value other than its default.
    @filter_full %{"name" => "trim", "args" => ["a", "b"]}
    @selector_full %{
      "selector" => "a",
      "attribute" => "href",
      "optional" => true,
      "default" => "d",
      "case" => %{"x" => "y"},
      "remove" => "r",
      "text" => "t",
      "filters" => [@filter_full]
    }
    @selector_field_full %{
      "selector" => "a",
      "attribute" => "href",
      "remove" => "b",
      "usebeforeresponse" => true,
      "filters" => [@filter_full]
    }
    @error_full %{"path" => "/e", "selector" => "e", "message" => @selector_full}
    @full %{
      "id" => "cinderfull",
      "replaces" => ["old"],
      "name" => "Full",
      "description" => "Every key",
      "language" => "en-US",
      "type" => "private",
      "encoding" => "windows-1251",
      "followredirect" => true,
      "testlinktorrent" => false,
      "requestDelay" => 2.5,
      "links" => ["https://a.invalid/"],
      "legacylinks" => ["https://b.invalid/"],
      "certificates" => ["ab12"],
      "caps" => %{
        "categories" => %{"1" => "Movies"},
        "categorymappings" => [%{"id" => "2", "cat" => "TV", "desc" => "T", "default" => true}],
        "modes" => %{"search" => ["q"]},
        "allowrawsearch" => true,
        "allowtvsearchimdb" => true
      },
      "settings" => [
        %{
          "name" => "s",
          "label" => "S",
          "type" => "select",
          "default" => "1",
          "options" => %{"1" => "one"},
          "defaults" => ["1"]
        }
      ],
      "login" => %{
        "method" => "form",
        "cookies" => ["c=1"],
        "path" => "/l",
        "submitpath" => "/s",
        "form" => "f",
        "captcha" => %{"type" => "image", "selector" => "img", "input" => "cap"},
        "inputs" => %{"u" => "x"},
        "selectors" => true,
        "selectorinputs" => %{"t" => @selector_full},
        "getselectorinputs" => %{"g" => @selector_full},
        "error" => [@error_full],
        "test" => %{"path" => "/t", "selector" => "t"},
        "headers" => %{"H" => ["v"]}
      },
      "search" => %{
        "path" => "/p",
        "paths" => [
          %{
            "path" => "/q",
            "method" => "post",
            "followredirect" => true,
            "categories" => ["1"],
            "inputs" => %{"a" => "b"},
            "inheritinputs" => false,
            "queryseparator" => ";",
            "response" => %{"type" => "json", "noResultsMessage" => "none"}
          }
        ],
        "allowEmptyInputs" => true,
        "inputs" => %{"q" => "k"},
        "headers" => %{"H" => ["v"]},
        "keywordsfilters" => [@filter_full],
        "error" => [@error_full],
        "preprocessingfilters" => [@filter_full],
        "rows" =>
          Map.merge(@selector_full, %{
            "filters" => [%{"name" => "andmatch", "args" => "x"}],
            "after" => 1,
            "dateheaders" => @selector_full,
            "multiple" => true,
            "missingAttributeEqualsNoResults" => true,
            "count" => @selector_full
          }),
        "fields" => %{"title" => @selector_full}
      },
      "download" => %{
        "method" => "post",
        "before" => %{
          "path" => "/b",
          "pathselector" => @selector_field_full,
          "method" => "post",
          "inputs" => %{"a" => "b"},
          "queryseparator" => ";"
        },
        "selectors" => [@selector_field_full],
        "infohash" => %{
          "hash" => @selector_field_full,
          "title" => @selector_field_full,
          "usebeforeresponse" => true
        },
        "headers" => %{"H" => ["v"]}
      }
    }

    # JSON numbers and booleans read as text under the failsafe schema, like "x".
    # #2068: a starved CI runner can stretch this sweep past ExUnit's 60 s default while each
    # load still finishes. A hung load still fails the test at 300 s, outside trace mode.
    @tag timeout: 300_000
    test "load/1 raises on none of seven value shapes in any slot" do
      raised =
        for(
          path <- slot_paths(@full, []),
          value <- [nil, "x", ["x"], [nil], [%{}], %{}, %{"a" => nil}],
          do: {path, value}
        )
        |> Task.async_stream(
          fn {path, value} ->
            try do
              _answer = Loader.load(yaml(put_in(@full, path, value)))
              nil
            rescue
              error -> {path, value, Exception.message(error)}
            end
          end,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, result} -> List.wrap(result) end)

      assert raised == []
    end
  end

  # The Access path of every value in a JSON-shaped map, maps and lists included.
  defp slot_paths(map, path) when is_map(map) do
    Enum.flat_map(map, fn {key, value} -> [path ++ [key] | slot_paths(value, path ++ [key])] end)
  end

  defp slot_paths(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} ->
      at = path ++ [Access.at(index)]
      [at | slot_paths(value, at)]
    end)
  end

  defp slot_paths(_value, _path), do: []
end
