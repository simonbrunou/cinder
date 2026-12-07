defmodule Cinder.Books.BookFileTest do
  use Cinder.DataCase, async: true

  alias Cinder.Books
  alias Cinder.Catalog

  setup do
    id = unique_id()

    {:ok, ebook_profile} =
      Catalog.create_profile(%{name: "Ebooks #{id}", kind: :ebook, handling: :standard})

    {:ok, audiobook_profile} =
      Catalog.create_profile(%{name: "Audiobooks #{id}", kind: :audiobook, handling: :standard})

    {:ok, work} = Books.upsert_work(%{title: "Beloved #{id}", identifier: identifier(id)})

    {:ok, ebook_target} = Books.monitor_target(work, :ebook, ebook_profile)
    {:ok, audiobook_target} = Books.monitor_target(work, :audiobook, audiobook_profile)

    %{ebook_target: ebook_target, audiobook_target: audiobook_target, id: id}
  end

  test "an e-book file leaves every new audiobook field nil, unchanged behavior", %{
    ebook_target: target,
    id: id
  } do
    assert {:ok, file} =
             Books.Files.record_import(target, %{
               path: "/tmp/book-#{id}-c.epub",
               size: 4096,
               format: :epub
             })

    assert file.narrator == nil
    assert file.duration_seconds == nil
    assert file.track_number == nil
    assert file.disc_number == nil
    assert file.chapter_count == nil
  end

  defp identifier(id), do: %{provider: "openlibrary", kind: "work", foreign_id: id}
  defp unique_id, do: Integer.to_string(System.unique_integer([:positive]))
end
