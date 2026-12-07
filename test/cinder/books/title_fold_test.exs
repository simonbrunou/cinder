defmodule Cinder.Books.TitleFoldTest do
  use ExUnit.Case, async: true

  alias Cinder.Books.TitleFold

  describe "tokens/1" do
    test "drops apostrophes rather than splitting on them" do
      assert TitleFold.tokens("Ender's Game") == ["enders", "game"]
    end

    test "nil folds to no tokens" do
      assert TitleFold.tokens(nil) == []
    end

    test "malformed UTF-8 does not raise" do
      assert is_list(TitleFold.tokens(<<0xFF, 0xFE>> <> "Beloved"))
    end
  end

  describe "lossy?/1" do
    test "nil is not lossy" do
      refute TitleFold.lossy?(nil)
    end
  end

  describe "drop_article/1" do
    test "never drops the only token" do
      assert TitleFold.drop_article(["the"]) == ["the"]
    end
  end
end
