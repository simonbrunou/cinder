defmodule Cinder.Acquisition.Indexer.Cardigann.ResultValueTest do
  # #1838. The rows marked .NET came from a `dotnet fsi` run on SDK 8.0.428 (the repo flake's
  # `nixpkgs#dotnet-sdk_8`) of copies of Prowlarr `b0b5774`'s `ParseUtil.CoerceInt` (with
  # `NormalizeNumber(s, true)`, `int.Parse(…, NumberStyles.Any, CultureInfo.InvariantCulture)`)
  # and `(int)ParseUtil.GetLongFromString(s).GetValueOrDefault()`. The
  # rows marked "decision" follow #1838's triage decisions where .NET answers otherwise.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.ResultValue

  @key "k3y-0f-the-t3st"
  @page URI.parse("https://api.test/api/torrents/filter?api_token=#{@key}&name=dune")
  @request %{secrets: [@key], charset: :utf8}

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
end
