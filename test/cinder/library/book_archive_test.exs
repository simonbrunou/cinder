defmodule Cinder.Library.BookArchiveTest do
  @moduledoc """
  Dispatch, containment, and the scratch-directory lifecycle around the Zip/Rar extractors —
  not the extractors' own adversarial-shape coverage, which lives in
  `Cinder.Library.BookArchive.{Zip,Rar}Test`.
  """
  use ExUnit.Case, async: false

  alias Cinder.Library.BookArchive

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    downloads = Path.join(tmp, "downloads")
    File.mkdir_p!(downloads)

    keys = [:filesystem, :path_policy, :import_roots, :explicit_import_roots]
    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    Application.put_env(:cinder, :filesystem, Cinder.Library.Filesystem.Disk)
    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :import_roots, [downloads])
    Application.put_env(:cinder, :explicit_import_roots, [downloads])

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    {:ok, downloads: downloads}
  end

  describe "extract_and_resolve/2" do
    test "a RAR extraction error removes the scratch directory, no partial extraction litter", %{
      downloads: downloads,
      tmp_dir: tmp
    } do
      original_path = System.get_env("PATH")
      fakebin = Path.join(tmp, "fakebin")
      File.mkdir_p!(fakebin)
      unrar_path = Path.join(fakebin, "unrar")

      File.write!(unrar_path, """
      #!/bin/sh
      case "$1" in
        lb) printf 'one.epub\\n'; exit 0 ;;
        x)
          dest="$7"
          printf 'partial bytes' > "${dest}one.epub"
          exit 1
          ;;
      esac
      """)

      File.chmod!(unrar_path, 0o755)
      System.put_env("PATH", fakebin <> ":" <> (original_path || ""))
      on_exit(fn -> if original_path, do: System.put_env("PATH", original_path) end)

      dir = Path.join(downloads, "release")
      File.mkdir_p!(dir)
      archive = Path.join(dir, "book.rar")
      File.write!(archive, "rar bytes")

      result =
        BookArchive.extract_and_resolve(archive, fn scratch_dir -> {:ok, scratch_dir, :epub} end)

      assert {:error, :archive_corrupt} = result
      refute File.exists?(Path.join(dir, ".cinder-extract"))
      assert File.exists?(archive)
    end

    test "an archive path outside every import root is refused before any extraction", %{
      tmp_dir: tmp
    } do
      outside = Path.join(tmp, "book.zip")
      :zip.create(String.to_charlist(outside), [{~c"book.epub", "epub bytes"}])

      result =
        BookArchive.extract_and_resolve(outside, fn _scratch_dir -> {:ok, "unreached", :epub} end)

      assert {:error, _reason} = result
    end

    # The direct regression test for the B7b defect: `finish/2` originally had clauses only for
    # `{:ok, _source, _format}` (3-tuple, `EbookSources`' own resolve_fun shape) and
    # `{:error, _reason}` — so `Cinder.Library.AudiobookSources`' resolve_fun, which returns
    # `{:ok, ordered_tracks}` (a 2-tuple), raised `FunctionClauseError` on every SUCCESSFUL
    # audiobook extraction, caught only by the poller's `isolate/2` rescue as an opaque logged
    # failure. `extract_and_resolve/3`'s own spec is generic (`result | {:error, term()} when
    # result: term()`), so `finish/2` must pass through ANY non-`:error`-tagged shape unchanged.
    test "a 2-tuple resolve_fun result (AudiobookSources' own shape) passes through unchanged",
         %{downloads: downloads} do
      dir = Path.join(downloads, "release")
      File.mkdir_p!(dir)
      archive = Path.join(dir, "book.zip")
      :zip.create(String.to_charlist(archive), [{~c"track.mp3", "mp3 bytes"}])

      result =
        BookArchive.extract_and_resolve(archive, fn scratch_dir ->
          {:ok, [%{path: Path.join(scratch_dir, "track.mp3"), format: :mp3}]}
        end)

      assert {:ok, [%{format: :mp3}]} = result
    end
  end
end
