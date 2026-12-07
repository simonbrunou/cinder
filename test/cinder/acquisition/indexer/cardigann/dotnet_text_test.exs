defmodule Cinder.Acquisition.Indexer.Cardigann.DotnetTextTest do
  # Each expected value ran in `dotnet fsi` (.NET 8.0.427) on 2026-11-26, except the arguments
  # that are not UTF-8, marked by a comment where it sits, which .NET text cannot hold. Each ran
  # through the call Prowlarr b0b5774's filter makes: `ParseUtil.GetArgumentFromQueryString`,
  # `WebUtility.HtmlDecode`, `StringExtensions.UrlDecode` with `Encoding.UTF8` or code page 1251,
  # `WebEncoders.Base64UrlEncode` and `Base64UrlDecode`, and `ToLowerInvariant` and
  # `ToUpperInvariant`. Prowlarr's casing calls
  # `ToLower` and `ToUpper` under the host's culture; Cinder reads them in the invariant one.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.DotnetText

  describe "query_argument/2" do
    test "gives the first value of a parameter, its name in any case and its text decoded" do
      for {url, name, expected} <- [
            {"http://x/d?id=5&b=2", "id", "5"},
            {"http://x/d?id=5&id=6", "id", "5"},
            {"http://x/d?id=1#x", "id", "1"},
            {"http://x/d?ID=9", "id", "9"},
            {"http://x/d?id=a+b%20c%zz", "id", "a b c%zz"},
            {"http://x/d?id", "id", ""},
            {"http://x/d?id=", "id", ""},
            {"http://x/d?&id=3&", "id", "3"},
            {"http://x/#?id=4", "id", "4"},
            {"?id=%C3%A9%E9", "id", "é%E9"},
            {"http://x/d?id=1;b=2", "id", "1;b=2"},
            {"http://x/d?%69d=8", "id", "8"},
            {"http://x/d??id=1", "id", "1"},
            {"http://x/d?=5&id=2", "id", "2"},
            {"http://x/d?id=1&&id=2", "id", "1"},
            {"http://x/d?id=%2", "id", "%2"},
            {"http://x/d?id=%E2%82", "id", "%E2%82"},
            {"http://x/d?id=%E2%82%AC%FF", "id", "€%FF"},
            {"http://x/d?id=%ED%A0%80", "id", "%ED%A0%80"},
            {"http://x/d?%49D=7", "id", "7"},
            {"http://x/d?id=a=b", "id", "a=b"},
            {"http://x/d?id=%+41", "id", "% 41"},
            {"http://x/d?id=%-1", "id", "%-1"},
            # `%-F` is no escape, so the three bytes after it stay escaped; read as a byte, `-F`
            # would be 0xF1 and start a character with them.
            {"http://x/d?id=%-F%9F%98%80", "id", "%-F%9F%98%80"}
          ] do
        assert {url, DotnetText.query_argument(url, name)} == {url, {:ok, expected}}
      end
    end

    test "is :error where Prowlarr throws: no query, or no such parameter" do
      for {url, name} <- [
            {"http://x/d?id=5", "nope"},
            {"http://x/d", "id"},
            {"http://x/d?a=1#id=7", "id"},
            {"http://x/d?a=1?id=2", "id"},
            {"http://x/d? id=3", "id"},
            {"http://x/d?id =3", "id"},
            {"http://x/d?\u0131d=1", "ID"},
            {"http://x/d?\u017Fs=1", "SS"},
            {"http://x/d?\u00DF=1", "SS"}
          ] do
        assert {url, DotnetText.query_argument(url, name)} == {url, :error}
      end
    end
  end

  describe "html_decode/1" do
    test "reads the named, decimal and hex references .NET reads" do
      for {text, expected} <- [
            {"&amp;&lt;&gt;&quot;&#39;&apos;", "&<>\"''"},
            {"&#233;&#xE9;&#XE9;&eacute;&Eacute;&nbsp;", "ééééÉ\u00A0"},
            {"&#x1F600;", "😀"},
            {"&#0;", <<0>>},
            {"&# 65;", "A"},
            {"&#+65;", "A"},
            {"&#-0;", <<0>>},
            {"&#65 ;", "A"},
            {"&#\t65\t;", "A"},
            {"&#\v65;", "A"},
            {"&# +65;", "A"},
            {"&#0065;", "A"},
            {"&#x0041;", "A"},
            {"&#x00000041;", "A"},
            {"&#0000000065;", "A"},
            {"&#xE000;", ""},
            {"&#xfffe;", <<0xFFFE::utf8>>},
            {"&#X41;", "A"},
            {"&#1114111;", <<0x10FFFF::utf8>>},
            {"&#" <> String.duplicate("0", 40) <> "65;", "A"},
            {"&#x" <> String.duplicate("0", 40) <> "41;", "A"},
            {"&#-" <> String.duplicate("0", 30) <> ";", <<0>>}
          ] do
        assert {text, DotnetText.html_decode(text)} == {text, expected}
      end
    end

    test "leaves a reference it cannot read, and an & with no ; before the next &, as text" do
      for {text, expected} <- [
            {"&unknown;&amp&#;&#x;", "&unknown;&amp&#;&#x;"},
            {"&#xD800;&#1114112;", "&#xD800;&#1114112;"},
            {"&AMP;&#65&lt", "&AMP;&#65&lt"},
            {"a &amp;amp; b", "a &amp; b"},
            {"&#x 41;&#x+41;&#4294967296;&#xFFFFFFFF;",
             "&#x 41;&#x+41;&#4294967296;&#xFFFFFFFF;"},
            {"&#x110000;&#xDFFF;&#65.0;&#1,000;&#x1g;",
             "&#x110000;&#xDFFF;&#65.0;&#1,000;&#x1g;"},
            {"&#٣;", "&#٣;"},
            {"&#+ 65;", "&#+ 65;"},
            {"&#\u00A065;", "&#\u00A065;"},
            {"&", "&"},
            {"&;", "&;"},
            {"&#", "&#"},
            {"a&b;c", "a&b;c"},
            {"&foo &amp;", "&foo &"},
            {"&a&amp;", "&a&"},
            {"&#65&amp;", "&#65&"},
            {"x&amp&lt;", "x&amp<"}
          ] do
        assert {text, DotnetText.html_decode(text)} == {text, expected}
      end
    end
  end

  describe "url_encode/2 and url_decode/2" do
    test "decode + as a space and %XX as a byte in the charset, anything else as written" do
      for {text, charset, out} <- [
            {"%D0%94%D1%8E+x", :utf8, "Дю x"},
            {"%D0%94%D1%8E+x", :windows_1251, "Р”СЋ x"},
            {"%C4%FE%ED%E0", :utf8, "����"},
            {"%C4%FE%ED%E0", :windows_1251, "Дюна"},
            {"%zz%4", :windows_1251, "%zz%4"},
            {"%", :utf8, "%"},
            {"a%2", :utf8, "a%2"},
            {"%e9", :utf8, "�"},
            {"%e9", :windows_1251, "й"},
            {"%FF%FE", :windows_1251, "яю"},
            {"%c0%E1", :windows_1251, "Аб"},
            {"Дюна%20", :utf8, "Дюна "},
            {"Дюна%20", :windows_1251, "Дюна "},
            {"%u0041", :utf8, "%u0041"},
            {"%-1", :utf8, "%-1"},
            {"%+1", :utf8, "% 1"},
            {"a%2B", :utf8, "a+"},
            {"%2b%2B", :utf8, "++"},
            {"100%", :utf8, "100%"},
            {"%%41", :utf8, "%A"}
          ] do
        assert {text, charset, DotnetText.url_decode(text, charset)} == {text, charset, out}
      end
    end
  end

  describe "base64url_encode/1 and base64url_decode/1" do
    test "decode either alphabet, padding optional, bytes that are not UTF-8 as U+FFFD" do
      for {text, out} <- [
            {"Pz8-", "??>"},
            {"Pz8_", "???"},
            {"Pz8+", "??>"},
            {"Pz8/", "???"},
            {"Pz8", "??"},
            {"YQ", "a"},
            {"YQ==", "a"},
            {"YQ=", "a"},
            {"YR==", "a"},
            {"_w", "�"},
            {"", ""},
            {"0JTRjtC90LA", "Дюна"},
            {"YWJj\r\n\r\n", "abc"},
            {"Q U J D ", "ABC"},
            {"YWJj    ", "abc"}
          ] do
        assert {text, DotnetText.base64url_decode(text)} == {text, {:ok, out}}
      end
    end
  end

  test "downcase/1 and upcase/1 map one character to one, as the invariant culture does" do
    for {text, lower, upper} <- [
          {"ß", "ß", "ß"},
          {"ΣΑΣ", "σασ", "ΣΑΣ"},
          {"İ", "İ", "İ"},
          {"ǅ", "ǆ", "Ǆ"},
          {"ﬀ", "ﬀ", "ﬀ"},
          {"ŉ", "ŉ", "ŉ"},
          {"ᾳ", "ᾳ", "ᾼ"},
          {"Straße ΑΒΓ", "straße αβγ", "STRAßE ΑΒΓ"},
          {"\u1F80\u1F97\u1FA7", "\u1F80\u1F97\u1FA7", "\u1F88\u1F9F\u1FAF"},
          {"\u1F87\u1F90\u1FA0", "\u1F87\u1F90\u1FA0", "\u1F8F\u1F98\u1FA8"},
          {"\u1FC3\u1FF3\u1F88\u1FB2", "\u1FC3\u1FF3\u1F80\u1FB2", "\u1FCC\u1FFC\u1F88\u1FB2"}
        ] do
      assert {text, DotnetText.downcase(text), DotnetText.upcase(text)} == {text, lower, upper}
    end
  end

  test "each function reads bytes that are not UTF-8 as U+FFFD, and never raises" do
    # .NET text cannot hold these bytes, so no row here ran in .NET.
    bad = <<"a", 0xFF, "/">>
    fffd = "a\uFFFD/"

    for {name, fun, out} <- [
          {:query_argument, &DotnetText.query_argument(<<"?id=", &1::binary>>, <<"id", 0xFF>>),
           :error},
          {:query_argument, &DotnetText.query_argument(<<"?id=", &1::binary>>, "id"),
           {:ok, fffd}},
          {:html_decode, &DotnetText.html_decode/1, fffd},
          {:html_encode, &DotnetText.html_encode/1, fffd},
          {:url_encode, &DotnetText.url_encode(&1, :windows_1251), "a%3F%2F"},
          {:url_decode, &DotnetText.url_decode(&1, :utf8), fffd},
          {:base64url_encode, &DotnetText.base64url_encode/1,
           Base.url_encode64(fffd, padding: false)},
          {:base64url_decode, &DotnetText.base64url_decode/1, :error},
          {:downcase, &DotnetText.downcase/1, fffd},
          {:upcase, &DotnetText.upcase/1, "A\uFFFD/"},
          {:strip_diacritics, &DotnetText.strip_diacritics/1, fffd},
          {:valid_file_name, &DotnetText.valid_file_name/1, "a\uFFFD_"},
          {:validate, &DotnetText.validate(&1, "a\uFFFD"), "a\uFFFD"}
        ] do
      assert {name, fun.(bad)} == {name, out}
    end
  end
end
