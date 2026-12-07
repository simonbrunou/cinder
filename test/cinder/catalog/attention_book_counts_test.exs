defmodule Cinder.Catalog.AttentionBookCountsTest do
  # #773: `attention_count/0` (the Activity nav badge) adds the held book targets.
  use Cinder.DataCase, async: false

  import Cinder.BooksFixtures

  alias Cinder.Catalog.Attention

  defp seed_every_state do
    for {state, _} <- book_states(), kind <- [:ebook, :audiobook], do: book_target_in(state, kind)
  end

  test "attention_count/0 adds held book targets and nothing else of theirs" do
    seed_every_state()

    assert Attention.attention_count() == 2
  end
end
