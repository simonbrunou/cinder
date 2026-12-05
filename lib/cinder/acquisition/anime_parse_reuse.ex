defmodule Cinder.Acquisition.AnimeParseReuse do
  @moduledoc """
  Reuses `Cinder.Acquisition.AnimeParser.parse/2`'s result for a release title and parser
  context that `within/1`'s function already parsed (#1974). A parity compare
  (`Cinder.Indexers.Parity.compare/1`) replays each recorded anime episode search many times
  over the same rows, and each replay parsed again every row the search kept.
  `Cinder.Acquisition.Anime` parses an episode release through `parse/2`; the anime movie's
  group fill calls `AnimeParser.parse/2` itself.

  `within/1` holds the parses in the calling process's dictionary while it runs a function, as
  `Cinder.Indexers.Parity.Replay.run/2` holds its recorded calls: the anime callers parse in the
  calling process. The parses are gone once the function returns or raises. `parse/2` outside
  `within/1` parses every time: only `compare/1` calls `within/1`, so the live sweep, the
  manual-search panel and a manual grab's re-check reuse nothing.

  The key is the title and the whole parser context, so two contexts that differ in any field
  each get their own parse. Besides its two arguments, the parse reads only the current UTC
  year (a four-digit number from 1900 to next year reads as a year). A reused parse keeps the
  year of its first parse, so a `within/1` that runs across a new year can answer a parse with
  last year's reading.
  """

  alias Cinder.Acquisition.AnimeParser

  @key {__MODULE__, :parses}

  @doc """
  Runs `fun` with parse reuse on in the calling process, and answers its value. A `within/1`
  inside another starts with nothing reused, and the outer one's parses come back when it ends.
  """
  @spec within((-> value)) :: value when value: term()
  def within(fun) when is_function(fun, 0) do
    previous = Process.put(@key, %{})

    try do
      fun.()
    after
      if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    end
  end

  @doc """
  `AnimeParser.parse/2`'s result for `title` and `context`: inside `within/1`, the first parse of
  that pair; outside it, a new parse.
  """
  @spec parse(String.t(), map()) :: map()
  def parse(title, context) do
    key = {title, context}

    case Process.get(@key) do
      nil ->
        AnimeParser.parse(title, context)

      %{^key => parsed} ->
        parsed

      parses ->
        parsed = AnimeParser.parse(title, context)
        Process.put(@key, Map.put(parses, key, parsed))
        parsed
    end
  end
end
