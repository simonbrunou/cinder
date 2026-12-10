defmodule Cinder.Acquisition.Indexer.Cardigann.FiltersTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Cinder.Acquisition.Indexer.Cardigann.Filters

  @now ~U[2026-11-25 19:45:30Z]

  defp f(name, args \\ nil), do: %{name: name, args: args}
  defp run(input, filters, vars \\ %{}), do: Filters.apply(input, filters, vars, @now)

  describe "supported/0" do
    test "lists the filters of #1670, #1677, #1678 and #1802" do
      assert Filters.supported() ==
               ~w(append base64decode base64encode dateparse diacritics fuzzytime hexdump
                  htmldecode htmlencode jsonjoinarray prepend querystring re_replace regexp reltime
                  replace split strdump timeago timeparse tolower toupper trim urldecode urlencode
                  validate validfilename)
    end
  end

  describe "jsonjoinarray" do
    test "joins the texts of the array the path selects with the separator" do
      json = ~S({"v": ["Action", 2, 2.5, true, null, {"k": "v"}], "n": {"genres": ["a", "b"]}})

      assert run(json, [f("jsonjoinarray", ["$.v", ""])]) ==
               {:ok, "Action22.5True" <> ~s({\n  "k": "v"\n})}

      assert run(json, [f("jsonjoinarray", ["n.genres", ", "])]) == {:ok, "a, b"}
      assert run(~S({"v": []}), [f("jsonjoinarray", ["$.v", ","])]) == {:ok, ""}
    end

    test "an object joins its properties as JSON, a scalar joins nothing" do
      json = ~S({"o": {"a": 1, "b": [1]}, "s": "text"})

      assert run(json, [f("jsonjoinarray", ["o", "|"])]) ==
               {:ok, ~s("a": 1|"b": [\n  1\n])}

      assert run(json, [f("jsonjoinarray", ["s", "|"])]) == {:ok, ""}
    end

    test "a joined text past the chain's budget is the output cap, and one at it reads" do
      # 65,536 bytes joined, the budget of `Template.output_cap/0`, then one byte more.
      items = String.duplicate("0,", 32_766) <> "0"
      assert {:ok, text} = run(~s({"v": [10,#{items}]}), [f("jsonjoinarray", ["$.v", ","])])
      assert byte_size(text) == 65_536

      assert run(~s({"v": [100,#{items}]}), [f("jsonjoinarray", ["$.v", ","])]) ==
               {:error, :filter_output_cap}
    end

    test "arguments of the wrong shape are an argument tag" do
      assert run(~S({"v": [1]}), [f("jsonjoinarray", "$.v")]) ==
               {:error, {:filter_args, "jsonjoinarray"}}
    end
  end

  describe "the budget and the checked-bytes bound" do
    test ":max_bytes sets the chain's budget, the output cap by default" do
      double = [f("re_replace", ["(a{100})", "$1$1"])]
      text = String.duplicate("a", 40_000)
      assert run(text, double) == {:error, :filter_output_cap}

      assert Filters.apply(text, double, %{}, @now, max_bytes: 80_004) ==
               {:ok, String.duplicate("a", 80_000)}

      assert Filters.apply(text, double, %{}, @now, max_bytes: 80_003) ==
               {:error, :filter_output_cap}
    end

    # 96 KiB of `a` checks 98,304 * 98,305 / 2 bytes over its runs, past (64 KiB)².
    test "only a chain given :max_checked_bytes bounds its re_replace" do
      text = String.duplicate("a", 98_304)
      strip = [f("re_replace", ["a", ""])]
      assert run(text, strip) == {:ok, ""}

      assert Filters.apply(text, strip, %{}, @now, max_checked_bytes: 4_294_967_296) ==
               {:error, :regex_limit}
    end
  end

  describe "each filter" do
    test "split outside the parts, or with a bad argument, is an error tag" do
      assert run("a=b", [f("split", ["=", "2"])]) == {:error, :split_index}
      assert run("a=b", [f("split", ["=", "-3"])]) == {:error, :split_index}
      assert run("a=b", [f("split", ["=", "x"])]) == {:error, {:filter_args, "split"}}
      assert run("a=b", [f("split", ["", "0"])]) == {:error, {:filter_args, "split"}}
      assert run("a=b", [f("split", "=")]) == {:error, {:filter_args, "split"}}
    end

    test "regexp gives the first match's group 1, empty text when nothing matches" do
      assert run("Show S02E01", [f("regexp", "(?i)(S\\d{1,3})")]) == {:ok, "S02"}
      assert run("Show", [f("regexp", "(?i)(S\\d{1,3})")]) == {:ok, ""}
      assert run("Show", [f("regexp", ["(S)"])]) == {:error, {:filter_args, "regexp"}}
    end

    test "re_replace inserts a $ from or, and, join, range or a nested re_replace as text" do
      vars = %{".X" => "$0", ".L" => ["$0", "$`"]}

      for {replacement, expected} <- [
            {"{{ or .X \"z\" }}", "$0"},
            {"{{ and .X .X }}", "$0"},
            {"{{ join .L \",\" }}", "$0,$`"},
            {"{{ range .L }}{{.}}{{ end }}", "$0$`"},
            {"{{ re_replace .X \"z\" \"y\" }}", "$0"}
          ] do
        result = run("a", [f("re_replace", ["a", replacement])], vars)
        assert {replacement, result} == {replacement, {:ok, expected}}
      end
    end

    test "re_replace keeps its escape boundary at both edges of an inserted value (#1786)" do
      # #1786 kept the boundary: the whole rendered replacement reads as .NET syntax. In the
      # first row the written $ pairs with the first $ of the escaped $$0, so $0 then reads as
      # the match; in the next three it reads $0, $& or ${x} with the value's first characters.
      # `$1{{ .X }}` reads as $12, a group the pattern lacks, so it stays text. A value ending in
      # $ becomes $$, one $ before a written 0 or $0.
      rows = [
        {"a", "${{ .X }}", "$0", {:ok, "$ab"}},
        {"a", "${{ .X }}", "0", {:ok, "ab"}},
        {"a", "${{ .X }}", "&", {:ok, "ab"}},
        {"a", "${{ .X }}", "{x}", {:error, {:not_supported, {:replacement, "${name}"}}}},
        {"(a)", "$1{{ .X }}", "2", {:ok, "$12b"}},
        {"a", "{{ .X }}0", "$", {:ok, "$0b"}},
        {"a", "{{ .X }}$0", "$", {:ok, "$ab"}}
      ]

      # One comparison over the whole table, so a failure shows every row that differs.
      results =
        for {pattern, replacement, value, _expected} <- rows do
          result = run("ab", [f("re_replace", [pattern, replacement])], %{".X" => value})
          {pattern, replacement, value, result}
        end

      assert results == rows
    end

    test "trim trims whitespace, or its argument's first character at both ends" do
      assert run("  x ", [f("trim")]) == {:ok, "x"}
      # .NET's String.Trim() also trims a no-break space and an em space.
      assert run(<<0xA0::utf8>> <> " x" <> <<0x2003::utf8>>, [f("trim")]) == {:ok, "x"}
      assert run("--x--", [f("trim", "-+")]) == {:ok, "x"}
      assert run("x", [f("trim", "")]) == {:error, {:filter_args, "trim"}}
    end

    test "dateparse writes the canonical text, and leaves text it cannot read unchanged" do
      filters = [f("append", " -00:00"), f("dateparse", "yyyy-MM-dd HH:mm zzz")]
      assert run("2026-11-25 14:02", filters) == {:ok, "2026-11-25T14:02:00Z"}
      assert run("25/11/2026", [f("dateparse", "dd/MM/yyyy")]) == {:ok, "2026-11-25T00:00:00Z"}
      assert run("garbage", [f("dateparse", "yyyy-MM-dd")]) == {:ok, "garbage"}

      assert run("2026", [f("dateparse", "yyyy fff")]) ==
               {:error, {:not_supported, {:date_layout, "fff"}}}
    end

    test "a filter the engine does not run is a not-supported tag" do
      assert run("{}", [f("trim"), f("rot13")]) ==
               {:error, {:not_supported, {:filter, "rot13"}}}

      assert run("x", [f("nope")]) == {:error, {:not_supported, {:filter, "nope"}}}
    end

    test "input of the wrong shape is an error tag, never a raise" do
      assert Filters.apply(nil, [], %{}, @now) == {:error, :filter_invalid}
      assert Filters.apply("x", nil, %{}, @now) == {:error, :filter_invalid}
      assert run("x", [%{args: "y"}]) == {:error, :filter_invalid}
      assert run("x", ["trim"]) == {:error, :filter_invalid}
      assert run("x", [%{name: 42, args: nil}]) == {:error, :filter_invalid}
      refute Filters.andmatch?(nil, "Dune", nil)
    end
  end

  describe "the filters of #1677" do
    test "an encoding option outside the charsets is an error tag, never a raise" do
      for encoding <- ["UTF-8", :latin9, nil] do
        assert {encoding, Filters.apply("a b", [f("urlencode")], %{}, @now, encoding: encoding)} ==
                 {encoding, {:error, :encoding_invalid}}
      end

      assert Filters.apply("a b", [f("urlencode")], %{}, @now, encoding: :windows_1252) ==
               {:ok, "a+b"}
    end

    test "htmldecode and htmlencode read and write HTML character references" do
      assert run("Tom &amp; Jerry &#233;&eacute;&bogus;", [f("htmldecode")]) ==
               {:ok, "Tom & Jerry éé&bogus;"}

      assert run("<b>é</b>", [f("htmlencode")]) == {:ok, "&lt;b&gt;&#233;&lt;/b&gt;"}
    end

    test "timeago and reltime write the time the text counts back from now" do
      assert run("2 hours ago", [f("timeago")]) == {:ok, "2026-11-25T17:45:30Z"}
      assert run("1 day, 3 hours ago", [f("reltime")]) == {:ok, "2026-11-24T16:45:30Z"}
      assert run("just now", [f("timeago")]) == {:ok, "2026-11-25T19:45:30Z"}
      assert run("2 fortnights", [f("timeago")]) == {:error, {:filter_failed, "timeago"}}
      assert run("3000 years", [f("reltime")]) == {:error, {:filter_failed, "reltime"}}
    end

    test "fuzzytime writes the time DotnetDate.from_unknown/2 reads, and fails where it cannot" do
      # The rows of DotnetDateFromUnknownTest, from the 2026-11-25 19:45:30 UTC of this module.
      assert run("Yesterday 14:22", [f("fuzzytime")]) == {:ok, "2026-11-24T14:22:00Z"}
      assert run("Yesterday 14:22 +08:00", [f("fuzzytime")]) == {:ok, "2026-11-24T06:22:00Z"}
      assert run("Saturday at 14:22", [f("fuzzytime")]) == {:ok, "2026-11-21T14:22:00Z"}

      assert run("Wed, 25 Nov 2026 13:02:00 +1", [f("fuzzytime")]) ==
               {:ok, "2026-11-25T12:02:00Z"}

      assert run("12:25am", [f("fuzzytime")]) == {:ok, "2026-11-25T00:25:00Z"}
      assert run("garbage", [f("fuzzytime")]) == {:error, {:filter_failed, "fuzzytime"}}
      assert run("Today 14h22", [f("fuzzytime")]) == {:error, {:filter_failed, "fuzzytime"}}
      # The text a filter wrote reads back: `dateparse`'s canonical text, then `fuzzytime`.
      filters = [f("dateparse", "dd/MM/yyyy"), f("fuzzytime")]
      assert run("25/11/2026", filters) == {:ok, "2026-11-25T00:00:00Z"}
    end

    test "hexdump and strdump give their input unchanged, with or without an argument" do
      input = "a\r\n\u00A0" <> <<0xFF>>

      for filter <- [f("hexdump"), f("strdump"), f("strdump", "tag"), f("strdump", ["x"])] do
        assert {filter, run(input, [filter])} == {filter, {:ok, input}}
      end
    end

    test "a text filter reads bytes that are not UTF-8 as U+FFFD, and never raises" do
      bad = <<"a", 0xFF, "b">>

      for {filter, out} <- [
            {f("tolower"), "a\uFFFDb"},
            {f("toupper"), "A\uFFFDB"},
            {f("htmldecode"), "a\uFFFDb"},
            {f("htmlencode"), "a\uFFFDb"},
            {f("base64encode"), "Ye-_vWI"},
            {f("urlencode"), "a%EF%BF%BDb"},
            {f("urldecode"), "a\uFFFDb"},
            {f("validfilename"), "a\uFFFDb"},
            {f("diacritics", "replace"), "a\uFFFDb"},
            {f("validate", "a\uFFFDb"), "a\uFFFDb"},
            {f("prepend", "x"), "xa\uFFFDb"}
          ] do
        assert {filter, run(bad, [filter])} == {filter, {:ok, out}}
      end

      for {filter, out} <- [
            {f("querystring", "id"), {:ok, "\uFFFD"}},
            {f("timeago"), {:ok, "2026-11-25T19:45:30Z"}},
            {f("fuzzytime"), {:ok, "2026-11-25T19:45:30Z"}},
            {f("base64decode"), {:error, {:filter_failed, "base64decode"}}}
          ] do
        input =
          case filter.name do
            "querystring" -> <<"?id=", 0xFF>>
            # `now` then U+FFFD reads as now; the bytes as they came would be :error.
            "fuzzytime" -> <<"now", 0xFF>>
            _other -> bad
          end

        assert {filter, run(input, [filter])} == {filter, out}
      end
    end
  end

  describe "errors and logs" do
    test "hold no subject, pattern, replacement or variable value" do
      secret = "Zx9secretQ"
      vars = %{".Config.apikey" => secret, ".X" => String.duplicate("a", 40) <> secret <> "!"}

      cases = [
        {secret <> String.duplicate(" a", 30_000), [f("trim"), f("trim")], :filter_output_cap},
        {String.duplicate("a", 40) <> "!" <> secret, [f("regexp", "^(\\w+\\s?)+$")],
         :regex_limit},
        {secret, [f("regexp", "(" <> secret)], :regex_invalid},
        {secret, [f("append", "{{ .Nope" <> secret <> " }}")], {:unknown_variable, :variable}},
        {secret, [f("re_replace", ["x(" <> secret <> ")?", "${" <> secret <> "}"])],
         {:not_supported, {:replacement, "${name}"}}},
        {secret, [f("append", "{{ re_replace .X \"^(\\w+\\s?)+$\" \"y\" }}")], :regex_limit},
        {"é" <> secret, [f("re_replace", ["\\C", "x"])], :regex_invalid},
        {<<0x1C>> <> "é" <> secret, [f("re_replace", ["\\c\\\\C", "x"])], :regex_invalid}
      ]

      for {input, filters, reason} <- cases do
        log = capture_log(fn -> send(self(), {:result, run(input, filters, vars)}) end)
        assert_received {:result, {:error, ^reason} = error}
        refute inspect(error, limit: :infinity, printable_limit: :infinity) =~ secret
        refute log =~ secret
      end
    end
  end

  describe "andmatch?/3" do
    test "keeps a row when two terms, or the only term, occur in the title or description" do
      for {query, title, description, keep?} <- [
            {"dune part two", "Dune Part Two 2024", nil, true},
            {"dune", "Dune Part Two 2024", nil, true},
            {"DUNE", "dune part two 2024", "", true},
            {"the matrix", "Dune Part Two 2024", nil, false},
            {"dune matrix", "Dune", "a matrix rip", true},
            {"dune matrix", "Dune", "a rip", false},
            {"dune matrix", "Dune", nil, false},
            {"the an", "the an", "the an", false},
            {"", "Dune", nil, false},
            {"a b c", "a b c", nil, false},
            # 2 of 3 terms is enough; a term may match inside a word.
            {"dune part three", "Dune Part Two", nil, true},
            {"dune: part-two!", "Dune Part Two", nil, true},
            {"AND OF dune", "Dune", nil, true},
            {"é dune", "Dune", nil, true},
            # .NET's \w excludes ³ (a No digit), so it splits the term.
            {"ab³cd", "ab cd", nil, true}
          ] do
        cell = {query, title, description, Filters.andmatch?(query, title, description)}
        assert cell == {query, title, description, keep?}
      end
    end
  end
end
