defmodule Cinder.Acquisition.Indexer.Cardigann.XmlRows do
  @moduledoc ~S"""
  The rows of one Cardigann XML search page (#1678), read as Prowlarr's `CardigannParser` reads
  a `response.type: xml` page with AngleSharp's `XmlParser` (`b0b5774`), as per-row field values
  in the shape `Cinder.Indexers.ParserWorker.run/3` gives for an HTML page: a field's text,
  `{:case, key}`, or nil. `Cinder.Acquisition.Indexer.Cardigann.Rows` then applies the same field
  and row rules to both. It runs in the search process.

  In order:

  1. a body that holds `<!DOCTYPE` or `<!ENTITY` anywhere is `{:error, :xml_dtd}`, before Saxy
     reads a byte, as `Cinder.Acquisition.Indexer.Newznab.XML` refuses a document type
     declaration. Saxy then expands only character references and the five predefined entities
     (`&amp;` and its kin), and keeps any other reference as its text;
  2. the page is already text in the definition's charset, so an `encoding` the XML declaration
     names is read as UTF-8, as AngleSharp ignores it in a string, where
     `Cinder.Acquisition.Indexer.Newznab.XML.declare_utf8/1` finds the declaration; then
     `Cinder.Acquisition.Indexer.Cardigann.XmlTree.parse/1` reads the body's Saxy events into its
     numbered elements, and a body Saxy refuses is `{:error, :invalid_xml}`;
  3. the rows selector and each field's selector and `case` keys are rendered with the search
     variables and pass `Cinder.Acquisition.Indexer.Cardigann.XmlSelector.compile/2`; a template
     that does not render, or a rendering the gate refuses, is `{:error, :definition_error}`;
  4. `XmlTree.select/3` runs each once on all the elements (step 5 runs some `case` keys again
     on one row), where an element's name is matched
     by its local part (`attr` for `torznab:attr`, as a CSS type selector reads an XML element)
     and its case (`pubDate`), and a `:contains` marker matches each element whose text content
     holds its needle. No Floki call runs (#1870): Floki's `HTMLTree` for a selector such as
     `rss > channel > item` could pass the search's heap cap on a 2 MiB feed of about 9,000
     items;
  5. the rows are the rows selector's matches in document order, at most
     `Cinder.Acquisition.Indexer.Newznab.Items.max_rows/0`. A field selector reads the row itself
     when it matches, else the row's first matching descendant, and a field with no selector
     and no `text` reads the row itself, as Prowlarr's `HandleSelector` does (#2164): its `attribute`, nil when the
     element has none, or else its text content, every descendant text node joined. A field with
     `case` gives `{:case, key}` for the first key that matches the field's element or one of its
     descendants, and nil when none does, as an HTML field does. When a `remove` selector also
     matches a descendant of the element, the keys match once those descendants are gone, as
     Prowlarr's `HandleSelector` does (#1904): `XmlTree.select/3` runs them again on that row's
     `XmlTree.subtree/3` without the removed descendants, with their `:contains` markers found
     in its text. A key there sees the element's ancestors and siblings up to the row and
     nothing outside it, where Prowlarr's sees the whole page.

  Every marker name holds a random token, so a page cannot write one.
  """

  alias Cinder.Acquisition.Indexer.Cardigann.{Template, XmlSelector, XmlTree}
  alias Cinder.Acquisition.Indexer.Newznab.{Items, XML}

  @type values :: [%{String.t() => String.t() | {:case, String.t()} | nil}]

  @declarations ["<!DOCTYPE", "<!ENTITY"]

  @doc """
  The field values of each row of `text`, a page already decoded in the definition's charset,
  for `definition` under `variables` at `now`; see the moduledoc.
  """
  @spec values(String.t(), map(), Template.variables(), DateTime.t()) ::
          {:ok, values()} | {:error, :xml_dtd | :invalid_xml | :definition_error}
  def values(text, definition, variables, now) do
    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    with :ok <- no_declaration(text),
         {:ok, tree} <- parse(text),
         {:ok, plan} <- plan(definition, variables, now, token) do
      {:ok, rows(tree, plan)}
    end
  end

  defp no_declaration(text) do
    if String.contains?(text, @declarations), do: {:error, :xml_dtd}, else: :ok
  end

  # Saxy answers a malformed document with an error; the rescue keeps any raise on input it did
  # not expect from crashing the search.
  defp parse(text) do
    text = XML.declare_utf8(text)

    case XmlTree.parse(text) do
      {:ok, tree} -> {:ok, tree}
      :error -> {:error, :invalid_xml}
    end
  rescue
    _exception -> {:error, :invalid_xml}
  end

  # --- the selectors ---

  defp plan(definition, variables, now, token) do
    fields = for {name, field} <- definition.search.fields, field.text == nil, do: {name, field}

    with {:ok, rows} <- selector(definition.search.rows.selector, variables, now, "#{token}-r"),
         {:ok, planned} <- plan_fields(fields, variables, now, token) do
      selectors = [rows | Enum.flat_map(planned, &[&1.selector | &1.cases ++ &1.removes])]

      {:ok, %{rows: rows, fields: planned, marks: needle_marks(selectors)}}
    end
  end

  defp plan_fields(fields, variables, now, token) do
    fields
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{name, field}, i}, {:ok, acc} ->
      case plan_field(field, variables, now, "#{token}-f#{i}") do
        {:ok, planned} -> {:cont, {:ok, [Map.put(planned, :name, name) | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, planned} -> {:ok, Enum.reverse(planned)}
      error -> error
    end
  end

  defp plan_field(field, variables, now, token) do
    keys = Enum.map(field.case || [], &elem(&1, 0))

    with {:ok, selector} <- field_selector(field.selector, variables, now, token),
         {:ok, cases} <- compiled_list(keys, "#{token}-k"),
         {:ok, removes} <- compiled_list(List.wrap(field.remove), "#{token}-x") do
      {:ok,
       %{
         selector: selector,
         attribute: field.attribute,
         cases: cases,
         keys: keys,
         removes: removes
       }}
    end
  end

  defp compiled_list(selectors, token) do
    selectors
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {key, j}, {:ok, acc} ->
      case compiled(key, "#{token}#{j}") do
        {:ok, selector} -> {:cont, {:ok, [selector | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, selectors} -> {:ok, Enum.reverse(selectors)}
      error -> error
    end
  end

  # A field with no selector and no `text` reads the row itself (#2164).
  defp field_selector(nil, _variables, _now, _token), do: {:ok, nil}

  defp field_selector(template, variables, now, token),
    do: selector(template, variables, now, token)

  defp selector(template, variables, now, token) do
    case Template.render(template || "", variables, now) do
      {:ok, rendered} -> compiled(rendered, token)
      {:error, _reason} -> {:error, :definition_error}
    end
  end

  defp compiled(selector, token) do
    case XmlSelector.compile(selector, token) do
      {:ok, %{needles: needles, selectors: selectors}} ->
        {:ok, %{needles: needles, selectors: selectors, token: token}}

      {:error, _code} ->
        {:error, :definition_error}
    end
  end

  defp marker(token, n), do: "cinder-#{token}-c#{n}"

  # --- the rows ---

  defp rows(tree, plan) do
    marks = XmlTree.marks(tree, plan.marks)
    matched = matches(tree, plan.rows, marks)
    fields = Enum.map(plan.fields, &with_matches(&1, tree, marks))

    matched
    |> Tuple.to_list()
    |> Enum.take(Items.max_rows())
    |> Enum.map(fn row -> Map.new(fields, &{&1.name, value(&1, row, tree)}) end)
  end

  defp with_matches(field, tree, marks) do
    field
    |> Map.put(:found, field.selector && matches(tree, field.selector, marks))
    |> Map.put(:case_found, Enum.map(field.cases, &matches(tree, &1, marks)))
    |> Map.put(:remove_found, Enum.map(field.removes, &matches(tree, &1, marks)))
  end

  # One selector's matches: their numbers in document order, as a tuple.
  defp matches(tree, %{selectors: selectors}, marks), do: XmlTree.select(tree, selectors, marks)

  defp value(field, row, tree) do
    case element(field.found, row, tree) do
      nil -> nil
      id when field.keys != [] -> case_key(field, row, id, tree)
      id -> read(tree, id, field.attribute, removed(field, id, tree))
    end
  end

  # `remove` with `case` (#1904): Prowlarr's `HandleSelector` takes the removed descendants out
  # first, then matches the case keys. With nothing removed the keys match the element as the
  # page has it. Otherwise they match on the row's `XmlTree.subtree/3` without the removed
  # descendants, with the keys' `:contains` markers found again in its text: in the row's
  # context only.
  defp case_key(field, row, id, tree) do
    case removed(field, id, tree) do
      [] ->
        first_key(field.keys, field.case_found, id, XmlTree.last(tree, id))

      removed ->
        subtree = XmlTree.subtree(tree, row, removed)
        marks = XmlTree.marks(subtree, needle_marks(field.cases))
        found = Enum.map(field.cases, &matches(subtree, &1, marks))
        at = id - row
        first_key(field.keys, found, at, XmlTree.last(subtree, at))
    end
  end

  # Each compiled selector's `:contains` markers with their needles.
  defp needle_marks(selectors) do
    for s <- selectors,
        s != nil,
        {needle, n} <- Enum.with_index(s.needles),
        do: {marker(s.token, n), needle}
  end

  # `remove` (#1679): the numbers of the element's descendants a `remove` selector matches,
  # whose text its text content then leaves out; the element itself stays.
  defp removed(%{remove_found: []}, _id, _tree), do: []

  defp removed(field, id, tree) do
    last = XmlTree.last(tree, id)

    for found <- field.remove_found,
        n <- Tuple.to_list(found),
        n > id and n <= last,
        do: n
  end

  # The row itself for a field with no selector, else the field selector's element in the row.
  defp element(nil, row, _tree), do: row
  defp element(found, row, tree), do: within(found, row, XmlTree.last(tree, row))

  # The element itself when it matched, else its first matching descendant.
  defp within(found, id, last), do: first_after(found, id - 1, last)

  # The smallest number in the sorted tuple `ids` above `id` and at most `last`, or nil.
  defp first_after(ids, id, last), do: search(ids, id, last, 0, tuple_size(ids))

  defp search(ids, id, last, low, high) when low < high do
    mid = div(low + high, 2)

    if elem(ids, mid) > id,
      do: search(ids, id, last, low, mid),
      else: search(ids, id, last, mid + 1, high)
  end

  defp search(ids, _id, last, low, _high) do
    if low < tuple_size(ids) and elem(ids, low) <= last, do: elem(ids, low)
  end

  defp first_key(keys, case_found, id, last) do
    keys
    |> Enum.zip(case_found)
    |> Enum.find_value(fn {key, found} -> if within(found, id, last), do: {:case, key} end)
  end

  defp read(tree, id, attribute, _removed) when is_binary(attribute),
    do: XmlTree.attribute(tree, id, attribute)

  defp read(tree, id, nil, removed), do: XmlTree.text(tree, id, removed)
end
