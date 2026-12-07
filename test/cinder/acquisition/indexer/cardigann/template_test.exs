defmodule Cinder.Acquisition.Indexer.Cardigann.TemplateTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.Template

  @now ~U[2026-11-25 19:45:30Z]

  defp render(template, variables, opts \\ []),
    do: Template.render(template, variables, @now, opts)

  defp url_encode(value), do: URI.encode(value, &URI.char_unreserved?/1)

  describe "text and simple variables" do
    test "text with no {{ comes back unchanged within the cap" do
      assert render("/search/x.html", %{}) == {:ok, "/search/x.html"}
      assert render("", %{}) == {:ok, ""}
    end

    test "a substituted value is never read again as template text" do
      vars = %{".Keywords" => "{{ .Config.apikey }}", ".Config.apikey" => "s3cr3t"}
      assert render("{{ .Keywords }}", vars) == {:ok, "{{ .Config.apikey }}"}
    end
  end

  describe "if" do
    test "a whitespace-only value and an empty list are false, a non-empty list true" do
      template = "{{ if .X }}A{{ else }}B{{ end }}"
      assert render(template, %{".X" => " \t "}) == {:ok, "B"}
      assert render(template, %{".X" => []}) == {:ok, "B"}
      assert render(template, %{".X" => ["1"]}) == {:ok, "A"}
      assert render(template, %{".X" => "x"}) == {:ok, "A"}
    end

    test "a condition that is not a variable is an error tag" do
      for template <- [
            ~S'{{ if "x" }}A{{ else }}B{{ end }}',
            "{{ if foo }}A{{ else }}B{{ end }}",
            "{{ if }}A{{ else }}B{{ end }}"
          ] do
        assert render(template, %{}) == {:error, {:template, :if_condition}}
      end
    end

    test "an if with no else, an else or end with no if, and an open block are error tags" do
      assert render("{{ if .X }}A{{ end }}", %{".X" => "1"}) ==
               {:error, {:template, :if_without_else}}

      assert render("A{{ else }}B", %{}) == {:error, {:template, :unexpected_else}}
      assert render("A{{ end }}", %{}) == {:error, {:template, :unexpected_end}}

      assert render("{{ if .X }}A{{ else }}B", %{".X" => "1"}) ==
               {:error, {:template, :unclosed_block}}

      assert render("{{ if .X }}A{{ else }}B{{ else }}C{{ end }}", %{".X" => "1"}) ==
               {:error, {:template, :unexpected_else}}
    end
  end

  describe "logic functions" do
    test "and, eq and ne nest, inner calls first" do
      template = ~S'{{ if and (eq .Result.a "1") (ne .Result.b "YES") }}x{{ else }}y{{ end }}'
      assert render(template, %{".Result.a" => "1", ".Result.b" => "NO"}) == {:ok, "x"}
      assert render(template, %{".Result.a" => "1", ".Result.b" => "YES"}) == {:ok, "y"}
      assert render(template, %{".Result.a" => "2", ".Result.b" => "NO"}) == {:ok, "y"}
    end

    test "and and or over literals alone are an error tag" do
      assert render(~S'{{ and "a" "b" }}', %{}) == {:error, {:template, :logic_arguments}}
      assert render(~S'{{ or "a" "b" }}', %{}) == {:error, {:template, :logic_arguments}}
    end

    test "a call with one argument, or an unparenthesized inner call, is an error tag" do
      assert render("{{ and .A }}", %{".A" => "1"}) == {:error, {:template, :logic_arguments}}

      assert render("{{ and .A eq .A .A }}", %{".A" => "1"}) ==
               {:error, {:template, :logic_arguments}}

      assert render(~S'{{ if and eq .A "1" .A }}T{{ else }}F{{ end }}', %{".A" => "1"}) ==
               {:error, {:template, :logic_arguments}}
    end
  end

  describe "re_replace, join and range" do
    test "range repeats its body per element, with the optional index" do
      vars = %{".Categories" => ["1_0", "1_2"]}
      assert render("{{ range .Categories }}c={{.}}&{{end}}", vars) == {:ok, "c=1_0&c=1_2&"}

      assert render("{{ range $i, $e := .Categories }}{{$i}}={{ . }};{{ end }}", vars) ==
               {:ok, "0=1_0;1=1_2;"}

      assert render("{{ range .Categories }}c={{.}}&{{end}}", %{".Categories" => []}) == {:ok, ""}
    end

    test "a value of the wrong shape is an error tag" do
      assert render(~S'{{ join .X "," }}', %{".X" => "a"}) == {:error, {:template, :not_a_list}}

      assert render("{{ range .X }}{{.}}{{end}}", %{".X" => nil}) ==
               {:error, {:template, :not_a_list}}

      assert render("{{ .X }}", %{".X" => ["a"]}) == {:error, {:template, :not_text}}

      assert render(~S'{{ re_replace .X "a" "b" }}', %{".X" => ["a"]}) ==
               {:error, {:template, :not_text}}
    end

    test "{{.}} outside a range, and an unknown action, are error tags" do
      assert render("{{.}}", %{}) == {:error, {:template, :unsupported_action}}
      assert render("{{ $i }}", %{}) == {:error, {:template, :unsupported_action}}

      assert render("{{ printf .X }}", %{".X" => "a"}) ==
               {:error, {:template, :unsupported_action}}

      assert render("{{- .X }}", %{".X" => "a"}) == {:error, {:template, :unsupported_action}}
      assert render("a {{ .X", %{".X" => "a"}) == {:error, {:template, :unclosed_action}}

      assert render(~S'{{ re_replace .X "a }}', %{".X" => "a"}) ==
               {:error, {:template, :unclosed_action}}

      assert render(~S'{{ re_replace .X "a" }}', %{".X" => "a"}) ==
               {:error, {:template, :unsupported_action}}
    end
  end

  # #1839: the names `Cinder.Indexers.Definitions.LoadCheck` combines blank and set.
  describe "variables/1" do
    test "lists each name once, in template order, from every construct and both if branches" do
      template =
        ~S'{{ .A }}{{ if .B }}{{ .C }}{{ else }}{{ .D }}{{ end }}' <>
          ~S'{{ if and .E (or .F "lit") }}x{{ else }}y{{ end }}' <>
          ~S'{{ if eq .G "v" }}x{{ else }}{{ ne .H .A }}{{ end }}' <>
          ~S'{{ join .I "," }}{{ re_replace .J "p" "r" }}' <>
          ~S'{{ range .K }}{{ . }}{{ .L }}{{ end }}{{ range $i, $e := .M }}{{$i}}{{ end }}' <>
          ~S'{{ or (and .N .O) .B }}'

      assert Template.variables(template) ==
               {:ok, ~w(.A .B .C .D .E .F .G .H .I .J .K .L .M .N .O)}
    end
  end

  describe "input of the wrong shape" do
    test "is an error tag, never a raise" do
      assert render(nil, %{}) == {:error, {:template, :invalid_input}}
      assert render("{{ .X }}", nil) == {:error, {:template, :invalid_input}}
      assert Template.render("x", %{}, nil) == {:error, {:template, :invalid_input}}
    end
  end

  describe "the modifier" do
    test "encodes each substituted value, never the template text" do
      opts = [modifier: &url_encode/1]

      assert render("/search/{{ .Keywords }}.html", %{".Keywords" => "a b"}, opts) ==
               {:ok, "/search/a%20b.html"}

      vars = %{".K" => "a b", ".L" => ["x y", "z"], ".F" => ".True"}
      assert render(~S'{{ re_replace .K "a" "c/" }}', vars, opts) == {:ok, "c%2F%20b"}
      assert render(~S'{{ join .L "+" }}', vars, opts) == {:ok, "x%20y%2Bz"}
      assert render("{{ range .L }}c={{.}}&{{end}}", vars, opts) == {:ok, "c=x%20y&c=z&"}
      assert render("{{ if .F }}a b/{{ else }}c{{ end }}", vars, opts) == {:ok, "a b/"}
      assert render("{{ or .K .F }}", vars, opts) == {:ok, "a%20b"}
    end

    test "leaves a range index unchanged" do
      vars = %{".L" => ["x"]}
      opts = [modifier: &("[" <> &1 <> "]")]
      assert render("{{ range $i, $e := .L }}{{$i}}={{.}}{{ end }}", vars, opts) == {:ok, "0=[x]"}
    end
  end

  describe "the output cap" do
    test "max_bytes lowers the cap and never raises it" do
      assert render("{{ .X }}", %{".X" => "abcd"}, max_bytes: 3) == {:error, :filter_output_cap}
      big = String.duplicate("a", 65_537)

      assert render("{{ .X }}", %{".X" => big}, max_bytes: 100_000) ==
               {:error, :filter_output_cap}
    end
  end
end
