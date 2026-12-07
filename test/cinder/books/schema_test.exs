defmodule Cinder.Books.SchemaTest do
  use Cinder.DataCase, async: true

  alias Cinder.Books

  alias Cinder.Books.{Credit, Edition}

  test "edition upserts reject identifiers attached to another work" do
    original_work = work_fixture()
    other_work = work_fixture()
    original_work_id = original_work.id
    foreign_id = unique_id()

    edition =
      edition_fixture(original_work, %{
        title: "Original edition",
        identifier: identifier("openlibrary", "edition", foreign_id)
      })

    assert {:error, :identifier_subject_mismatch} =
             Books.upsert_edition(%{
               work_id: other_work.id,
               media_kind: :ebook,
               title: "Wrong work",
               identifier: identifier("openlibrary", "edition", foreign_id)
             })

    assert %{work_id: ^original_work_id, title: "Original edition"} = Repo.reload!(edition)
  end

  test "credits preserve provider role and order on works and editions" do
    author = author_fixture()
    work = work_fixture()
    edition = edition_fixture(work)

    assert {:ok, _credit} =
             Books.put_credit(work, %{author_id: author.id, role: "author", position: 0})

    assert {:ok, _credit} =
             Books.put_credit(work, %{author_id: author.id, role: "editor", position: 1})

    assert {:ok, _credit} =
             Books.put_credit(edition, %{author_id: author.id, role: "narrator", position: 2})

    loaded = Books.get_work(work.id)

    assert Enum.map(loaded.credits, &{&1.author.id, &1.role, &1.position}) == [
             {author.id, "author", 0},
             {author.id, "editor", 1}
           ]

    assert [%Edition{credits: [%Credit{author: ^author, role: "narrator", position: 2}]}] =
             loaded.editions
  end

  defp author_fixture do
    {:ok, author} =
      Books.upsert_author(%{
        name: "Author #{unique_id()}",
        identifier: identifier("openlibrary", "author", unique_id())
      })

    author
  end

  defp work_fixture(attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          title: "Work #{unique_id()}",
          identifier: identifier("openlibrary", "work", unique_id())
        },
        attrs
      )

    {:ok, work} = Books.upsert_work(attrs)
    work
  end

  defp edition_fixture(work, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          work_id: work.id,
          media_kind: :ebook,
          title: "Edition #{unique_id()}",
          identifier: identifier("openlibrary", "edition", unique_id())
        },
        attrs
      )

    {:ok, edition} = Books.upsert_edition(attrs)
    edition
  end

  defp identifier(provider, kind, foreign_id),
    do: %{provider: provider, kind: kind, foreign_id: foreign_id}

  defp unique_id, do: Integer.to_string(System.unique_integer([:positive]))
end
