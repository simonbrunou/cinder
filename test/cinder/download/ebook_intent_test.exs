defmodule Cinder.Download.EbookIntentTest do
  @moduledoc """
  The durable reservation for an e-book grab: the `:ebook` clause of `Download.grab_book_target/2`
  must be safe to call twice, must not let two targets adopt one remote download, and must refuse
  to submit for a target that is no longer eligible.

  These are the `:book_target` clauses of the shared intent machinery, so what is asserted here is
  that a book intent takes the book branch at every dispatch point rather than falling into the
  movie or episode one.
  """
  use Cinder.DataCase, async: false

  import Mox

  alias Cinder.Acquisition.EbookRelease
  alias Cinder.Books
  alias Cinder.Books.{BookGrab, BookTarget}
  alias Cinder.Catalog
  alias Cinder.Download
  alias Cinder.Download.Intent
  alias Cinder.Repo

  setup :set_mox_global
  setup :verify_on_exit!

  describe "grab_book_target/2" do
    test "re-grabbing the same release is idempotent, not a second download" do
      target = monitored_target()

      # `add` exactly once across BOTH calls is the assertion. The second call still reserves an
      # intent and asks the client whether that reservation has a job (it has not), then cleans
      # the reservation up — the durable-reservation protocol, same as the movie path — so
      # `find_by_operation_key` is stubbed rather than counted.
      stub(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)
      expect(Cinder.Download.ClientMock, :add, 1, fn _release, _opts -> {:ok, "remote-1"} end)

      assert {:ok, %BookGrab{id: id}} = Download.grab_book_target(target, release())
      assert {:error, :download_intent_busy} = Download.grab_book_target(target, release())

      assert [%BookGrab{id: ^id}] = Repo.all(BookGrab)
      assert Repo.all(Intent) == []
    end

    test "an unmonitored target is never submitted" do
      target = monitored_target()

      {:ok, target} =
        Books.transition_target(target, %{status: :unmonitored}, expect: :monitored)

      # No client expectations: an ineligible target must not reach the downloader at all.
      assert {:error, reason} = Download.grab_book_target(target, release())
      assert reason in [:stale_target, :stale_entry]

      assert Repo.all(BookGrab) == []
    end

    test "a held target is never submitted" do
      target = monitored_target()

      {:ok, target} =
        Books.transition_target(target, %{status: :held, hold_reason: "identity conflict"},
          expect: :monitored
        )

      assert {:error, _reason} = Download.grab_book_target(target, release())
      assert Repo.all(BookGrab) == []
    end

    test "two targets cannot adopt one remote download" do
      first = monitored_target()
      second = monitored_target()

      expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)
      expect(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "shared-remote"} end)

      assert {:ok, _grab} = Download.grab_book_target(first, release())

      # The second target's submission resolves to the SAME remote id — the client deduped it.
      # Adopting it would have two targets importing from one payload.
      #
      # No `remove` expectation, deliberately: the refusal must NOT touch the client. That remote
      # job is the first target's live download, and removing it (the client's `remove` deletes
      # files) would destroy a download this intent never owned. An unexpected `remove` call
      # raises here, which is the assertion.
      expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)
      expect(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:ok, "shared-remote"} end)

      assert {:error, :download_intent_busy} = Download.grab_book_target(second, release())

      # The first target keeps its grab, and the losing intent left nothing behind.
      assert [%BookGrab{book_target_id: owner, download_id: "shared-remote"}] = Repo.all(BookGrab)
      assert owner == first.id
      assert Repo.all(Intent) == []
    end

    test "an audiobook target is refused before any reservation" do
      target = monitored_target()
      {:ok, audiobook} = Books.ensure_target(Books.get_work(target.work_id), :audiobook)

      # No ClientMock expectation: reaching the downloader at all fails this test. Nothing below
      # `grab_book_target/2` is audiobook-aware — `EbookSources` accepts `.epub`/`.azw3`/`.mobi`
      # only — so an e-book release here would publish an EPUB into the audiobook root and report
      # the audiobook available.
      assert {:error, :unsupported_media_kind} = Download.grab_book_target(audiobook, release())

      assert Repo.all(Intent) == []
      assert Repo.all(BookGrab) == []
    end
  end

  describe "intent shape" do
    test "a release with no download URL is refused before any client call" do
      target = monitored_target()

      # No ClientMock expectation: reaching the client at all would fail this test. A book
      # release that survived scoring can still carry a nil URL (an indexer result missing its
      # link), and `reserve_intent/1`'s binary-URL guard is what stops it becoming a reservation.
      urlless = %EbookRelease{release() | download_url: nil}

      assert {:error, :unsupported_download_url} = Download.grab_book_target(target, urlless)
      assert Repo.all(Intent) == []
      assert Repo.all(BookGrab) == []
    end
  end

  defp release do
    %EbookRelease{
      title: "Le Guin - The Dispossessed (EPUB)",
      download_url: "magnet:?xt=urn:btih:abc",
      protocol: :torrent,
      formats: [:epub]
    }
  end

  defp monitored_target do
    id = Integer.to_string(System.unique_integer([:positive]))

    {:ok, profile} =
      Catalog.create_profile(%{
        name: "Ebooks #{id}",
        kind: :ebook,
        handling: :standard,
        library_path: "/tmp/cinder-books-#{id}"
      })

    {:ok, work} =
      Books.upsert_work(%{
        title: "The Dispossessed #{id}",
        identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
      })

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, :ebook, profile)
    target
  end
end
