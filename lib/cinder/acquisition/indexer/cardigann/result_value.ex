defmodule Cinder.Acquisition.Indexer.Cardigann.ResultValue do
  @moduledoc """
  The value a Cardigann field stores as `.Result.<name>` once its filters and default ran
  (#1838), as Prowlarr `b0b5774`'s `CardigannParser.ParseFields` interprets it, for the six
  names that definitions at Prowlarr/Indexers `56b20b19c18f` read through a later field:
  `files`, `year`, `imdbid`, `genre`, `details` and `download`. Any other name, `size`, `date`
  and the other names `ParseFields` knows included, stores its text. `Rows`' moduledoc,
  "Fields", states each rule and each text it reads unlike `ParseFields`.
  """

  alias Cinder.Acquisition.Indexer.Cardigann.Fetch

  # .NET's `int.MaxValue`: `ParseFields` stores these as an `int`.
  @int_max 2_147_483_647
  @genre_delimiters [",", " ", "/", ")", "(", ".", ";", "[", "]", "\"", "|", ":"]

  @doc """
  The `.Result.<name>` value of field `name` whose text is `text` (nil for none), on the search
  page `uri` answered under `request`, whose secrets a link may not take from `uri`.
  """
  @spec of(String.t(), String.t() | nil, URI.t(), Fetch.request()) :: String.t() | nil
  def of(_name, nil, _uri, _request), do: nil
  def of(name, text, _uri, _request) when name in ["files", "year"], do: integer(text)
  def of("imdbid", text, _uri, _request), do: imdb_id(text)
  def of("genre", text, _uri, _request), do: genres(text)
  def of("details", text, uri, request), do: link(String.trim(text), uri, request)

  def of("download", text, uri, request) do
    text = String.trim(text)

    cond do
      text == "" -> nil
      String.starts_with?(text, "magnet:") -> text
      true -> link(text, uri, request)
    end
  end

  def of(_name, text, _uri, _request), do: text

  # `ParseUtil.CoerceInt`: the text's `.`, `,` and decimal digits, as `char.IsDigit` keeps
  # them, which reads a UTF-16 code unit and so skips a digit past U+FFFF. `int.Parse` refuses a
  # digit outside ASCII; a `.` or a `,` reads nil (#1838's third decision), where .NET reads
  # `1.5` as 15.
  defp integer(text) do
    kept =
      ~r/[.,]|(?=\p{Nd})[\x{0}-\x{FFFF}]/u
      |> Regex.scan(String.replace_invalid(text))
      |> Enum.join()

    cond do
      kept == "" -> "0"
      kept =~ ~r/\A[0-9]+\z/ -> int_text(kept)
      true -> nil
    end
  end

  # `ParseUtil.GetLongFromString`: the first run of ASCII digits. Past `int.MaxValue` reads nil
  # (#1838's second decision), where .NET's `(int)` cast wraps up to `long.MaxValue` and
  # `long.Parse` throws past it.
  defp imdb_id(text) do
    case Regex.run(~r/[0-9]+/, text) do
      [digits] -> int_text(digits)
      nil -> "0"
    end
  end

  defp int_text(digits) do
    case String.to_integer(digits) do
      n when n <= @int_max -> Integer.to_string(n)
      _past -> nil
    end
  end

  defp genres(text) do
    text
    |> String.split(@genre_delimiters)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.map_join(", ", &String.replace(&1, "_", " "))
  end

  # `new Uri(uri, text).AbsoluteUri` as RFC 3986's strict resolution (`URI.merge/2`) gives it,
  # nil for a text `URI.new/1` refuses or a result that holds a secret the text does not, such as
  # an empty or fragment-only text that keeps `uri`'s query.
  defp link(text, uri, request) do
    with {:ok, _ref} <- URI.new(text),
         link = uri |> URI.merge(text) |> URI.to_string(),
         false <- Fetch.worker_secret?(text, link, request) do
      link
    else
      _refused -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
