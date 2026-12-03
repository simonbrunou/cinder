defmodule Cinder.Acquisition.Indexer.Cardigann.XmlSelectorTest do
  # The strict grammar a selector on an XML answer passes (#1678), and the answers
  # `XmlTree.select/3` gives for each form it lets through (#1870): the ones Floki 0.38.5 gave on
  # `XmlRows`' numbered tree before #1870 (`Cinder.Test.FlokiXml`).
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.{XmlSelector, XmlTree}
  alias Cinder.Test.FlokiXml

  @xml """
  <rss xmlns:torznab="urn:t"><channel>
  <item id="a" class="big new"><title>One</title></item>
  <item lang="en-US"><title>Two</title><torznab:attr name="seeders" value="4"/></item>
  <Item><title>Three</title></Item>
  </channel></rss>
  """

  # Each form the grammar reads, with the texts Floki 0.38.5 answered on `@xml` before #1870.
  @forms [
    {"title", ["One", "Two", "Three"]},
    {"rss > channel > item > title", ["One", "Two"]},
    {"channel title", ["One", "Two", "Three"]},
    {"item#a", ["One"]},
    {"item.big", ["One"]},
    {"item.big.new", ["One"]},
    {"[lang]", ["Two"]},
    {"[lang=en-US]", ["Two"]},
    {~S([lang="en-US"]), ["Two"]},
    {"[lang='en-US']", ["Two"]},
    {"[lang|=en]", ["Two"]},
    {"[lang^=en]", ["Two"]},
    {"[lang$=US]", ["Two"]},
    {"[lang*=n-U]", ["Two"]},
    {"[class~=new]", ["One"]},
    {"[ name = seeders ]", [""]},
    {"item + item > title", ["Two"]},
    {"item ~ Item > title", ["Three"]},
    {"Item > title", ["Three"]},
    {"*#a > title", ["One"]},
    {"item#a > title, Item > title", ["One", "Three"]},
    {"  title  ", ["One", "Two", "Three"]}
  ]

  defp compiled!(selector, token) do
    assert {:ok, %{selectors: selectors, needles: needles}} = XmlSelector.compile(selector, token)
    {selectors, needles}
  end

  defp select(xml, selector) do
    {:ok, tree} = XmlTree.parse(xml)
    {selectors, needles} = compiled!(selector, "oracle")
    marks = for {needle, n} <- Enum.with_index(needles), do: {"cinder-oracle-c#{n}", needle}
    {tree, tree |> XmlTree.select(selectors, XmlTree.marks(tree, marks)) |> Tuple.to_list()}
  end

  defp texts(selector) do
    {tree, ids} = select(@xml, selector)
    Enum.map(ids, &XmlTree.text(tree, &1, []))
  end

  test "each form the grammar reads compiles and Cinder's matcher answers it as Floki did" do
    for {selector, expected} <- @forms do
      assert {selector, texts(selector)} == {selector, expected}
    end
  end

  # Nesting, siblings, text between elements, a prefixed name, mixed-case names, and `:contains`
  # markers. Floki's walk answered `a > a` out of document order; `XmlRows` sorted its answers by
  # number, so both sides are compared sorted.
  @tree """
  <rss xmlns:torznab="urn:t"><channel>
  <item id="a" class="big new"><title>One <b>x</b></title><a><a><a k="v">deep</a></a></a></item>
  t<item lang="en-US"><title>Two</title><torznab:attr name="seeders" value="4"/><b/></item>
  <Item class="x\ty"><title>Three</title><item><title>Four</title></item></Item>
  <pubDate>Wed</pubDate><PubDate>Thu</PubDate>
  </channel></rss>
  """

  test "each form answers the elements Floki answered on XmlRows' numbered tree" do
    extra = [
      "a > a",
      "a a",
      "item a a",
      "item > a > a",
      "title + a",
      "title ~ b",
      "channel > item, a",
      "pubDate",
      "PubDate",
      "attr",
      "item[id]",
      "[class~=y]",
      ~S|title:contains("One")|,
      ~S|item:contains("x") > a|,
      ~S|*:contains("")|
    ]

    for selector <- Enum.map(@forms, &elem(&1, 0)) ++ extra do
      assert {selector, select(@tree, selector) |> elem(1)} ==
               {selector, FlokiXml.find(@tree, selector)}
    end
  end

  # Floki 0.38.5's answers that are not AngleSharp's, kept so no definition reads otherwise after
  # #1870. Each row holds Floki's answer, which both sides must give, and AngleSharp's, which no
  # assertion reads: a `dotnet fsi` run on #1870 (.NET SDK 8.0.428) of AngleSharp.Xml 1.3.1's
  # `XmlParser().ParseDocument(xml)` then AngleSharp 1.10.5's `QuerySelectorAll(selector)`, as
  # Prowlarr reads XML at `b0b5774`. The `a ~ b, zzz` row differs from neither.
  test "Floki 0.38.5's quirks stay as they were" do
    rows = [
      # Floki's walk over the tuples reads `~` up to a later sibling's descendants.
      {"<r><a/><x><b/></x></r>", "a ~ b", [3], []},
      # A comma list made Floki build its `HTMLTree`, which reads `~` as siblings only.
      {"<r><a/><x><b/></x></r>", "a ~ b, zzz", [], []},
      # Floki keeps the last `#id` of a compound.
      {~S(<r><a id="i"/><a id="j"/></r>), "a#i#j", [2], []},
      # Floki reads an absent attribute as "" for an operator.
      {~S(<r><a/><a k="v"/></r>), ~S(a[k=""]), [1], []},
      {~S(<r><a/><a k="v"/></r>), ~S(a[k^=""]), [1, 2], []},
      # Floki splits a class on space, tab and newline only.
      {~s(<r><a class="x\ry"/><a class="x\ty"/></r>), "a.y", [2], [1, 2]},
      # Floki matches a type in its case only.
      {"<r><pubDate/><PubDate/></r>", "pubDate", [1], [1, 2]}
    ]

    for {xml, selector, floki, _angle_sharp} <- rows do
      assert {selector, select(xml, selector) |> elem(1)} == {selector, floki}
      assert {selector, FlokiXml.find(xml, selector)} == {selector, floki}
    end
  end

  test "every chain of up to three steps over a small alphabet answers as Floki did" do
    compounds = ["a", "item", "*", "[k]", ".big", "title"]
    combinators = [" ", " > ", " + ", " ~ "]

    chains =
      for c1 <- compounds,
          rest <- [[]] ++ for(k <- combinators, c <- compounds, do: [k, c]),
          rest2 <- [[]] ++ for(k <- combinators, c <- compounds, do: [k, c]),
          rest != [] or rest2 == [],
          do: Enum.join([c1 | rest ++ rest2])

    assert length(chains) == 3_606

    for selector <- chains do
      assert {selector, select(@tree, selector) |> elem(1)} ==
               {selector, FlokiXml.find(@tree, selector)}
    end
  end

  test ":contains goes through as a marker and a needle" do
    assert {:ok, %{whole: whole, needles: ["One"]}} =
             XmlSelector.compile(~S|title:contains("One")|, "t")

    refute whole =~ ":contains"
  end

  test "any other pseudo-class is refused by its name" do
    for {selector, name} <- [
          {"item:has(title)", "has"},
          {"item:not(.big)", "not"},
          {"item:empty", "empty"},
          {"item:first-child", "first-child"},
          {"item:nth-child(2)", "nth-child"},
          {"title:contains(\"x\"):root", "root"}
        ] do
      assert {selector, XmlSelector.compile(selector, "t")} ==
               {selector, {:error, {:xml_selector, name}}}
    end
  end

  test "anything else the grammar does not read is refused as invalid" do
    for selector <- [
          "",
          " ",
          ",",
          "item,",
          ", item",
          "item >",
          "> item",
          "item >> title",
          "1item",
          "--item",
          "#",
          ".",
          "#1",
          "[]",
          "[lang",
          "[lang=]",
          "[lang==x]",
          "[lang=en US]",
          "[lang!=x]",
          "[lang=\"x]",
          "[1=x]",
          "t\\:title",
          "item/*c*/",
          "{{ .Nope }}",
          "item:",
          ":#",
          "item::before",
          "item:" <> String.duplicate("a", 33),
          "item@x",
          "ns|item"
        ] do
      assert {selector, XmlSelector.compile(selector, "t")} ==
               {selector, {:error, {:xml_selector, :invalid}}}
    end
  end
end
