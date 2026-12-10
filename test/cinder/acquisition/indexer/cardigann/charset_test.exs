defmodule Cinder.Acquisition.Indexer.Cardigann.CharsetTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.Charset

  @names ~w(windows-1250 windows-1251 windows-1252 windows-1255 windows-1256 windows-874
            ISO-8859-1 ISO-8859-2)

  defp charset!(name) do
    {:ok, charset} = Charset.fetch(name)
    charset
  end

  describe "decode/2 and encode/2" do
    test "a character the charset cannot hold encodes as ?, two past U+FFFF" do
      # .NET 8.0.427 writes ? for Ж in windows-1252 and ?? for 😀 (two UTF-16 units) in each.
      for name <- @names do
        charset = charset!(name)
        assert {name, Charset.encode("a沙b😀", charset)} == {name, "a?b??"}
      end

      assert Charset.encode("Ж", charset!("windows-1252")) == "?"
      assert Charset.encode("€", charset!("ISO-8859-1")) == "?"
    end

    test "ASCII passes through each charset unchanged" do
      ascii = for byte <- 0..0x7F, into: <<>>, do: <<byte>>

      for charset <- Charset.charsets() do
        assert {charset, Charset.decode(ascii, charset)} == {charset, ascii}
        assert {charset, Charset.encode(ascii, charset)} == {charset, ascii}
      end
    end
  end

  describe "fetch/1" do
    test "any other name, or a value that is not text, is :error" do
      assert Charset.fetch("koi8-r") == :error
      assert Charset.fetch("windows-1253") == :error
      assert Charset.fetch(nil) == :error
    end
  end
end
