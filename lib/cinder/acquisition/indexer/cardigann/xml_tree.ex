defmodule Cinder.Acquisition.Indexer.Cardigann.XmlTree do
  @moduledoc ~S"""
  The elements of one Cardigann XML search answer, and the selectors
  `Cinder.Acquisition.Indexer.Cardigann.XmlSelector.compile/2` admits run on them (#1870). Used
  by `Cinder.Acquisition.Indexer.Cardigann.XmlRows`, in the search process.

  `parse/1` reads the answer's Saxy events once, with the options `XmlRows` gives, into one tuple
  of elements in document order, each numbered by its position (its pre-order number). An
  element holds its local name (`attr` for `torznab:attr`, as a CSS type selector reads an XML
  element), its attributes as Saxy gives them, its parent's and its previous element sibling's
  numbers, its last descendant's number, and the byte range of its text content in the answer's
  text, every text node joined in document order into one binary. No element tree is built.

  `select/3` answers the numbers of the elements one compiled selector matches, in document
  order, as Floki 0.38.5's `Floki.find/2` answered them on the numbered tree `XmlRows` built
  before #1870 (sorted by number, as `XmlRows` read them):

  - a type matches the local name, its case kept; `*` and no type match every element;
  - `#id` reads the element's first `id` attribute, `.class` its first `class` attribute split
    on space, tab and newline; an element without the attribute does not match;
  - `[name]` needs the attribute; an operator reads its first value, and an element without the
    attribute reads `""`, as Floki read it on an element whose number attribute made its list
    non-empty. So `[k=""]` and `[k^=""]` match an element that has no `k`;
  - a `:contains` marker (`Cinder.Indexers.Selector.marker/2`) matches an element whose text
    content holds the marker's needle, given in `marks`;
  - `A B` and `A > B` read the ancestors and the parent, `A + B` the previous element sibling,
    `A ~ B` the earlier element siblings. A `~` in a lone selector (no comma) whose every `>`
    and `+` is its last combinator also matches a descendant of a later sibling, as Floki's
    walk over the tuples matched it;
  - a comma list answers each selector's matches together, each element once.

  Prowlarr reads these answers with AngleSharp.Xml 1.3.1's `XmlParser` and AngleSharp 1.10.5's
  `QuerySelectorAll` (`b0b5774`). A `dotnet fsi` run of those calls on #1870 answered otherwise
  in five cases, where this module keeps Floki's answer: AngleSharp matches a type in any case
  (`item` matches `Item`), reads `A ~ B` as later siblings only, matches no element for
  `a#i#j`, answers neither `<a/>` nor `<a k="v"/>` for `a[k=""]` and `a[k^=""]`, and also
  splits a class on a carriage return.

  Each combinator step is one pass over the elements, so no selector costs more than a pass per
  compound.
  """

  @behaviour Saxy.Handler

  alias Cinder.Acquisition.Indexer.Cardigann.XmlSelector

  @enforce_keys [:elements, :text]
  defstruct [:elements, :text]

  @typedoc """
  `elements` holds `{local_name, attributes, parent, previous_sibling, text_start, last, text_stop}`
  at each element's number plus one (`elem/2` takes the number itself); a missing parent or
  sibling is -1.
  """
  @type t :: %__MODULE__{elements: tuple(), text: binary()}

  @typedoc "Each marker attribute name with its needle's byte size and sorted start offsets."
  @type marks :: %{optional(String.t()) => {non_neg_integer(), tuple()}}

  @doc """
  The tree of `text`, or `:error` when Saxy refuses it. Saxy runs with `expand_entity: :keep`.
  """
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse(text) do
    state = %{id: 0, stack: [], done: [], text: <<>>, names: %{}}

    case Saxy.parse_string(text, __MODULE__, state, expand_entity: :keep) do
      {:ok, %{id: count, done: done, text: all}} when count > 0 ->
        {:ok, %__MODULE__{elements: :erlang.make_tuple(count, nil, done), text: all}}

      _error ->
        :error
    end
  end

  @impl Saxy.Handler
  def handle_event(:start_element, {name, attributes}, state) do
    id = state.id

    {parent, previous, stack} =
      case state.stack do
        [] -> {-1, -1, []}
        [{parent, previous, open} | rest] -> {parent, previous, [{parent, id, open} | rest]}
      end

    {name, names} = intern(local(name), state.names)
    open = {name, attributes, parent, previous, byte_size(state.text)}
    {:ok, %{state | id: id + 1, stack: [{id, -1, open} | stack], names: names}}
  end

  def handle_event(:end_element, _name, state) do
    [{id, _child, {name, attributes, parent, previous, start}} | stack] = state.stack
    element = {name, attributes, parent, previous, start, state.id - 1, byte_size(state.text)}
    {:ok, %{state | stack: stack, done: [{id + 1, element} | state.done]}}
  end

  def handle_event(:characters, chars, state),
    do: {:ok, %{state | text: <<state.text::binary, chars::binary>>}}

  def handle_event(_event, _data, state), do: {:ok, state}

  # One copy of each name, so 10,000 `title` elements share one binary.
  defp intern(name, names) do
    case names do
      %{^name => kept} -> {kept, names}
      _other -> {name, Map.put(names, name, name)}
    end
  end

  defp local(name) do
    case :binary.split(name, ":", [:global]) do
      [_one] -> name
      parts -> List.last(parts)
    end
  end

  @doc "How many elements `tree` holds."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{elements: elements}), do: tuple_size(elements)

  @doc "The number of element `id`'s last descendant, `id` itself when it has none."
  @spec last(t(), non_neg_integer()) :: non_neg_integer()
  def last(tree, id), do: tree |> element(id) |> elem(5)

  @doc "The first value of element `id`'s attribute `name`, or nil."
  @spec attribute(t(), non_neg_integer(), String.t()) :: String.t() | nil
  def attribute(tree, id, name), do: tree |> element(id) |> elem(1) |> value(name)

  @doc """
  Element `id`'s text content, every descendant text node joined, leaving out the text of each
  descendant numbered in `removed` (and of that descendant's own descendants). A fresh binary.
  """
  @spec text(t(), non_neg_integer(), [non_neg_integer()]) :: String.t()
  def text(tree, id, removed) do
    {_name, _attributes, _parent, _previous, start, _last, stop} = element(tree, id)
    cut(tree, start, stop, Enum.sort(removed), -1, [])
  end

  # One slice alone would come back from `IO.iodata_to_binary/1` as a sub-binary of the whole
  # answer's text, which a row would then keep alive.
  defp cut(tree, from, stop, [], _skip, []),
    do: :binary.copy(binary_part(tree.text, from, stop - from))

  defp cut(tree, from, stop, [], _skip, acc),
    do: IO.iodata_to_binary(Enum.reverse([binary_part(tree.text, from, stop - from) | acc]))

  defp cut(tree, from, stop, [id | rest], skip, acc) when id <= skip,
    do: cut(tree, from, stop, rest, skip, acc)

  defp cut(tree, from, stop, [id | rest], _skip, acc) do
    {_name, _attributes, _parent, _previous, start, last, next} = element(tree, id)
    cut(tree, next, stop, rest, last, [binary_part(tree.text, from, start - from) | acc])
  end

  @doc """
  The tree of element `root` and its descendants, leaving out each descendant numbered in
  `removed` with its own descendants (#1904). The kept elements are numbered again in document
  order from 0, so a kept element whose number is below every number in `removed` gets its old
  number minus `root`'s. The text is `text/3` of `root` with the same `removed`. Each element's
  previous sibling is its nearest earlier sibling that stays, and `root` has neither a parent
  nor a previous sibling. Every number in `removed` is one of `root`'s descendants.
  """
  @spec subtree(t(), non_neg_integer(), [non_neg_integer()]) :: t()
  def subtree(tree, root, removed) do
    {_name, _attributes, _parent, _previous, base, root_last, _stop} = element(tree, root)
    cuts = cuts(tree, Enum.sort(removed))
    numbers = sums(cuts, fn {first, last, _start, _stop} -> {last, last - first + 1} end)
    bytes = sums(cuts, fn {_first, _last, start, stop} -> {stop, stop - start} end)
    firsts = MapSet.new(cuts, &elem(&1, 0))
    new = fn id -> id - root - below(numbers, id) end

    elements =
      for id <- kept_ids(root, root_last, cuts, []) do
        {name, attributes, parent, previous, start, last, stop} = element(tree, id)

        {parent, previous} =
          if id == root,
            do: {-1, -1},
            else: {new.(parent), kept_previous(tree, previous, firsts, new)}

        {name, attributes, parent, previous, start - base - below(bytes, start), new.(last),
         stop - base - below(bytes, stop)}
      end

    %__MODULE__{elements: List.to_tuple(elements), text: text(tree, root, removed)}
  end

  # The outermost removed elements, each `{first, last, text_start, text_stop}`, in document
  # order: a removed element inside another is cut with it.
  defp cuts(tree, sorted), do: cuts(tree, sorted, -1, [])

  defp cuts(_tree, [], _skip, acc), do: Enum.reverse(acc)
  defp cuts(tree, [id | rest], skip, acc) when id <= skip, do: cuts(tree, rest, skip, acc)

  defp cuts(tree, [id | rest], _skip, acc) do
    {_name, _attributes, _parent, _previous, start, last, stop} = element(tree, id)
    cuts(tree, rest, last, [{id, last, start, stop} | acc])
  end

  # The kept numbers from `id` to `last`, skipping each cut range.
  defp kept_ids(id, last, _cuts, acc) when id > last, do: Enum.reverse(acc)

  defp kept_ids(id, last, [{id, cut_last, _start, _stop} | rest], acc),
    do: kept_ids(cut_last + 1, last, rest, acc)

  defp kept_ids(id, last, cuts, acc), do: kept_ids(id + 1, last, cuts, [id | acc])

  # Each cut's key (its last number, or its text stop), with the running total of what the cuts
  # up to it take out, as a tuple sorted by key: the cuts are disjoint and in document order.
  defp sums(cuts, key_size) do
    cuts
    |> Enum.map_reduce(0, fn cut, total ->
      {key, size} = key_size.(cut)
      {{key, total + size}, total + size}
    end)
    |> elem(0)
    |> List.to_tuple()
  end

  # What the cuts whose key is at most `at` take out.
  defp below(sums, at), do: below(sums, at, 0, tuple_size(sums))

  defp below(sums, at, low, high) when low < high do
    mid = div(low + high, 2)

    if elem(elem(sums, mid), 0) <= at,
      do: below(sums, at, mid + 1, high),
      else: below(sums, at, low, mid)
  end

  defp below(_sums, _at, 0, _high), do: 0
  defp below(sums, _at, low, _high), do: elem(elem(sums, low - 1), 1)

  # A kept element's previous sibling past every removed one, renumbered, or -1. A removed
  # sibling is the first of its cut, since their parent stays.
  defp kept_previous(_tree, -1, _firsts, _new), do: -1

  defp kept_previous(tree, previous, firsts, new) do
    if MapSet.member?(firsts, previous),
      do: kept_previous(tree, elem(element(tree, previous), 3), firsts, new),
      else: new.(previous)
  end

  @doc """
  Each marker's needle size and the sorted offsets where the needle starts in the tree's text,
  overlapping ones included, for `select/3`. An empty needle starts nowhere: every element holds
  it, as AngleSharp's `:contains("")` matches every one.
  """
  @spec marks(t(), [{String.t(), String.t()}]) :: marks()
  def marks(tree, markers) do
    Map.new(markers, fn {marker, needle} ->
      {marker, {byte_size(needle), occurrences(tree.text, needle)}}
    end)
  end

  defp occurrences(_text, ""), do: {}
  defp occurrences(text, needle), do: text |> occurrences(needle, 0, []) |> List.to_tuple()

  defp occurrences(text, needle, from, acc) do
    case :binary.match(text, needle, scope: {from, byte_size(text) - from}) do
      {at, _size} -> occurrences(text, needle, at + 1, [at | acc])
      :nomatch -> Enum.reverse(acc)
    end
  end

  @doc """
  The numbers of the elements the compiled `selectors` match, sorted, as a tuple; see the
  moduledoc.
  """
  @spec select(t(), [XmlSelector.chain()], marks()) :: tuple()
  def select(tree, selectors, marks) do
    walk? = match?([_one], selectors) and tuple_walk?(hd(selectors))

    selectors
    |> Enum.flat_map(&chain(tree, &1, marks, walk?))
    |> Enum.sort()
    |> Enum.dedup()
    |> List.to_tuple()
  end

  # Floki walked the tuples, rather than building its `HTMLTree`, for a lone selector whose every
  # `>` and `+` is its last combinator; that walk let a `~` reach a later sibling's descendants.
  defp tuple_walk?(chain) do
    steps = tl(chain)
    count = length(steps)

    steps
    |> Enum.with_index(1)
    |> Enum.all?(fn {{combinator, _compound}, i} ->
      combinator in [:descendant, :sibling] or i == count
    end)
  end

  defp chain(tree, [{nil, first} | steps], marks, walk?) do
    found = for id <- ids(tree), matches?(element(tree, id), first, marks), do: id
    Enum.reduce(steps, found, &step(tree, &1, &2, marks, walk?))
  end

  defp step(_tree, _step, [], _marks, _walk?), do: []

  # Inside an element: after its number and up to its last descendant.
  defp step(tree, {:descendant, compound}, found, marks, _walk?) do
    found
    |> Enum.map(&{&1 + 1, last(tree, &1)})
    |> covered(tree, compound, marks)
  end

  defp step(tree, {:child, compound}, found, marks, _walk?) do
    found = List.to_tuple(found)

    for id <- ids(tree),
        element = element(tree, id),
        member?(found, elem(element, 2)),
        matches?(element, compound, marks),
        do: id
  end

  defp step(tree, {:adjacent, compound}, found, marks, _walk?) do
    found = List.to_tuple(found)

    for id <- ids(tree),
        element = element(tree, id),
        member?(found, elem(element, 3)),
        matches?(element, compound, marks),
        do: id
  end

  # Floki's tuple walk: after the element's own descendants, up to its parent's last descendant.
  defp step(tree, {:sibling, compound}, found, marks, true) do
    found
    |> Enum.flat_map(fn id ->
      case elem(element(tree, id), 2) do
        -1 -> []
        parent -> [{last(tree, id) + 1, last(tree, parent)}]
      end
    end)
    |> Enum.sort()
    |> covered(tree, compound, marks)
  end

  defp step(tree, {:sibling, compound}, found, marks, false) do
    # `found` is sorted, so the first id kept for a parent is its earliest child found.
    earliest = Enum.reduce(found, %{}, &Map.put_new(&2, elem(element(tree, &1), 2), &1))

    for id <- ids(tree),
        element = element(tree, id),
        Map.get(earliest, elem(element, 2), id) < id,
        matches?(element, compound, marks),
        do: id
  end

  # The elements a range of `ranges` (`{first, last}` numbers, sorted by `first`) holds, matched
  # in one pass: a number is inside when a range that starts at or before it ends at or after it.
  defp covered(ranges, tree, compound, marks),
    do: covered(ranges, 0, -1, size(tree), tree, compound, marks, [])

  defp covered([{first, last} | rest], id, reach, count, tree, compound, marks, acc)
       when first <= id,
       do: covered(rest, id, max(reach, last), count, tree, compound, marks, acc)

  defp covered(ranges, id, reach, count, tree, compound, marks, acc) when id < count do
    acc =
      if id <= reach and matches?(element(tree, id), compound, marks), do: [id | acc], else: acc

    covered(ranges, id + 1, reach, count, tree, compound, marks, acc)
  end

  defp covered(_ranges, _id, _reach, _count, _tree, _compound, _marks, acc), do: Enum.reverse(acc)

  defp ids(tree), do: 0..(size(tree) - 1)//1

  defp element(%__MODULE__{elements: elements}, id), do: elem(elements, id)

  # Whether the sorted tuple `ids` holds `id`.
  defp member?(ids, id), do: member?(ids, id, 0, tuple_size(ids))

  defp member?(ids, id, low, high) when low < high do
    mid = div(low + high, 2)

    case elem(ids, mid) do
      ^id -> true
      at when at < id -> member?(ids, id, mid + 1, high)
      _above -> member?(ids, id, low, mid)
    end
  end

  defp member?(_ids, _id, _low, _high), do: false

  defp matches?({name, attributes, _parent, _previous, start, _last, stop}, compound, marks) do
    type?(name, compound.type) and id?(attributes, compound.id) and
      classes?(attributes, compound.classes) and
      Enum.all?(compound.attributes, &attribute?(attributes, &1, start, stop, marks))
  end

  defp type?(_name, nil), do: true
  defp type?(_name, "*"), do: true
  defp type?(name, type), do: name == type

  defp id?(_attributes, nil), do: true
  defp id?(attributes, id), do: value(attributes, "id") == id

  defp classes?(_attributes, []), do: true

  defp classes?(attributes, classes) do
    case value(attributes, "class") do
      nil -> false
      text -> Enum.all?(classes, &(&1 in words(text)))
    end
  end

  defp attribute?(attributes, {name, nil, nil}, start, stop, marks) do
    case marks do
      %{^name => {size, starts}} -> holds?(starts, size, start, stop)
      _none -> value(attributes, name) != nil
    end
  end

  defp attribute?(attributes, {name, operator, wanted}, _start, _stop, _marks),
    do: operator?(operator, value(attributes, name) || "", wanted)

  defp operator?(:equal, text, wanted), do: text == wanted
  defp operator?(:includes, text, wanted), do: wanted in words(text)

  defp operator?(:dash, text, wanted),
    do: text == wanted or String.starts_with?(text, wanted <> "-")

  defp operator?(:prefix, text, wanted), do: String.starts_with?(text, wanted)
  defp operator?(:suffix, text, wanted), do: String.ends_with?(text, wanted)
  defp operator?(:substring, text, wanted), do: String.contains?(text, wanted)

  defp words(text), do: String.split(text, [" ", "\t", "\n"], trim: true)

  defp value([{name, value} | _rest], name), do: value
  defp value([_other | rest], name), do: value(rest, name)
  defp value([], _name), do: nil

  # Whether a needle occurrence lies inside the text range `start..stop`.
  defp holds?(_starts, 0, _start, _stop), do: true

  defp holds?(starts, size, start, stop) do
    at = first_at_least(starts, start, 0, tuple_size(starts))
    at != nil and at + size <= stop
  end

  # The smallest value of the sorted tuple `values` that is at least `floor`, or nil.
  defp first_at_least(values, floor, low, high) when low < high do
    mid = div(low + high, 2)

    if elem(values, mid) >= floor,
      do: first_at_least(values, floor, low, mid),
      else: first_at_least(values, floor, mid + 1, high)
  end

  defp first_at_least(values, _floor, low, _high) when low < tuple_size(values),
    do: elem(values, low)

  defp first_at_least(_values, _floor, _low, _high), do: nil
end
