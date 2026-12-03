defmodule Cinder.Test.FlokiXml do
  @moduledoc """
  The XML matcher `Cinder.Acquisition.Indexer.Cardigann.XmlRows` ran before #1870, kept as the
  oracle of `Cinder.Acquisition.Indexer.Cardigann.XmlTree.select/3`: `Saxy.SimpleForm` parses the
  text, every element gets its pre-order number as its first attribute and its local name, the
  elements whose text content holds a `:contains` needle get its marker attribute last, then
  `Floki.find/2` runs the compiled selector. The numbering and marking follow `main`'s code at
  `1031ff46`.
  """

  alias Cinder.Acquisition.Indexer.Cardigann.XmlSelector

  @token "oracle"

  @doc """
  The numbers of the elements `Floki.find/2` answers for `selector` on `text`, sorted, each once,
  as `XmlRows` read them before #1870 (Floki's walk over the tuples can answer out of document
  order). The selector is compiled with token `"oracle"`.
  """
  @spec find(String.t(), String.t()) :: [non_neg_integer()]
  def find(text, selector) do
    {:ok, %{whole: whole, needles: needles}} = XmlSelector.compile(selector, @token)
    marks = for {needle, n} <- Enum.with_index(needles), do: {"cinder-#{@token}-c#{n}", needle}
    {:ok, root} = Saxy.SimpleForm.parse_string(text, expand_entity: :keep)
    root |> annotate(marks) |> numbers(whole)
  end

  @doc "The numbers `Floki.find/2` answers for the rendered selector `whole` on `tree`, sorted."
  @spec numbers(tuple(), String.t()) :: [non_neg_integer()]
  def numbers(tree, whole) do
    tree
    |> Floki.find(whole)
    |> Enum.map(fn {_name, [{_id, id} | _attributes], _children} -> String.to_integer(id) end)
    |> Enum.sort()
    |> Enum.dedup()
  end

  @doc "`main`'s numbered and marked tree of a `Saxy.SimpleForm` root, under `marks`."
  @spec annotate(tuple(), [{String.t(), String.t()}]) :: tuple()
  def annotate(root, marks) do
    {tree, state} = number(root, %{id: 0, offset: 0, texts: [], ranges: %{}})
    text = IO.iodata_to_binary(state.texts)

    found =
      for {marker, needle} <- marks, do: {marker, byte_size(needle), occurrences(text, needle)}

    mark(tree, found, state.ranges)
  end

  defp number({name, attributes, children}, state) do
    id = state.id
    start = state.offset

    {kids, state} =
      Enum.map_reduce(children, %{state | id: id + 1}, fn
        child, state when is_binary(child) ->
          {child, %{state | offset: state.offset + byte_size(child), texts: [state.texts, child]}}

        child, state ->
          number(child, state)
      end)

    state = %{state | ranges: Map.put(state.ranges, id, {start, state.offset})}
    {{local(name), [{"cinder-#{@token}-id", Integer.to_string(id)} | attributes], kids}, state}
  end

  # Where each occurrence starts, overlapping ones included, as `main` kept them.
  defp occurrences(_text, ""), do: []

  defp occurrences(text, needle) do
    Stream.unfold(0, fn from ->
      case :binary.match(text, needle, scope: {from, byte_size(text) - from}) do
        {at, _size} -> {at, at + 1}
        :nomatch -> nil
      end
    end)
    |> Enum.to_list()
  end

  defp mark({name, [{_key, id} | _] = attributes, children}, found, ranges) do
    {start, stop} = Map.fetch!(ranges, String.to_integer(id))

    earned =
      for {marker, size, starts} <- found,
          size == 0 or Enum.any?(starts, &(&1 >= start and &1 + size <= stop)),
          do: {marker, ""}

    {name, attributes ++ earned, Enum.map(children, &mark(&1, found, ranges))}
  end

  defp mark(text, _found, _ranges) when is_binary(text), do: text

  defp local(name) do
    case String.split(name, ":") do
      [_one] -> name
      parts -> List.last(parts)
    end
  end
end
