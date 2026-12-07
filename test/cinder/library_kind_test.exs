defmodule Cinder.LibraryKindTest do
  use Cinder.DataCase, async: false

  alias Cinder.LibraryKind

  test "labels cover every media kind" do
    assert Enum.map(LibraryKind.all(), &LibraryKind.label/1) ==
             ["Movies", "TV", "Ebooks", "Audiobooks"]
  end
end
