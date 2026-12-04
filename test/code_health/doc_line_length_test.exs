defmodule Cinder.CodeHealth.DocLineLengthTest do
  # `mix format` never wraps the text of an `@moduledoc`, `@doc` or `@typedoc` heredoc, Credo's
  # `Readability.MaxLineLength` skips heredoc text, and `comment_line_length_test.exs` reads only
  # comments. On #1773 (PR #2013) an edit joined two moduledoc lines of `Newznab` into one of 122
  # characters, and only a reviewer saw it. This fence parses each .ex file under lib/, finds the
  # `"""` heredoc of each of those attributes (a string, interpolated or not, or a sigil), and
  # counts its source lines longer than 105 characters, skipping a Markdown table row (its first
  # non-blank character is `|`) and a line holding `://`. A file listed in @held may keep at most
  # its count from the day the fence landed; every other file keeps none. Forms the walk does not
  # follow include: a doc written as a one-line string, a `'''` charlist heredoc, an `@shortdoc`
  # or other attribute, a doc set through `Module.put_attribute/3`, and the lines after an
  # interpolation that holds a heredoc of its own, whose closing `"""` ends the walk.
  use Cinder.CodeHealthCase, async: true

  @max 105

  @held %{
    "lib/cinder/accounts.ex" => 1,
    "lib/cinder/accounts/plex_sign_in_watch.ex" => 1,
    "lib/cinder/acquisition/indexer/cardigann/dotnet_text.ex" => 1,
    "lib/cinder/acquisition/indexer/cardigann/rows.ex" => 1,
    "lib/cinder/acquisition/indexer_source/prowlarr.ex" => 1,
    "lib/cinder/acquisition/language.ex" => 1,
    "lib/cinder/acquisition/release_judge.ex" => 2,
    "lib/cinder/books.ex" => 1,
    "lib/cinder/books/grabs.ex" => 1,
    "lib/cinder/catalog/blocked_release.ex" => 3,
    "lib/cinder/catalog/media_server_seasons.ex" => 1,
    "lib/cinder/catalog/refresher.ex" => 2,
    "lib/cinder/catalog/season.ex" => 1,
    "lib/cinder/download/client/download_check.ex" => 1,
    "lib/cinder/download/content_policy.ex" => 1,
    "lib/cinder/download/source_removal.ex" => 1,
    "lib/cinder/indexers.ex" => 1,
    "lib/cinder/indexers/definitions.ex" => 1,
    "lib/cinder/indexers/definitions/load_check.ex" => 1,
    "lib/cinder/indexers/definitions/load_result.ex" => 1,
    "lib/cinder/indexers/definitions/source/github.ex" => 1,
    "lib/cinder/indexers/parity_run.ex" => 1,
    "lib/cinder/library/media_info/ffprobe.ex" => 1,
    "lib/cinder/library/upgrade.ex" => 1,
    "lib/cinder_web/components/core_components.ex" => 2,
    "lib/cinder_web/components/indexers_component.ex" => 1,
    "lib/cinder_web/components/manual_search_component.ex" => 1,
    "lib/cinder_web/live/activity_beacon_live.ex" => 1,
    "lib/cinder_web/live_helpers.ex" => 1
  }

  test "no file gains a doc line past #{@max} characters" do
    over =
      for path <- Path.wildcard("lib/**/*.ex"),
          lines = path |> File.read!() |> long_doc_lines(),
          length(lines) > Map.get(@held, path, 0),
          do: "#{path}: #{Enum.join(lines, ", ")} (held at #{Map.get(@held, path, 0)})"

    assert over == [],
           "These files hold more doc lines past #{@max} characters than they did. Wrap them " <>
             "at 98:\n" <> Enum.join(over, "\n")
  end

  test "a long line counts in each doc attribute and heredoc form" do
    long = String.duplicate("x", @max - 1)

    source = """
    defmodule M do
      @moduledoc \"\"\"
      #{long}
      \"\"\"

      @typedoc ~S\"\"\"
      #{long}
      \"\"\"
      @type t :: term()

      @doc \"\"\"
      \#{1}
      #{long}
      \"\"\"
      def f, do: :ok

      @doc ~s\"\"\"
      #{long}
      \"\"\"
      def g, do: :ok

      @doc(\"\"\"
      #{long}
      \"\"\")
      def h, do: :ok
    end
    """

    assert long_doc_lines(source) ==
             [
               "3:#{@max + 1}",
               "7:#{@max + 1}",
               "13:#{@max + 1}",
               "18:#{@max + 1}",
               "23:#{@max + 1}"
             ]
  end

  test "a line at the limit, a table row, a URL and text outside a doc heredoc do not count" do
    long = String.duplicate("x", @max - 1)

    source = """
    defmodule M do
      @moduledoc \"\"\"
      #{String.duplicate("x", @max - 2)}
      | #{long} |
      https://example.com/#{long}
      \"\"\"

      # @doc \"\"\"
      # #{long}

      @other \"\"\"
      #{long}
      \"\"\"

      @doc "#{long}"
      def f, do: "@doc \\\"\\\"\\\"\\n#{long}"

      def g do
        \"\"\"
        #{long}
        \"\"\"
      end
    end
    """

    assert long_doc_lines(source) == []
  end

  # "<line>:<width>" for each counted source line of the doc heredocs in `source`.
  defp long_doc_lines(source) do
    lines = String.split(source, "\n")

    source
    |> doc_heredocs()
    |> Enum.flat_map(fn line ->
      # The heredoc's text runs to the first line that opens with its closing `"""`.
      lines
      |> Enum.with_index(1)
      |> Enum.drop(line)
      |> Enum.take_while(fn {text, _number} ->
        not String.starts_with?(String.trim_leading(text), ~s("""))
      end)
    end)
    |> Enum.filter(fn {text, _number} -> counted?(text) end)
    |> Enum.map(fn {text, number} -> "#{number}:#{String.length(text)}" end)
  end

  # The opening line of each `@moduledoc`, `@doc` and `@typedoc` heredoc.
  defp doc_heredocs(source) do
    ast =
      Code.string_to_quoted!(source,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}},
        token_metadata: true
      )

    {_ast, acc} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{name, _, [{_, meta, _}]}]} = node, acc
        when name in [:moduledoc, :doc, :typedoc] ->
          if meta[:delimiter] == ~s("""),
            do: {node, [meta[:line] | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.sort(acc)
  end

  defp counted?(text) do
    String.length(text) > @max and not String.starts_with?(String.trim_leading(text), "|") and
      not String.contains?(text, "://")
  end
end
