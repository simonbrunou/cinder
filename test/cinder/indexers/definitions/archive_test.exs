defmodule Cinder.Indexers.Definitions.ArchiveTest do
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Definitions.Archive
  alias Cinder.Test.DefinitionsZip

  @commit "56b20b19c18fee53869fca2bca72ba59101da2f9"
  @root "Indexers-56b20b19c18fee53869fca2bca72ba59101da2f9/"
  @versions """
  # Comment lines and blank lines are skipped.

  CURRENT_VERSION=11
  MAX_VERSION=12
  MIN_VERSION=11
  NEXT_VERSION=13
  """

  defp read(files), do: Archive.read(DefinitionsZip.codeload(@commit, files), @commit)

  describe "read/2 on a codeload archive" do
    test "reads VERSIONS only at the root" do
      assert {:error, :versions_missing} =
               read([
                 {"docs/VERSIONS", @versions},
                 {"VERSIONS.bak", @versions},
                 {"definitions/v11/a.yml", "x"}
               ])
    end
  end

  describe "read/2 refuses a layout other than one root folder for the commit" do
    test "an entry outside the root folder" do
      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}, {"README.md", "x"}])

      assert {:error, :archive_layout} = Archive.read(zip, @commit)
    end
  end

  describe "read/2 refuses an unsafe entry name" do
    test "a kept name with a .. component" do
      assert {:error, :archive_entry_unsafe} =
               read([{"VERSIONS", @versions}, {"definitions/v11/../../evil.yml", "x"}])
    end

    test "a skipped name with a .. component" do
      assert {:error, :archive_entry_unsafe} =
               read([{"VERSIONS", @versions}, {"scripts/../x.sh", "x"}])
    end

    test "an absolute name" do
      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}, {"/etc/passwd", "x"}])

      assert {:error, :archive_entry_unsafe} = Archive.read(zip, @commit)
    end

    test "a kept name that is not UTF-8" do
      assert {:error, :archive_entry_unsafe} =
               read([{"VERSIONS", @versions}, {<<"definitions/v11/", 0xFF, ".yml">>, "x"}])
    end
  end

  describe "read/2 caps" do
    test "5,000 entries read, and 5,001 refuse" do
      files = for n <- 1..4_997, do: {"scripts/#{n}.sh", "", method: 0}

      zip = DefinitionsZip.codeload(@commit, [{"VERSIONS", @versions} | files])
      assert {:ok, _set} = Archive.read(zip, @commit)

      zip = DefinitionsZip.codeload(@commit, [{"VERSIONS", @versions} | files ++ [{"x", ""}]])
      assert {:error, :archive_entry_limit} = Archive.read(zip, @commit)
    end

    test "a kept file of 524,288 bytes reads, and one of 524,289 refuses" do
      at_cap = :binary.copy("a", 524_288)

      assert {:ok, %{files: [%{bytes: ^at_cap}]}} =
               read([{"VERSIONS", @versions}, {"definitions/v11/a.yml", at_cap}])

      assert {:error, :file_too_large} =
               read([{"VERSIONS", @versions}, {"definitions/v11/a.yml", at_cap <> "a"}])

      assert {:error, :file_too_large} =
               read([
                 {"VERSIONS", @versions},
                 {"definitions/v11/a.yml", at_cap <> "a", method: 0}
               ])
    end
  end

  describe "read/2 refuses a corrupt archive" do
    test "a method other than STORED and DEFLATED, on a kept or a skipped entry" do
      assert {:error, :archive_corrupt} =
               read([{"VERSIONS", @versions}, {"definitions/v11/a.yml", "x", method: 12}])

      assert {:error, :archive_corrupt} =
               read([{"VERSIONS", @versions}, {"README.md", "x", method: 12}])
    end

    test "a ZIP64 sentinel or marker, on a skipped entry too" do
      for sentinel <- [uncomp_size: 0xFFFFFFFF, cd_comp_size: 0xFFFFFFFF, cd_offset: 0xFFFFFFFF] do
        assert {sentinel, {:error, :archive_corrupt}} ==
                 {sentinel, read([{"VERSIONS", @versions}, {"README.md", "x", [sentinel]}])}
      end

      assert {:error, :archive_corrupt} =
               read([{"VERSIONS", @versions}, {"README.md", "x", version_needed: 45}])

      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}], entry_count: 0xFFFF)
      assert {:error, :archive_corrupt} = Archive.read(zip, @commit)
    end

    test "a kept entry whose DEFLATE stream is cut short or invalid" do
      data = :crypto.strong_rand_bytes(4_000)
      cut = binary_part(DefinitionsZip.deflate(data), 0, 100)

      assert {:error, :archive_corrupt} =
               read([{"VERSIONS", @versions}, {"definitions/v11/a.yml", data, compressed: cut}])

      assert {:error, :archive_corrupt} =
               read([
                 {"VERSIONS", @versions},
                 {"definitions/v11/a.yml", "x", compressed: <<0xFF, 0xFF, 0xFF, 0xFF>>}
               ])
    end

    test "a kept entry whose DEFLATE stream holds every byte but never ends" do
      data = "id: a\n"
      unended = DefinitionsZip.deflate(data, :sync)

      assert {:error, :archive_corrupt} =
               read([
                 {"VERSIONS", @versions},
                 {"definitions/v11/a.yml", data, compressed: unended}
               ])

      ended = DefinitionsZip.deflate(data)

      assert {:ok, %{files: [%{bytes: ^data}]}} =
               read([{"VERSIONS", @versions}, {"definitions/v11/a.yml", data, compressed: ended}])
    end

    test "an end record that counts another number of entries on this disk" do
      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}], entries_this_disk: 2)

      assert {:error, :archive_corrupt} = Archive.read(zip, @commit)
    end

    test "a directory past the end of the zip, or one that ends early" do
      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}], cd_offset: 1_000_000)
      assert {:error, :archive_corrupt} = Archive.read(zip, @commit)

      zip = DefinitionsZip.build([{@root <> "VERSIONS", @versions}], entry_count: 2)
      assert {:error, :archive_corrupt} = Archive.read(zip, @commit)
    end

    test "a directory holding a header past the end record's count" do
      entries = [{@root <> "VERSIONS", @versions}, {@root <> "definitions/v11/a.yml", "x"}]

      assert {:ok, _set} = Archive.read(DefinitionsZip.build(entries), @commit)

      assert {:error, :archive_corrupt} =
               Archive.read(DefinitionsZip.build(entries, entry_count: 1), @commit)
    end
  end

  describe "read/2 reads VERSIONS" do
    test "MIN_VERSION and MAX_VERSION must be integers, present once each" do
      for versions <- [
            "MIN_VERSION=eleven\nMAX_VERSION=12\n",
            "MIN_VERSION=11\nMAX_VERSION=12.0\n",
            "MIN_VERSION=-11\nMAX_VERSION=12\n",
            "MIN_VERSION=\nMAX_VERSION=12\n",
            "MAX_VERSION=12\n",
            "MIN_VERSION=11\n",
            "MIN_VERSION=11\nMAX_VERSION=12\nMIN_VERSION=10\n",
            "MIN_VERSION=11\nMAX_VERSION=12\nNOT A PAIR\n",
            "MIN_VERSION=11\nMAX_VERSION=12\n=13\n",
            <<"MIN_VERSION=11\nMAX_VERSION=12\n", 0xFF, "=1\n">>
          ] do
        assert {versions, {:error, :versions_unreadable}} ==
                 {versions, read([{"VERSIONS", versions}])}
      end
    end
  end
end
