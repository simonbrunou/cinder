defmodule Cinder.Indexers.Definitions.LoadCheckTest do
  # check/2 starts the real parser worker; selectors/1 reads the loaded copy only.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Definitions.LoadCheck
  alias Cinder.Indexers.Definitions.Loader

  # The smallest copy that loads with no unsupported feature, as in LoaderTest.
  @base %{
    "id" => "cindertest",
    "name" => "Cinder Test",
    "description" => "Written for Cinder's tests",
    "language" => "en-US",
    "type" => "public",
    "encoding" => "UTF-8",
    "links" => ["https://tracker.invalid/"],
    "settings" => [],
    "caps" => %{"modes" => %{"search" => ["q"]}},
    "search" => %{"rows" => %{"selector" => "tr"}, "fields" => %{"title" => %{"selector" => "a"}}}
  }

  defp yaml(map), do: Jason.encode!(map)

  defp block(name),
    do: %{"selector" => "#{name}", "remove" => "#{name}-x", "case" => %{"#{name}-k" => "1"}}

  defp field(name), do: %{"selector" => "#{name}"}

  # One distinct selector in every place the engine hands lexbor.
  @every_place %{
    "login" => %{
      "path" => "/l",
      "form" => "login-form",
      "test" => %{"path" => "/t", "selector" => "login-test"},
      "captcha" => %{
        "type" => "image",
        "selector" => "login-captcha",
        "input" => "login-captcha-input"
      },
      "selectors" => true,
      "inputs" => %{"login-key" => "{{ .Config.username }}"},
      "error" => [%{"selector" => "login-error", "message" => %{"selector" => "login-message"}}],
      "selectorinputs" => %{"i" => %{"selector" => "login-input"}},
      "getselectorinputs" => %{"g" => %{"selector" => "login-get"}}
    },
    "download" => %{
      "selectors" => [
        %{"selector" => "dl-one", "remove" => "dl-one-x"},
        %{"selector" => "dl-two"}
      ],
      "before" => %{"path" => "/b", "pathselector" => %{"selector" => "dl-before"}},
      "infohash" => %{
        "hash" => %{"selector" => "dl-hash", "remove" => "dl-hash-x"},
        "title" => %{"selector" => "dl-title"}
      }
    }
  }

  defp every_place_copy(paths) do
    search = %{
      "paths" => paths,
      "error" => [%{"selector" => "s-error", "message" => %{"selector" => "s-message"}}],
      "rows" =>
        Map.merge(block("rows"), %{
          "dateheaders" => %{"selector" => "rows-date"},
          "count" => %{"selector" => "rows-count"}
        }),
      "fields" => %{"title" => block("f"), "size" => field("f-size")}
    }

    Map.put(Map.merge(@base, @every_place), "search", search)
  end

  # Every key path of the fixture, list indexes included, as LoaderTest walks @full.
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

  describe "the static pattern check" do
    defp fields_with(filters),
      do:
        put_in(@base, ["search", "fields"], %{
          "title" => %{"selector" => "a", "filters" => filters}
        })

    defp rx(name, pattern) when name == "regexp", do: %{"name" => name, "args" => pattern}
    defp rx(name, pattern), do: %{"name" => name, "args" => [pattern, "$1"]}

    # Hand-written copies shaped like the 31 v11 definitions whose 34 patterns do not compile as
    # written (Prowlarr/Indexers 56b20b19): where each pattern sits and the syntax it uses.
    @cyrillic "(\\([\\p{IsCyrillic}\\W]+\\))|(^[\\p{IsCyrillic}\\W\\d]+\\/ )|" <>
                "([\\p{IsCyrillic} \\-]+,+)|([\\p{IsCyrillic}]+)"
    @balancing "\\(((?>[^()]+|(?<o>)\\(|(?<-o>)\\))*(?(o)(?!)))(?<!\\bHONE)(?<=\\s*- [\\w]+)\\)$"

    defp v11_shapes do
      [
        {"rutor and 25 more", fields_with([rx("re_replace", @cyrillic)])},
        {"thepiratebay",
         put_in(@base, ["search", "keywordsfilters"], [
           rx("re_replace", "([\\p{IsCJKUnifiedIdeographs}\\W]+)")
         ])},
        {"keepfriends", fields_with([rx("regexp", "([\\u4e00-\\u9fff])")])},
        {"mikan",
         fields_with([rx("regexp", "(\\d{4}/\\d{1,2}/\\d{1,2}[\\s\\u00A0]+\\d{1,2}:\\d{2})")])},
        {"puntotorrent",
         fields_with([
           rx("re_replace", "(?i)T[\\s-_]?(\\d{1,2})(.*)\\[(\\d{1,2})[x|\\/|\\\\](\\d{1,2})\\]"),
           rx("re_replace", "(?i)T[\\s-_]?(\\d{1,2})\\b")
         ])},
        {"hawke-uno", fields_with([rx("re_replace", @balancing)])}
      ]
    end

    test "only the balancing-group copy among the v11 shapes stays not supported" do
      # Each list in full: the loader turns on `regexp`, `re_replace` and `keywordsfilters`
      # (#1671), so only the check's own code is left.
      expected = %{
        "rutor and 25 more" => [],
        "thepiratebay" => [],
        "keepfriends" => [],
        "mikan" => [],
        "puntotorrent" => [],
        "hawke-uno" => [regex: :dotnet_only]
      }

      for {name, copy} <- v11_shapes() do
        assert {:ok, definition} = LoadCheck.check(yaml(copy))
        assert {name, definition.unsupported} == {name, Map.fetch!(expected, name)}
      end
    end

    test "an unknown block name and a pattern that does not compile read as invalid" do
      for pattern <- ["\\p{IsFoo}", "(", "(?<n>a)", "\\C"] do
        copy = fields_with([rx("regexp", pattern)])

        assert {:ok, definition} = LoadCheck.check(yaml(copy))

        assert {pattern, definition.unsupported} ==
                 {pattern, [regex: :invalid]}
      end
    end
  end

  describe "check/2" do
    test "adds nothing to a copy whose selectors all pass" do
      assert {:ok, %{unsupported: []}} = LoadCheck.check(yaml(@base))
      # Its login and download add the loader's codes, and its selectors none.
      bytes = yaml(every_place_copy([%{"path" => "/"}]))
      assert {:ok, %{unsupported: [_code | _more] = codes}} = Loader.load(bytes)
      assert {:ok, %{unsupported: ^codes}} = LoadCheck.check(bytes)
    end

    test "answers the loader's answer otherwise unchanged" do
      bytes = yaml(@base)
      assert LoadCheck.check(bytes) == Loader.load(bytes)
    end

    test "reads a worker failure as one code for the whole copy" do
      assert {:ok, %{unsupported: [{:selector, :memory}]}} =
               LoadCheck.check(yaml(@base), max_memory_bytes: 1)
    end
  end

  # #1671: the features Nyaa.si and Torrent9 use, on definitions written for Cinder.
  describe "Cardigann slice (a)" do
    test "a .Result selector keeps its code on the rows, past the round cap, or beside an XML path" do
      result = "{{ if .Result.a }}td{{ else }}th{{ end }}"

      on_rows =
        put_in(@base, ["search", "rows", "selector"], "{{ if .Result.a }}tr{{ else }}tr{{ end }}")

      # e reads d, d reads c, c reads b, b reads a: four rounds after the first.
      chain =
        put_in(@base, ["search", "fields"], %{
          "a" => %{"selector" => "td"},
          "b" => %{"selector" => result},
          "c" => %{"selector" => String.replace(result, ".Result.a", ".Result.b")},
          "d" => %{"selector" => String.replace(result, ".Result.a", ".Result.c")},
          "e" => %{"selector" => String.replace(result, ".Result.a", ".Result.d")}
        })

      three = update_in(chain, ["search", "fields"], &Map.delete(&1, "e"))

      # An HTML path beside an XML one: the XML path renders the selector once.
      xml =
        @base
        |> put_in(["search", "paths"], [
          %{"path" => "/"},
          %{"path" => "rss", "response" => %{"type" => "xml"}}
        ])
        |> put_in(["search", "fields"], %{
          "a" => %{"selector" => "td"},
          "b" => %{"selector" => result}
        })

      for copy <- [on_rows, chain, xml] do
        assert {:ok, %{unsupported: unsupported}} = LoadCheck.check(yaml(copy))
        assert {:selector, :result_template} in unsupported
      end

      # The control: three rounds load.
      assert {:ok, %{unsupported: []}} = LoadCheck.check(yaml(three))
    end
  end

  # #1678: the JSON paths, the XML selectors and the pinned certificates.
  describe "the JSON, XML and certificate checks" do
    defp xml_copy(search_edit) do
      search = %{
        "paths" => [%{"path" => "/rss", "response" => %{"type" => "xml"}}],
        "rows" => %{"selector" => "rss > channel > item"},
        "fields" => %{
          "title" => %{"selector" => "title"},
          "seeders" => %{"selector" => "[name=seeders]", "attribute" => "value"},
          "free" => %{
            "selector" => "description:contains(Only Upload)",
            "case" => %{"*" => "1"}
          }
        }
      }

      Map.put(@base, "search", search_edit.(search))
    end

    defp check_codes(copy) do
      assert {:ok, %{unsupported: unsupported}} = LoadCheck.check(yaml(copy))
      unsupported
    end

    test "an XML pseudo-class other than :contains names itself, and bad syntax is :invalid" do
      for {edit, code} <- [
            {&put_in(&1, ["rows", "selector"], "item:has(title)"), {:xml_selector, "has"}},
            {&put_in(&1, ["fields", "title"], %{"selector" => "title:nth-child(2)"}),
             {:xml_selector, "nth-child"}},
            {&put_in(&1, ["fields", "free", "case"], %{"b:empty" => "1"}),
             {:xml_selector, "empty"}},
            {&put_in(&1, ["fields", "title"], %{"selector" => "a:not(:has(b))"}),
             {:xml_selector, "not"}},
            {&put_in(&1, ["fields", "title"], %{"selector" => "t|title"}),
             {:xml_selector, :invalid}},
            {&put_in(&1, ["fields", "title"], %{"selector" => ~S|t\:title|}),
             {:xml_selector, :invalid}},
            {&put_in(
               &1,
               ["rows", "selector"],
               "{{ if .Keywords }}item:empty{{ else }}item{{ end }}"
             ), {:xml_selector, "empty"}},
            {&put_in(&1, ["rows", "selector"], "{{ .Nope "), {:xml_selector, :invalid}}
          ] do
        assert check_codes(xml_copy(edit)) == [code]
      end
    end
  end

  # #1839: a template renders under each combination of blank and set for the variables it
  # names, up to six names.
  describe "the combinations of blank and set variables" do
    defp with_settings(copy, names),
      do: Map.put(copy, "settings", Enum.map(names, &%{"name" => &1, "type" => "text"}))

    # testing.md: a check that adds a LoadCheck code gets a sweep over every slot it reads. Each
    # copy holds a template in each slot the combinations render, and reads no code.
    # #2068: a starved CI runner can stretch this sweep past ExUnit's 60 s default while each
    # check still finishes. A hung check still fails the test at 300 s, outside trace mode.
    @tag timeout: 300_000
    test "raises on none of seven value shapes in any slot that holds a rendered template" do
      pick = &"{{ if .Config.x }}#{&1}{{ else }}#{&2}{{ end }}"

      html =
        @base
        |> with_settings(["x"])
        |> Map.put("search", %{
          "paths" => [%{"path" => "/"}],
          "rows" => %{"selector" => pick.("tr", "tbody tr")},
          "fields" => %{
            "title" => %{"selector" => "{{ if .Keywords }}td.a{{ else }}td.b{{ end }}"},
            "a" => %{"selector" => "td"},
            "b" => %{"selector" => "{{ if .Result.a }}#{pick.("td", "th")}{{ else }}th{{ end }}"},
            # A list renders through range only when set as a list.
            "cats" => %{"selector" => "{{ range .Categories }}td.c{{ . }}{{ end }}"}
          }
        })
        |> Map.put("download", %{
          "selectors" => [%{"selector" => pick.("a.dl", "a.magnet")}],
          "infohash" => %{
            "hash" => %{"selector" => pick.("td.h", "td.i")},
            "title" => %{"selector" => pick.("td.t", "td.u")}
          }
        })

      json =
        @base
        |> with_settings(["x"])
        |> Map.put("search", %{
          "paths" => [%{"path" => "/api", "response" => %{"type" => "json"}}],
          "rows" => %{
            "selector" => pick.("data", "$[0].data"),
            "attribute" => pick.("attributes", "attrs"),
            "count" => %{"selector" => pick.("$.total", "$.count")}
          },
          "fields" => %{
            "title" => %{"selector" => pick.("name", "title")},
            "tags" => %{
              "selector" => "tags",
              "filters" => [%{"name" => "jsonjoinarray", "args" => [pick.("$.v", "$.w"), ","]}]
            }
          }
        })

      xml =
        @base
        |> with_settings(["x"])
        |> Map.put("search", %{
          "paths" => [%{"path" => "/rss", "response" => %{"type" => "xml"}}],
          "rows" => %{"selector" => pick.("item", "channel > item")},
          "fields" => %{
            "title" => %{"selector" => pick.("title", "name")},
            "free" => %{"selector" => "description", "case" => %{pick.("b", "c") => "1"}},
            "size" => %{"selector" => "size", "remove" => pick.("b", "c")}
          }
        })

      assert {check_codes(html), check_codes(json), check_codes(xml)} == {[], [], []}

      problems =
        for(
          copy <- [html, json, xml],
          path <- slot_paths(copy, []),
          value <- [nil, "x", ["x"], [nil], [%{}], %{}, %{"a" => nil}],
          do: {copy, path, value}
        )
        |> Task.async_stream(
          fn {copy, path, value} ->
            try do
              case LoadCheck.check(yaml(put_in(copy, path, value))) do
                {:ok, %{unsupported: codes}} when is_list(codes) -> nil
                {:error, _reason} -> nil
                other -> {path, value, other}
              end
            rescue
              error -> {path, value, Exception.message(error)}
            end
          end,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, result} -> List.wrap(result) end)

      assert problems == []
    end
  end
end
