defmodule Cinder.Acquisition.Indexer.Cardigann.XmlSelector do
  @moduledoc ~S"""
  The gate a Cardigann selector on an XML search answer passes (#1678), and its parsed form,
  which `Cinder.Acquisition.Indexer.Cardigann.XmlTree.select/3` runs (#1870). Pure.

  Floki 0.38.5, the matcher until #1870, read a selector leniently: it dropped tokens it did not
  know, and answered nested `:has()`, `:not(:has())` and `:empty` wrongly without raising
  (#1612). So `compile/2` admits only a selector this strict grammar reads, which Floki answered
  as AngleSharp does, apart from the cases `XmlTree`'s moduledoc names:

  - a comma-separated list of selectors, each a chain of compound selectors joined by white
    space, `>`, `+` or `~`;
  - a compound selector: a type name or `*`, then any number of `#id`, `.class` and attribute
    selectors (`[name]`, or `[name<op>value]` with `=`, `~=`, `|=`, `^=`, `$=` or `*=` and a
    value that is a name or a quoted string), or those alone;
  - a name: ASCII letters, digits, `_` and `-`, starting with a letter, `_` or one `-` and a
    letter or `_`.

  `:contains(<text>)` goes first through `Cinder.Indexers.Selector.compile/2`, which turns it
  into a marker attribute and its text into a needle, as the HTML search reads it. Then:

  - any other pseudo-class is `{:error, {:xml_selector, name}}`, its name as written when it is
    1 to 32 ASCII letters or hyphens, so the load check reports "not supported: XML selector
    :has" for `:has`;
  - anything else the grammar does not read, and anything `Selector.compile/2` refuses (an
    escape, a comment, a quote that never closes, a template), is
    `{:error, {:xml_selector, :invalid}}`.
  """

  alias Cinder.Indexers.Selector

  @name ~r/\A-?[A-Za-z_][A-Za-z0-9_-]*/
  @pseudo ~r/\A([A-Za-z-]{1,32})(?![A-Za-z0-9_-])/
  @value ~r/\A(?:-?[A-Za-z_][A-Za-z0-9_-]*|"[^"]*"|'[^']*')/
  @operators [
    {"~=", :includes},
    {"|=", :dash},
    {"^=", :prefix},
    {"$=", :suffix},
    {"*=", :substring},
    {"=", :equal}
  ]

  @type code :: {:xml_selector, String.t() | :invalid}

  @typedoc """
  One compound selector: its type name (`nil` for none, `"*"`), the `#id` it names (the last one
  written, as Floki 0.38.5 read it), its classes, and its attribute selectors, each
  `{name, operator, value}` with a nil operator and value for `[name]` and the value unquoted.
  """
  @type compound :: %{
          type: String.t() | nil,
          id: String.t() | nil,
          classes: [String.t()],
          attributes: [{String.t(), operator() | nil, String.t() | nil}]
        }

  @type operator :: :equal | :includes | :dash | :prefix | :suffix | :substring
  @type combinator :: :descendant | :child | :adjacent | :sibling

  @typedoc "A chain of compound selectors, left to right, each with the combinator before it."
  @type chain :: [{combinator() | nil, compound()}]

  @doc """
  The rendered selector for `selector`, the needles of its markers, named with `token`, and the
  parsed form `Cinder.Acquisition.Indexer.Cardigann.XmlTree.select/3` reads: one chain per
  comma-separated selector. Or the refusal; see the moduledoc.
  """
  @spec compile(String.t(), String.t()) ::
          {:ok, %{whole: String.t(), needles: [String.t()], selectors: [chain()]}}
          | {:error, code()}
  def compile(selector, token) when is_binary(selector) and is_binary(token) do
    with {:ok, %{whole: whole, needles: needles}} <- gate(selector, token),
         {:ok, selectors} <- list(skip(whole), []) do
      {:ok, %{whole: whole, needles: needles, selectors: selectors}}
    end
  end

  defp gate(selector, token) do
    case Selector.compile(selector, token) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, _refusal} -> {:error, {:xml_selector, :invalid}}
    end
  end

  defp list(text, chains) do
    with {:ok, chain, rest} <- complex(text, nil, []) do
      case skip(rest) do
        "" -> {:ok, Enum.reverse([chain | chains])}
        "," <> more -> list(skip(more), [chain | chains])
        _other -> invalid()
      end
    end
  end

  defp complex(text, combinator, steps) do
    with {:ok, compound, rest} <- compound(text),
         do: after_compound(rest, [{combinator, compound} | steps])
  end

  defp after_compound(text, steps) do
    case skip(text) do
      <<char, more::binary>> when char in [?>, ?+, ?~] ->
        complex(skip(more), combinator(char), steps)

      "" ->
        {:ok, Enum.reverse(steps), text}

      "," <> _more ->
        {:ok, Enum.reverse(steps), text}

      trimmed when trimmed != text ->
        complex(trimmed, :descendant, steps)

      _no_space ->
        {:ok, Enum.reverse(steps), text}
    end
  end

  defp combinator(?>), do: :child
  defp combinator(?+), do: :adjacent
  defp combinator(?~), do: :sibling

  @empty %{type: nil, id: nil, classes: [], attributes: []}

  defp compound("*" <> rest), do: simples(rest, %{@empty | type: "*"}, true)

  defp compound(text) do
    case take(@name, text) do
      {:ok, name, rest} -> simples(rest, %{@empty | type: name}, true)
      :error -> simples(text, @empty, false)
    end
  end

  defp simples("#" <> rest, compound, _any?) do
    with {:ok, id, rest} <- need(@name, rest), do: simples(rest, %{compound | id: id}, true)
  end

  defp simples("." <> rest, compound, _any?) do
    with {:ok, class, rest} <- need(@name, rest),
         do: simples(rest, %{compound | classes: compound.classes ++ [class]}, true)
  end

  defp simples("[" <> rest, compound, _any?) do
    with {:ok, attribute, rest} <- attribute(skip(rest)),
         do: simples(rest, %{compound | attributes: compound.attributes ++ [attribute]}, true)
  end

  defp simples(":" <> rest, _compound, _any?) do
    case Regex.run(@pseudo, rest, capture: :all_but_first) do
      [name] -> {:error, {:xml_selector, name}}
      nil -> invalid()
    end
  end

  defp simples(rest, compound, true), do: {:ok, compound, rest}
  defp simples(_rest, _compound, false), do: invalid()

  defp attribute(text) do
    with {:ok, name, rest} <- need(@name, text) do
      case skip(rest) do
        "]" <> rest -> {:ok, {name, nil, nil}, rest}
        rest -> operator(name, rest)
      end
    end
  end

  defp operator(name, text) do
    with {op, atom} <- Enum.find(@operators, fn {op, _atom} -> String.starts_with?(text, op) end),
         rest = binary_part(text, byte_size(op), byte_size(text) - byte_size(op)),
         {:ok, value, rest} <- take(@value, skip(rest)),
         "]" <> rest <- skip(rest) do
      {:ok, {name, atom, unquote_value(value)}, rest}
    else
      _other -> invalid()
    end
  end

  defp unquote_value(<<quote, _rest::binary>> = value) when quote in [?", ?'],
    do: binary_part(value, 1, byte_size(value) - 2)

  defp unquote_value(value), do: value

  defp take(pattern, text) do
    case Regex.run(pattern, text) do
      [match] ->
        {:ok, match, binary_part(text, byte_size(match), byte_size(text) - byte_size(match))}

      nil ->
        :error
    end
  end

  defp need(pattern, text) do
    case take(pattern, text) do
      {:ok, match, rest} -> {:ok, match, rest}
      :error -> invalid()
    end
  end

  # CSS white space.
  defp skip(<<char, rest::binary>>) when char in [?\s, ?\t, ?\n, ?\r, ?\f], do: skip(rest)
  defp skip(text), do: text

  defp invalid, do: {:error, {:xml_selector, :invalid}}
end
