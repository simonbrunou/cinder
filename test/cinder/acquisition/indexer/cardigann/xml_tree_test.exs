defmodule Cinder.Acquisition.Indexer.Cardigann.XmlTreeTest do
  # `XmlTree.text/3` (#1870). Its matching is tested against Floki in `XmlSelectorTest`.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.XmlTree

  # A field value lives on in its row after the search, so it holds its own bytes, not a slice
  # of the whole answer's text.
  test "text/3 answers a binary of its own, with or without removed descendants" do
    xml =
      "<r><t>" <>
        String.duplicate("y", 88) <> "<b>x</b></t>" <> String.duplicate("<z>q</z>", 300) <> "</r>"

    {:ok, tree} = XmlTree.parse(xml)

    for {removed, expected} <- [
          {[], String.duplicate("y", 88) <> "x"},
          {[2], String.duplicate("y", 88)}
        ] do
      text = XmlTree.text(tree, 1, removed)
      assert text == expected
      assert :binary.referenced_byte_size(text) == byte_size(text)
    end
  end
end
