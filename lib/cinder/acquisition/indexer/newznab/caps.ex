defmodule Cinder.Acquisition.Indexer.Newznab.Caps do
  @moduledoc """
  A Newznab or Torznab indexer's `t=caps` answer, parsed (#1652). The parsed caps are a plain map
  with string keys, the same before and after a JSON round trip, so
  `Cinder.Acquisition.IndexerSource.Native.IndexerCaps` stores them as they are:

    * `"modes"`: each search mode the caps mark `available="yes"` (`search`, `tv-search`,
      `movie-search`, `audio-search`, `book-search`), with its `supportedParams` split on
      commas, trimmed and lowercased. A mode with no `supportedParams` lists `q`, as Prowlarr's
      `NewznabCapabilitiesProvider` reads it (Prowlarr `b0b5774`). A mode that is missing, or
      whose `available` is anything but exactly `yes`, lists nothing: Prowlarr compares it with
      `"yes"` exactly, so `available="Yes"` marks no mode either (#1938). `music-search`, which
      Prowlarr's own caps answer lists, is checked and left out.
    * `"categories"`: each `category` in the caps' order, as `%{"id" => id, "name" => name,
      "subcats" => subcats}`, and each of its `subcat`s in `subcats` as `%{"id" => id, "name" =>
      name}`. An element with no `name` attribute reads as the name `""`.
    * `"limits"`: the `limits` element's `max` and `default`, each nil when absent.

  `parse/1` answers `{:error, :bad_response}`, and never raises, for a body that does not parse
  (`Cinder.Acquisition.Indexer.Newznab.XML`), a root other than `caps` (an `<error>` answer
  included), a missing `searching` or `categories` element, an element under `searching` that is
  not one of the six modes above, a mode with an attribute other than `available`,
  `supportedParams` and `searchEngine`, one of the five modes read with no `available` attribute,
  an element under `categories` other than `category`, or under a `category` other than `subcat`,
  and an id or limit that is not a non-negative integer of at most 18 digits
  (`Cinder.Acquisition.Indexer.Newznab.XML.integer/1`). Of `music-search`, only the name and its
  attributes' names are checked. A body that reads wrong fails the indexer instead of leaving it
  out of searches it would take: a renamed mode or `supportedParams` would otherwise read as a
  mode the indexer lacks, or as one that takes only `q`.

  ## Categories

  `categories/2` picks a request's `cat` by Prowlarr's mapping (Prowlarr `b0b5774`). Each listed
  category maps to one standard category
  (`Cinder.Acquisition.Indexer.Newznab.StandardCategory`), by the steps of
  `NewznabCapabilitiesProvider` in their order, comparing names case-insensitively. A `category`
  takes the first that matches:

    1. the standard parent whose name is its name;
    2. the standard category whose id is its id and whose name contains its name;
    3. the first standard parent whose name its name contains (`HD Movies` maps to Movies);
    4. the standard parent whose id is its id;
    5. Other (8000).

  A `subcat` takes the first that matches, where `<parent>` is the name of the standard category
  its `category` mapped to:

    1. the standard category named `<parent>/<subcat name>`;
    2. the standard category whose id is its id;
    3. when its `category` did not map to Other (8000), the standard category named
       `<parent>/Other`;
    4. Other/Misc (8010).

  A name beats an id: `<category id="5070" name="TV"/>` maps to TV (5000), so a 5070 scope does
  not reach it. A nameless element, which Prowlarr refuses, reads as named `""`: it takes the
  standard category of its id, since every standard name contains `""`, and else the later steps.

  `categories/2` then answers, as `IndexerCapabilitiesCategories.MapTorznabCapsToTrackers`
  does, each listed id whose standard category is in the scope or has its standard parent in the
  scope (`StandardCategory.reached/2`), each once. Prowlarr keeps them in mapping order; Cinder
  sorts them ascending. So
  `<category id="5000" name="TV"><subcat id="5999" name="Anime"/></category>` sends `5999` for a
  5070 scope and `5000,5999` for a 5000 scope, and `<category id="10000" name="Movies"/>` sends
  `10000` for a 2000 scope. `covers?/2` is whether that answer holds any id.

  Caps stored before #1744 list bare ids with no names. `current?/1` is false when the list holds
  one, and `Cinder.Acquisition.IndexerSource.Native.IndexerCaps` refetches such a row before it
  answers. A row stored then with no category at all reads as current, so only its age, a
  configuration change or the indexer Test (`IndexerCaps.refetch/2`) refetches it.
  """

  alias Cinder.Acquisition.Indexer.Newznab.{StandardCategory, XML}

  @type t :: %{String.t() => term()}

  @modes ~w(search tv-search movie-search audio-search book-search)
  @known_modes @modes ++ ~w(music-search)
  @mode_attributes ~w(available supportedParams searchEngine)

  @other 8000
  @other_misc 8010

  # Prowlarr compares names `OrdinalIgnoreCase`. Every standard name is ASCII, and no other
  # letter folds to an ASCII one there, so folding ASCII letters alone gives its answers. Each
  # standard category is held as `{id, folded name}`.
  @all for {id, name} <- StandardCategory.all(), do: {id, String.downcase(name, :ascii)}
  @parents for {id, name} <- StandardCategory.parents(), do: {id, String.downcase(name, :ascii)}

  # The first standard category, and the first standard parent, of each folded name, and the
  # standard category and parent of each id (ids are unique).
  @all_by_name @all
               |> Enum.reverse()
               |> Map.new(fn {_id, name} = category -> {name, category} end)
  @parents_by_name @parents
                   |> Enum.reverse()
                   |> Map.new(fn {_id, name} = category -> {name, category} end)
  @all_by_id Map.new(@all, fn {id, _name} = category -> {id, category} end)
  @parents_by_id Map.new(@parents, fn {id, _name} = category -> {id, category} end)

  # A listed name longer than every standard name can equal none and be held in none, so it is
  # never folded: a caps answer's name can be megabytes long, and folding one is slow.
  # Parent step 3 reads it unfolded through `@parent_spellings`.
  @longest @all |> Enum.map(fn {_id, name} -> byte_size(name) end) |> Enum.max()

  # Parent step 3 takes the first standard parent, in Prowlarr's order, whose name a listed name
  # holds in any ASCII case. Each element `k` of `@parent_spellings` holds every ASCII spelling of
  # the first `k + 1` parents' names; `parent_in/2` reads the name once, left to right, through
  # them (`categories/2` compiles them once a call, since `:binary.match/3` compiles an
  # uncompiled list on each call). No parent's name starts another's, so at most one parent's
  # name starts at each byte. `@parent_index` gives each spelling its first parent and that
  # parent's place.
  @spelled (for {{_id, name} = parent, index} <- Enum.with_index(@parents) do
              spellings =
                name
                |> String.to_charlist()
                |> Enum.reverse()
                |> Enum.reduce([""], fn char, tails ->
                  for letter <- Enum.uniq([<<char>>, String.upcase(<<char>>, :ascii)]),
                      tail <- tails,
                      do: letter <> tail
                end)

              {parent, index, spellings}
            end)
  @parent_index for {parent, index, spellings} <- Enum.reverse(@spelled),
                    spelling <- spellings,
                    into: %{},
                    do: {spelling, {index, parent}}
  @parent_spellings for count <- 1..length(@spelled),
                        do:
                          @spelled
                          |> Enum.take(count)
                          |> Enum.flat_map(&elem(&1, 2))
                          |> Enum.uniq()

  @doc "Parses a `t=caps` answer body; see the moduledoc."
  @spec parse(term()) :: {:ok, t()} | {:error, :bad_response}
  def parse(body) do
    case XML.parse(body) do
      {:ok, element} -> read(element)
      {:error, :bad_response} -> {:error, :bad_response}
    end
  end

  @doc """
  Reads a `t=caps` answer already parsed, as
  `Cinder.Acquisition.Indexer.NewznabAnswer.classify_caps/4` answers it, by the rules of
  `parse/1`.
  """
  @spec read(XML.element()) :: {:ok, t()} | {:error, :bad_response}
  def read(element) do
    with {"caps", _attributes, _children} = caps <- element,
         {:ok, modes} <- modes(XML.child(caps, "searching")),
         {:ok, categories} <- categories(XML.child(caps, "categories")),
         {:ok, limits} <- limits(XML.child(caps, "limits")) do
      {:ok, %{"modes" => modes, "categories" => categories, "limits" => limits}}
    else
      _refused -> {:error, :bad_response}
    end
  end

  defp modes(nil), do: :error

  defp modes(searching) do
    if Enum.all?(XML.elements(searching), &known_mode?/1),
      do: read_modes(searching),
      else: :error
  end

  defp known_mode?({name, attributes, _children}) do
    name in @known_modes and
      Enum.all?(attributes, fn {key, _value} -> key in @mode_attributes end)
  end

  defp read_modes(searching) do
    Enum.reduce_while(@modes, {:ok, %{}}, fn name, {:ok, modes} ->
      case mode(XML.child(searching, name)) do
        :error -> {:halt, :error}
        nil -> {:cont, {:ok, modes}}
        params -> {:cont, {:ok, Map.put(modes, name, params)}}
      end
    end)
  end

  defp mode(nil), do: nil

  defp mode(element) do
    available = XML.attribute(element, "available")
    params = XML.attribute(element, "supportedParams")

    cond do
      available == nil -> :error
      available != "yes" -> nil
      params == nil -> ["q"]
      true -> parse_params(params)
    end
  end

  defp parse_params(text) do
    text
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp categories(nil), do: :error

  defp categories(element) do
    element
    |> XML.elements()
    |> collect(fn
      {"category", _attributes, _children} = category -> category(category)
      _other -> :error
    end)
  end

  defp category(category) do
    subcats =
      category
      |> XML.elements()
      |> collect(fn
        {"subcat", _attributes, _children} = subcat -> listed(subcat)
        _other -> :error
      end)

    with {:ok, listed} <- listed(category),
         {:ok, subcats} <- subcats,
         do: {:ok, Map.put(listed, "subcats", subcats)}
  end

  # A listed category or subcat: its id, and its name, "" when it has none.
  defp listed(element) do
    with {:ok, id} <- id(element),
         do: {:ok, %{"id" => id, "name" => XML.attribute(element, "name") || ""}}
  end

  defp id(element), do: integer(XML.attribute(element, "id"))

  defp limits(nil), do: {:ok, %{"max" => nil, "default" => nil}}

  defp limits(element) do
    with {:ok, max} <- optional_integer(XML.attribute(element, "max")),
         {:ok, default} <- optional_integer(XML.attribute(element, "default")),
         do: {:ok, %{"max" => max, "default" => default}}
  end

  defp optional_integer(nil), do: {:ok, nil}
  defp optional_integer(text), do: integer(text)

  defp integer(text) do
    case XML.integer(text) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  # `{:ok, results}` when `fun` answers `{:ok, result}` for every item, else `:error`.
  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, results} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | results]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      :error -> :error
    end
  end

  @doc "Whether the caps list `param` (lowercase) for the search mode `mode`."
  @spec param?(t(), String.t(), String.t()) :: boolean()
  def param?(%{"modes" => modes}, mode, param), do: param in Map.get(modes, mode, [])

  @doc """
  The category ids the caps list that the scope `scope` takes in, ascending, each once: each
  listed id whose standard category is in `scope` or has its standard parent in `scope` (see the
  moduledoc).
  """
  @spec categories(t(), [integer()]) :: [integer()]
  def categories(%{"categories" => listed}, scope) do
    spellings = @parent_spellings |> Enum.map(&:binary.compile_pattern/1) |> List.to_tuple()

    for {id, standard} <- mappings(listed, spellings),
        StandardCategory.reached([standard], scope) != [],
        uniq: true do
      id
    end
    |> Enum.sort()
  end

  @doc "Whether the caps list any category id the scope `scope` takes in (`categories/2`)."
  @spec covers?(t(), [integer()]) :: boolean()
  def covers?(caps, scope), do: categories(caps, scope) != []

  @doc """
  Whether `caps` has a `"categories"` list holding no bare integer id, as caps parsed before #1744
  stored them. False with no `"categories"` list. It checks nothing else of the shape.
  """
  @spec current?(t()) :: boolean()
  def current?(%{"categories" => listed}) when is_list(listed),
    do: not Enum.any?(listed, &is_integer/1)

  def current?(_caps), do: false

  # Each `{listed id, standard id}` pair, a category's before its subcats'.
  defp mappings(listed, spellings) do
    Enum.flat_map(listed, fn %{"id" => id, "name" => name, "subcats" => subcats} ->
      parent = map_category(id, name, spellings)

      [{id, elem(parent, 0)}] ++
        Enum.map(subcats, fn %{"id" => sub_id, "name" => sub_name} ->
          {sub_id, map_subcat(parent, sub_id, sub_name)}
        end)
    end)
  end

  # Prowlarr's `NewznabCapabilitiesProvider` steps for a `category`, the first that matches;
  # answers the standard category as `{id, folded name}`. `spellings` is `@parent_spellings`
  # compiled.
  defp map_category(id, name, spellings) do
    folded = fold(name)

    (folded && Map.get(@parents_by_name, folded)) ||
      (folded && standard_holding(Map.get(@all_by_id, id), folded)) ||
      parent_in(name, spellings) ||
      Map.get(@parents_by_id, id) ||
      {@other, "other"}
  end

  # The first parent in Prowlarr's order whose name `name` holds in any ASCII case, or nil. Each
  # match narrows the search to the parents before the one it found, from the next byte on.
  defp parent_in(name, spellings), do: parent_in(name, spellings, tuple_size(spellings), 0, nil)

  defp parent_in(_name, _spellings, 0, _start, found), do: found

  defp parent_in(name, spellings, count, start, found) do
    case :binary.match(name, elem(spellings, count - 1), scope: {start, byte_size(name) - start}) do
      :nomatch ->
        found

      {at, length} ->
        {index, parent} = Map.fetch!(@parent_index, binary_part(name, at, length))

        parent_in(name, spellings, index, at + 1, parent)
    end
  end

  defp standard_holding({_id, standard} = category, name),
    do: if(String.contains?(standard, name), do: category)

  defp standard_holding(nil, _name), do: nil

  # The same steps for a `subcat` under the standard category `parent` its `category` mapped to.
  defp map_subcat({parent_id, parent_name}, id, name) do
    folded = fold(name)

    mapped =
      (folded && Map.get(@all_by_name, parent_name <> "/" <> folded)) ||
        Map.get(@all_by_id, id) ||
        (parent_id != @other && Map.get(@all_by_name, parent_name <> "/other")) ||
        {@other_misc, "other/misc"}

    elem(mapped, 0)
  end

  # The name folded, or false for a name longer than every standard name (`@longest`).
  defp fold(name) when byte_size(name) <= @longest, do: String.downcase(name, :ascii)
  defp fold(_name), do: false
end
