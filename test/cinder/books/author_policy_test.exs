defmodule Cinder.Books.AuthorPolicyTest do
  @moduledoc """
  `Cinder.Books.set_author_policy/3`, `preview_author_policy/2`, and `apply_author_policy/4` —
  B5b's choke-points. Mox calls happen in this test's own process (no poller involved), so plain
  private mode is enough; `Cinder.Books.BibliographyRefresherTest` covers the unattended sweep.
  """
  use Cinder.DataCase, async: true

  import Mox

  alias Cinder.Books
  alias Cinder.Books.{BookTarget, Identifier, PrimaryMetadataMock, Work}
  alias Cinder.Catalog

  setup :verify_on_exit!

  setup do
    stub(PrimaryMetadataMock, :provider, fn -> :openlibrary end)
    :ok
  end

  setup do
    {:ok, profile} =
      Catalog.create_profile(%{name: "Author Policy eBooks", kind: :ebook, handling: :standard})

    %{profile: profile, author: author_fixture()}
  end

  describe "preview_author_policy/2" do
    test "an author with no provider identity refuses rather than guessing", %{author: author} do
      Repo.delete_all(from i in Identifier, where: i.author_id == ^author.id)

      assert {:error, :no_provider_identity} = Books.preview_author_policy(author, :all)
    end

    test "the cheap local filter runs before the cap: already-monitored candidates never reach
          Identity.resolve, so the capped window is genuinely new work",
         %{author: author, profile: profile} do
      monitored_candidates =
        for n <- 1..55 do
          fid = "OLMON#{n}W"
          work = imported_work(fid)
          {:ok, _target} = Books.monitor_target(work, :ebook, profile)
          candidate(fid)
        end

      new_candidates = for n <- 1..5, do: candidate("OLNEWCAP#{n}W")

      expect(PrimaryMetadataMock, :bibliography, fn "A1" ->
        {:ok, monitored_candidates ++ new_candidates}
      end)

      # Exactly 5 calls. A cap-before-filter implementation would take the first 50 raw
      # candidates — all 55 already-monitored ones sort before the 5 new ones — filter every one
      # of them out as already-monitored, and never resolve anything: 0 calls, failing this
      # expectation's count rather than the assertions below.
      expect(PrimaryMetadataMock, :get_work, 5, fn fid -> {:ok, provider_work(fid)} end)

      assert {:ok, %{eligible: eligible, ambiguous_count: 0, remaining: 0}} =
               Books.preview_author_policy(author, :all)

      assert length(eligible) == 5

      assert eligible |> Enum.map(& &1.work.foreign_id) |> Enum.sort() ==
               Enum.map(new_candidates, & &1.foreign_id) |> Enum.sort()
    end

    # #511: a candidate with a known-past first_published_year must never occupy a cap slot
    # under :future — otherwise a long run of leading, already-published works starves the
    # policy from ever reaching an upcoming one behind them, on every repeated pass.
    test ":future deprioritizes a known-past-year prefix (never discards it), reaching an
          upcoming work behind it within the same bounded, cap-respecting pass",
         %{author: author} do
      past_candidates =
        for n <- 1..50, do: candidate("OLPASTCAP#{n}W", first_published_year: 2010)

      future_candidate = candidate("OLFUTURECAP1W", first_published_year: nil)

      # Three separate, independent preview passes over the SAME 51-candidate bibliography must
      # all reach the future work — deterministic every time, since the reorder is a pure
      # function of the candidate list, not persisted cursor state.
      expect(PrimaryMetadataMock, :bibliography, 3, fn "A1" ->
        {:ok, past_candidates ++ [future_candidate]}
      end)

      # Every candidate the capped window actually reaches is genuinely resolved — nothing is
      # discarded on the bibliography summary's own first_published_year alone (a stale or
      # disagreeing summary must not permanently hide a work whose network-resolved date turns
      # out to be in the future). With 51 total candidates and a cap of 50, exactly one of the
      # 50 known-past ones is left for a later pass (`remaining: 1`); the other 49 are still
      # resolved and correctly rejected here, alongside the future one.
      stub(PrimaryMetadataMock, :get_work, fn
        "OLFUTURECAP1W" ->
          {:ok, provider_work("OLFUTURECAP1W", first_published_on: nil)}

        "OLPASTCAP" <> _rest = fid ->
          {:ok, provider_work(fid, first_published_on: ~D[2010-01-01])}
      end)

      for _pass <- 1..3 do
        assert {:ok, %{eligible: eligible, remaining: 1}} =
                 Books.preview_author_policy(author, :future)

        assert Enum.map(eligible, & &1.work.foreign_id) == ["OLFUTURECAP1W"]
      end
    end
  end

  describe "apply_author_policy/4" do
    test "an empty eligible list monitors nothing but still records the policy", %{
      author: author,
      profile: profile
    } do
      assert {:ok, 0} = Books.apply_author_policy(author, :all, profile, [])
      assert Repo.aggregate(BookTarget, :count) == 0
      assert Books.author_policy(author.id) == :all
    end
  end

  describe "apply_bibliography_refresh/4 (#512)" do
    # Codex review on PR #563: the original single up-front check still let a candidate queued
    # AFTER a mid-batch change slip through under the superseded policy. This proves the
    # TIGHTENED per-candidate revalidation actually closes that: the policy is revoked from
    # inside the very first candidate's own write (via a `:telemetry` hook on its `book_works`
    # insert, the same idiom `Cinder.Requests.BookRequestTest` uses for a TOCTOU race), strictly
    # between the two candidates' own writes within ONE call.
    test "a policy revoked BETWEEN two candidates' own writes within one batch stops the second, not just a future batch",
         %{author: author, profile: profile} do
      {:ok, _policy} = Books.set_author_policy(author, :all, profile)

      resolution1 = %{provider: :openlibrary, work: provider_work("OLMIDBATCH1W")}
      resolution2 = %{provider: :openlibrary, work: provider_work("OLMIDBATCH2W")}

      handler = "revoke-mid-batch-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:cinder, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:source] == "book_works" do
            :telemetry.detach(handler)
            {:ok, nil} = Books.set_author_policy(author, :specific, nil)
            send(test_pid, :revoked)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, 1} =
               Books.apply_bibliography_refresh(author, :all, profile, [resolution1, resolution2])

      assert_received :revoked
      assert Repo.aggregate(BookTarget, :count) == 1
      assert Books.author_policy(author.id) == :specific
    end

    # Codex review on PR #563: a single up-front check-then-write is still two separate
    # operations — closing the race means the check and this candidate's ENTIRE write (work
    # import + target arm) succeed or fail together in ONE transaction, not merely "checked
    # fresh immediately before" two independently-committing writes. Force arm_new_policy_target/2
    # to fail on its own terms (a non-:ebook profile — never reaches a target write at all) and
    # prove the work import from THIS SAME candidate's first step is rolled back with it: before
    # this fix, import_resolution/1 committed the work in its own separate transaction
    # regardless of what the arm step did next.
    test "a candidate whose target arm fails rolls back its own work import too (atomic, not two writes)",
         %{author: author} do
      {:ok, audiobook_profile} =
        Catalog.create_profile(%{name: "Audiobooks 563", kind: :audiobook, handling: :standard})

      {:ok, _policy} = Books.set_author_policy(author, :all, audiobook_profile)

      resolution = %{provider: :openlibrary, work: provider_work("OLATOMIC1W")}

      assert {:ok, 0} =
               Books.apply_bibliography_refresh(author, :all, audiobook_profile, [resolution])

      # Never-before-imported work: if the import and the arm were still two separate writes,
      # this row would exist despite arm_new_policy_target/2 refusing an audiobook profile.
      assert Repo.aggregate(Work, :count) == 0
      assert Repo.aggregate(BookTarget, :count) == 0
      assert Books.author_policy(author.id) == :all
    end
  end

  defp author_fixture do
    {:ok, author} =
      Books.upsert_author(%{
        name: "Prolific Author",
        identifier: %{provider: "openlibrary", kind: "author", foreign_id: "A1"}
      })

    author
  end

  defp imported_work(foreign_id) do
    {:ok, work} =
      Books.import_resolution(%{provider: :openlibrary, work: provider_work(foreign_id)})

    work
  end

  defp candidate(foreign_id, overrides \\ []) do
    overrides = Map.new(overrides)

    %{
      provider: :openlibrary,
      foreign_id: foreign_id,
      title: Map.get(overrides, :title, "Work #{foreign_id}"),
      contributors: [%{foreign_id: "A1", name: "Prolific Author", role: "author"}],
      contributors_incomplete: false,
      first_published_year: Map.get(overrides, :first_published_year),
      edition_count: 1
    }
  end

  defp provider_work(foreign_id, overrides \\ []) do
    overrides = Map.new(overrides)

    %{
      provider: :openlibrary,
      foreign_id: foreign_id,
      title: Map.get(overrides, :title, "Work #{foreign_id}"),
      first_published_on: Map.get(overrides, :first_published_on, ~D[2000-01-01]),
      overview: nil,
      contributors: [%{foreign_id: "A1", name: "Prolific Author", role: "author"}],
      contributors_incomplete: false,
      editions: [
        %{
          foreign_id: foreign_id <> "-ED",
          media_kind: :ebook,
          title: "Work #{foreign_id}",
          language: "eng",
          format: nil,
          publisher: nil,
          release_date: nil,
          abridged: nil,
          isbn13: nil,
          asin: nil
        }
      ],
      series: []
    }
  end
end
