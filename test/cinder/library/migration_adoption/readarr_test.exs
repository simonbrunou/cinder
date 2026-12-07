defmodule Cinder.Library.MigrationAdoption.ReadarrTest do
  @moduledoc """
  B6b: bounded, cached, preview-only e-book adoption classification.

  Every scenario is driven through the real production entrypoint,
  `Cinder.Library.MigrationAdoption.preview/1` — never `Readarr.plan/1` or `Readarr.summary/1`
  directly — so these tests prove the wiring in `MigrationAdoption.plan/4`/`preview_result/3` as
  well as the classification itself.

  Snapshots are hand-built `Cinder.Library.MigrationSource.snapshot()` maps rather than the
  committed `bookshelf-api-v1.json` fixture replayed through HTTP: B6a's own
  `MigrationSource.ReadarrTest` already proves the wire-to-snapshot normalization against that
  fixture byte-for-byte, so B6b starts one layer up, from the normalized shape it committed to.
  """
  use Cinder.DataCase, async: false

  import Ecto.Query
  import Mox

  alias Cinder.Books
  alias Cinder.Books.{Author, BookFile, BookTarget, Edition, Identifier, Work}
  alias Cinder.Books.Files, as: BookFiles
  alias Cinder.Books.{PrimaryMetadataMock, SecondaryMetadataMock}
  alias Cinder.Library.MigrationAdoption
  alias Cinder.Library.ReadarrMigrationSourceMock
  alias Cinder.Repo

  setup :verify_on_exit!

  setup do
    stub(PrimaryMetadataMock, :provider, fn -> :openlibrary end)
    stub(SecondaryMetadataMock, :provider, fn -> :hardcover end)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "cinder-readarr-adoption-test-#{System.unique_integer([:positive])}"
      )

    audiobooks_tmp =
      Path.join(
        System.tmp_dir!(),
        "cinder-readarr-adoption-test-audiobooks-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    File.mkdir_p!(audiobooks_tmp)

    saved = Application.get_env(:cinder, :books_library_path)
    saved_audiobooks = Application.get_env(:cinder, :audiobooks_library_path)
    Application.put_env(:cinder, :books_library_path, tmp)
    Application.put_env(:cinder, :audiobooks_library_path, audiobooks_tmp)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:cinder, :books_library_path, saved),
        else: Application.delete_env(:cinder, :books_library_path)

      if saved_audiobooks,
        do: Application.put_env(:cinder, :audiobooks_library_path, saved_audiobooks),
        else: Application.delete_env(:cinder, :audiobooks_library_path)
    end)

    %{tmp: tmp, audiobooks_tmp: audiobooks_tmp}
  end

  # ------------------------------------------------------------------ passes ---

  test "every metadata provider erroring is :blocked, unresolved_identity as providers_unavailable" do
    stub(PrimaryMetadataMock, :search, fn _query -> {:error, :timeout} end)
    stub(SecondaryMetadataMock, :search, fn _query -> {:error, :not_configured} end)

    stub_snapshot(
      snapshot(
        authors: [author(1, "Down Author")],
        works: [work(1, 1, "Down Book", "down-1")],
        files: [file(1, 1, "epub", "/down/1.epub")]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    c = candidate(preview, 1)
    assert c.status == :blocked
    assert c.reason == {:unresolved_identity, :providers_unavailable}
  end

  # ------------------------------------------------------------- classification ---

  test "a work whose only file is an unsupported format blocks the whole work as :unsupported_format" do
    seed_work("PDF Only", "pdf-1")

    # `pdf` resolves to neither `:ebook` nor `:audiobook` (B7e's `media_kind_for/1`) — genuinely
    # unsupported, unlike `m4b`/`mp3`, which are now recognized audiobook formats.
    pdf = file(1, 1, "pdf", "/pdf/1.pdf")

    stub_snapshot(
      snapshot(
        authors: [author(1, "PDF Author")],
        works: [work(1, 1, "PDF Only", "pdf-1")],
        files: [pdf]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    c = candidate(preview, 1)
    assert c.status == :blocked
    assert c.reason == :unsupported_format
    assert c.path == nil
    assert c.media_kind == nil
    assert Enum.map(c.unsupported_files, & &1.provider_id) == [1]
  end

  # ------------------------------------------------------- path/target conflicts ---

  test "a path outside every configured library root blocks :outside_library_root", %{tmp: tmp} do
    Application.put_env(:cinder, :books_library_path, Path.join(tmp, "elsewhere"))

    seed_work("Outside Book", "outside-1")

    stub_snapshot(
      snapshot(
        authors: [author(1, "Outside Author")],
        works: [work(1, 1, "Outside Book", "outside-1")],
        files: [file(1, 1, "epub", path(tmp, "not-in-root/outside.epub"))]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    c = candidate(preview, 1)
    assert c.status == :blocked
    assert c.reason == :outside_library_root
  end

  test "a path inside a configured non-books root (audiobooks) is still :outside_library_root, never silently :ready" do
    audiobooks_root =
      Path.join(
        System.tmp_dir!(),
        "cinder-readarr-adoption-test-audiobooks-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(audiobooks_root)

    saved_audiobooks = Application.get_env(:cinder, :audiobooks_library_path)
    Application.put_env(:cinder, :audiobooks_library_path, audiobooks_root)

    on_exit(fn ->
      if saved_audiobooks,
        do: Application.put_env(:cinder, :audiobooks_library_path, saved_audiobooks),
        else: Application.delete_env(:cinder, :audiobooks_library_path)
    end)

    seed_work("Wrong Root Book", "wrong-root-1")

    # Any-kind `Settings.library_root_for_path/1` would see this path sitting inside the
    # configured audiobooks root and call it "inside a library" — the exact symptom of a
    # misconfigured `readarr_local_path_prefix` this bucket exists to catch. The check must be
    # scoped to the `:ebook` kind specifically.
    stub_snapshot(
      snapshot(
        authors: [author(1, "Wrong Root Author")],
        works: [work(1, 1, "Wrong Root Book", "wrong-root-1")],
        files: [file(1, 1, "epub", path(audiobooks_root, "wrong-root.epub"))]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    c = candidate(preview, 1)
    assert c.status == :blocked
    assert c.reason == :outside_library_root
  end

  # ------------------------------------------------------------------ edition mapping ---

  test "an exact ISBN match against the resolved work's own identifiers sets edition_id, never a guess",
       %{tmp: tmp} do
    work = seed_work("Edition Book", "edition-1")

    {:ok, edition} =
      Repo.insert(
        Edition.changeset(%Edition{work_id: work.id}, %{media_kind: :ebook, title: "Edition Book"})
      )

    {:ok, _identifier} =
      Repo.insert(
        Identifier.changeset(%Identifier{edition_id: edition.id}, %{
          provider: "isbn",
          kind: "isbn",
          foreign_id: "9780000000019"
        })
      )

    stub_snapshot(
      snapshot(
        authors: [author(1, "Edition Author")],
        works: [work(1, 1, "Edition Book", "edition-1")],
        editions: [
          %{provider_id: 1, work_id: 1, isbn13: "978-0-00-000001-9", asin: nil, monitored: false}
        ],
        files: [file(1, 1, "epub", path(tmp, "edition/1.epub"))]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    c = candidate(preview, 1)
    assert c.status == :ready
    assert c.edition_id == edition.id
  end

  # ------------------------------------------------------------- deferred bibliography ---

  test "monitored fileless works never become candidates; deferred_bibliography_count is their exact count" do
    stub(PrimaryMetadataMock, :search, fn _query -> {:ok, []} end)
    stub(SecondaryMetadataMock, :search, fn _query -> {:ok, []} end)

    fileless = for i <- 1..3, do: work(100 + i, 1, "Fileless #{i}", "fileless-#{i}")
    unmonitored_fileless = work(200, 1, "Unmonitored Fileless", "unmonitored-fileless", false)
    bearing = work(1, 1, "Has File", "has-file-1")

    stub_snapshot(
      snapshot(
        authors: [author(1, "Deferred Author")],
        works: [bearing, unmonitored_fileless | fileless],
        files: [file(1, 1, "epub", "/deferred/1.epub")]
      )
    )

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    assert preview.deferred_bibliography_count == 3
    assert Enum.all?(fileless, &(candidate(preview, &1.provider_id) == nil))
    assert candidate(preview, 200) == nil
    assert candidate(preview, 1) != nil
  end

  # ------------------------------------------------------------------------ writes ---

  test "preview/1 for :readarr writes nothing to the books catalog", %{tmp: tmp} do
    owner = seed_work("Existing Owner", "zw-owner", "openlibrary")
    owner_target = owner |> seed_target() |> monitor_target()
    owner_file = seed_file(owner_target, path(tmp, "existing/owned.epub"))

    seed_work("Cached Ready", "zw-cached")

    stub(PrimaryMetadataMock, :search, fn _query -> {:ok, []} end)
    stub(SecondaryMetadataMock, :search, fn _query -> {:ok, []} end)

    stub_snapshot(
      snapshot(
        authors: [author(1, "ZW Author")],
        works: [
          work(1, 1, "Cached Ready", "zw-cached"),
          work(2, 1, "ZW Multi", "zw-multi"),
          work(3, 1, "ZW Unresolved", "zw-unresolved"),
          work(4, 1, "ZW Fileless", "zw-fileless")
        ],
        files: [
          file(1, 1, "epub", path(tmp, "zw/1.epub")),
          file(2, 2, "epub", path(tmp, "zw/2.epub")),
          file(3, 2, "azw3", path(tmp, "zw/2.azw3")),
          file(4, 3, "epub", owner_file.path)
        ]
      )
    )

    before = row_content()

    assert {:ok, preview} = MigrationAdoption.preview(:readarr)

    # Content-level, not just counts — a count-only comparison would miss an in-place UPDATE
    # that changes an existing row without changing any table's row count, exactly what an
    # accidental `Repo.update`/`update_all` in the classifier would produce.
    assert row_content() == before
    assert length(preview.candidates) == 3
  end

  # ================================================================= helpers ===

  @book_schemas [Work, Author, Edition, Identifier, BookTarget, BookFile]

  defp row_content do
    Map.new(@book_schemas, fn schema ->
      {schema, Repo.all(from r in schema, order_by: [asc: r.id])}
    end)
  end

  defp path(tmp, name), do: Path.join(tmp, name)

  defp author(id, name),
    do: %{
      provider_id: id,
      name: name,
      foreign_id: "author-#{id}",
      monitored: true,
      monitor_new_items: "all"
    }

  defp work(id, author_id, title, foreign_id, monitored \\ true),
    do: %{
      provider_id: id,
      author_id: author_id,
      title: title,
      foreign_id: foreign_id,
      monitored: monitored
    }

  defp file(id, work_id, format, path),
    do: %{provider_id: id, kind: :book, path: path, size: 4096, work_id: work_id, format: format}

  defp snapshot(opts) do
    %{
      movies: [],
      series: [],
      episodes: [],
      authors: Keyword.get(opts, :authors, []),
      works: Keyword.get(opts, :works, []),
      editions: Keyword.get(opts, :editions, []),
      files: Keyword.get(opts, :files, []),
      profiles: [],
      roots: []
    }
  end

  defp stub_snapshot(snap), do: stub(ReadarrMigrationSourceMock, :snapshot, fn -> {:ok, snap} end)

  defp candidate(preview, provider_id),
    do: Enum.find(preview.candidates, &(&1.kind == :book and &1.provider_id == provider_id))

  # --- catalog fixtures, through the real Books/Books.Files write choke-points ---

  defp seed_work(title, foreign_id, provider \\ "readarr") do
    {:ok, work} =
      Books.upsert_work(%{
        title: title,
        identifier: %{provider: provider, kind: "work", foreign_id: foreign_id}
      })

    work
  end

  defp seed_target(%Work{} = work, media_kind \\ :ebook) do
    {:ok, target} = Books.ensure_target(work, media_kind)
    target
  end

  defp monitor_target(%BookTarget{} = target) do
    {:ok, target} = Books.transition_target(target, %{status: :monitored}, expect: :unmonitored)
    target
  end

  defp seed_file(%BookTarget{} = target, path, format \\ :epub) do
    {:ok, file} = BookFiles.record_import(target, %{path: path, size: 4096, format: format})
    file
  end
end
