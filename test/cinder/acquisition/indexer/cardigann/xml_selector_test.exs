defmodule Cinder.Acquisition.Indexer.Cardigann.XmlSelectorTest do
  # The strict grammar a selector on an XML answer passes (#1678), and the answers
  # `XmlTree.select/3` gives for each form it lets through (#1870): the ones Floki 0.38.5 gave on
  # `XmlRows`' numbered tree before #1870 (`Cinder.Test.FlokiXml`).
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.{XmlSelector, XmlTree}
  alias Cinder.Test.FlokiXml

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
