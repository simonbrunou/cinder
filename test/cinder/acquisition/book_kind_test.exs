defmodule Cinder.Acquisition.BookKindTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.BookKind
  alias Cinder.LibraryKind

  describe "every book kind" do
    test "has rules, so a kind added to LibraryKind cannot reach the judge without them" do
      assert Enum.sort(BookKind.all()) == Enum.sort(LibraryKind.books())

      for kind <- LibraryKind.books() do
        assert %BookKind{media_kind: ^kind} = BookKind.fetch!(kind)
      end
    end
  end

  test "a video kind has no book rules" do
    assert_raise ArgumentError, fn -> BookKind.fetch!(:movies) end
  end
end
