defmodule Cinder.BooksSearchTest do
  use Cinder.DataCase, async: true

  import Mox

  alias Cinder.Books
  alias Cinder.Books.{PrimaryMetadataMock, SecondaryMetadataMock}

  setup :verify_on_exit!

  test "search reports an outage when every provider errors" do
    expect(PrimaryMetadataMock, :search, fn "dune" -> {:error, :timeout} end)
    expect(SecondaryMetadataMock, :search, fn "dune" -> {:error, :not_configured} end)

    assert Books.search("dune") == {:error, :providers_unavailable}
  end
end
