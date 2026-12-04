defmodule Cinder.Acquisition.Indexer.Cardigann.ResultValueTest do
  # #1838. The rows marked .NET came from a `dotnet fsi` run on SDK 8.0.428 (the repo flake's
  # `nixpkgs#dotnet-sdk_8`) of copies of Prowlarr `b0b5774`'s `ParseUtil.CoerceInt` (with
  # `NormalizeNumber(s, true)`, `int.Parse(…, NumberStyles.Any, CultureInfo.InvariantCulture)`),
  # `(int)ParseUtil.GetLongFromString(s).GetValueOrDefault()`, the `genre` case of
  # `CardigannParser.ParseFields` (`Union` of `Split(delimiters, TrimEntries |
  # RemoveEmptyEntries)`, then `Replace("_", " ")`) and `new Uri(page, text).AbsoluteUri`. The
  # rows marked "decision" follow #1838's triage decisions where .NET answers otherwise.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.ResultValue

  @key "k3y-0f-the-t3st"
  @page URI.parse("https://api.test/api/torrents/filter?api_token=#{@key}&name=dune")
  @request %{secrets: [@key], charset: :utf8}
  @nbsp <<0xA0::utf8>>

  defp of(name, text), do: ResultValue.of(name, text, @page, @request)

  test "files and year read CoerceInt's integer, or nil where #1838 decides" do
    rows = [
      # .NET
      {"1 file", "1"},
      # `char.IsDigit` reads UTF-16 code units, so it skips U+1D7D9
      {"1#{<<0x1D7D9::utf8>>}2", "12"},
      {<<0x1D7D9::utf8>>, "0"},
      {"(2021)", "2021"},
      {"007", "7"},
      {"n/a", "0"},
      {"", "0"},
      {"- 3", "3"},
      {"2147483647", "2147483647"},
      # .NET: OverflowException
      {"2147483648", nil},
      # .NET: FormatException (`char.IsDigit` keeps the Arabic-Indic digits, `int.Parse` refuses)
      {"١٢", nil},
      {"12٣", nil},
      # decision: .NET reads both as 15
      {"1.5", nil},
      {"1,5", nil}
    ]

    for name <- ["files", "year"], {text, value} <- rows do
      assert {name, text, of(name, text)} == {name, text, value}
    end
  end

  test "imdbid reads the first run of ASCII digits, nil past 2147483647" do
    rows = [
      # .NET
      {"tt0123456", "123456"},
      {"none", "0"},
      {"", "0"},
      {"  ", "0"},
      {"a1b2", "1"},
      {"١٢ 7", "7"},
      {"tt2147483647", "2147483647"},
      # decision: .NET's `(int)` cast reads -2147483648
      {"tt2147483648", nil},
      # .NET: OverflowException
      {"tt99999999999999999999", nil}
    ]

    for {text, value} <- rows, do: assert({text, of("imdbid", text)} == {text, value})
  end

  test "genre splits, trims, drops repeats before the _ turns into a space, and joins" do
    rows = [
      # .NET
      {"Sci_Fi Action,Action", "Sci Fi, Action"},
      {"Sci_Fi,Sci Fi", "Sci Fi, Sci, Fi"},
      {"Sci_Fi,Sci_Fi", "Sci Fi"},
      {"action,Action", "action, Action"},
      {"a\tb", "a\tb"},
      {"x#{@nbsp}y", "x#{@nbsp}y"},
      {"Drama,\tCrime#{@nbsp}", "Drama, Crime"},
      {"\t,Drama", "Drama"},
      {~S{(Drama) [Crime]|Thriller:Noir;"Doc"}, "Drama, Crime, Thriller, Noir, Doc"},
      {"", ""}
    ]

    for {text, value} <- rows, do: assert({text, of("genre", text)} == {text, value})
  end

  test "details and download resolve against the page's URL, or read nil" do
    rows = [
      # .NET
      {"torrents/1", "https://api.test/api/torrents/torrents/1"},
      {"/torrents/1", "https://api.test/torrents/1"},
      {"?page=2", "https://api.test/api/torrents/filter?page=2"},
      {"https://other.test/x?y=1", "https://other.test/x?y=1"},
      {"ftp://x/y", "ftp://x/y"},
      {" /a ", "https://api.test/a"},
      {"//cdn.test/p", "https://cdn.test/p"},
      {"/a/../b", "https://api.test/b"},
      {"magnet:?xt=urn:btih:abc", "magnet:?xt=urn:btih:abc"},
      # Cinder: RFC 3986's strict rule gives a result with no host. .NET throws
      # UriFormatException on each but `https:x`, which it reads on an https page as the
      # relative `x`: https://api.test/api/torrents/x
      {"http:foo", "http:foo"},
      {"http:///x", "http:///x"},
      {"https://", "https://"},
      {"//", "https://"},
      {"///x", "https:///x"},
      {"https:x", "https:x"},
      # Cinder: `URI.new/1` refuses a space and raw UTF-8, where .NET escapes them
      # (https://api.test/api/torrents/a%20b, https://api.test/%C3%A9)
      {"a b", nil},
      {"/é", nil},
      # Cinder: .NET keeps the page's query, which holds the key (an empty `download` reads nil
      # as blank)
      {"#top", nil},
      {"", nil}
    ]

    for name <- ["details", "download"], {text, value} <- rows do
      assert {name, text, of(name, text)} == {name, text, value}
    end
  end

  test "a reference that keeps a page query with no secret resolves" do
    page = URI.parse("https://api.test/api/torrents/filter?name=dune")
    link = "https://api.test/api/torrents/filter?name=dune#top"

    assert ResultValue.of("details", "#top", page, @request) == link
    assert ResultValue.of("download", "#top", page, @request) == link
  end

  test "an empty details reads a page URL with no secret, an empty download nil, a magnet trimmed" do
    page = URI.parse("https://api.test/api/torrents/filter?name=dune")

    assert ResultValue.of("details", "", page, @request) == URI.to_string(page)
    assert ResultValue.of("download", "  ", page, @request) == nil
    assert of("download", " magnet:?xt=urn:btih:abc ") == "magnet:?xt=urn:btih:abc"
    assert of("details", "magnet:?xt=urn:btih:abc") == "magnet:?xt=urn:btih:abc"
  end

  test "a nil text stays nil, and any other name keeps its text" do
    for name <- ["files", "year", "imdbid", "genre", "details", "download"],
        do: assert({name, of(name, nil)} == {name, nil})

    for name <- ["files_raw", "imdb", "tmdbid", "size", "seeders", "date", "category", "title"],
        do: assert({name, of(name, " 1 file ")} == {name, " 1 file "})
  end
end
