defmodule CinderWeb.BookDetailLiveTest do
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Mox

  alias Cinder.AccountsFixtures
  alias Cinder.Acquisition.IndexerMock
  alias Cinder.Books
  alias Cinder.Books.{BookTarget, PrimaryMetadataMock}
  alias Cinder.Catalog
  alias Cinder.Repo

  setup :register_and_log_in_admin
  setup :set_mox_global
  setup :verify_on_exit!

  describe "gating" do
    test "a non-admin is redirected with a flash" do
      {target, _work} = ebook_target()
      conn = build_conn() |> log_in_user(AccountsFixtures.user_fixture())

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/books/#{target.work_id}")
    end
  end

  describe "mount param safety" do
    test "a nonexistent work id redirects to /requests", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/requests"}}} = live(conn, ~p"/books/999999999")
    end
  end

  describe "pipeline rendering" do
    test "a held audiobook target shows its hold reason, a Retry button, and no search panel", %{
      conn: conn
    } do
      {target, _work} = audiobook_target()
      {:ok, held} = Books.hold_target(target, "identity conflict")

      {:ok, lv, _html} = live(conn, ~p"/books/#{held.work_id}")

      assert has_element?(lv, "#book-target-state-audiobook", "Needs attention")
      assert has_element?(lv, "#book-target-hold-reason-audiobook", "identity conflict")

      refute has_element?(
               lv,
               "button[phx-value-target_id='#{target.id}']",
               "Search for a release"
             )

      assert has_element?(lv, "button[phx-value-target_id='#{target.id}']", "Retry")

      lv |> element("button[phx-value-target_id='#{target.id}']", "Retry") |> render_click()

      assert Books.get_target(target.id).status == :monitored
    end

    test "a held audiobook target with a blocklisted release shows Clear blocklist, and clicking
          it removes the button immediately",
         %{conn: conn} do
      {target, _work} = audiobook_target()
      {:ok, held} = Books.hold_target(target, :download_failed, "Bad Release", true)

      {:ok, lv, _html} = live(conn, ~p"/books/#{held.work_id}")

      assert has_element?(lv, "button[phx-value-target_id='#{target.id}']", "Clear blocklist")

      render_click(lv, "clear_blocklist", %{"target_id" => Integer.to_string(target.id)})

      refute has_element?(lv, "button[phx-value-target_id='#{target.id}']", "Clear blocklist")
      assert Books.blocked_release_titles(target.id) == []
    end

    test "a malformed target_id on the manual_search event is ignored, not a crash", %{
      conn: conn
    } do
      {target, _work} = ebook_target()

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      render_click(lv, "manual_search", %{"target_id" => "not-a-number"})

      refute has_element?(lv, "#ms-book-#{target.id}")
    end

    test "a non-string target_id on the manual_search event is ignored, not a crash", %{
      conn: conn
    } do
      {target, _work} = ebook_target()

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      render_click(lv, "manual_search", %{"target_id" => ["1"]})

      refute has_element?(lv, "#ms-book-#{target.id}")
    end
  end

  describe "manual search and grab" do
    test "a permanent submission failure holds the target and the flash shows the real reason",
         %{conn: conn} do
      {target, _work} = ebook_target(title: "The Dispossessed")

      stub_indexer([indexer_result("Ursula K. Le Guin - The Dispossessed (EPUB)")])

      expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _key -> :not_found end)
      expect(Cinder.Download.ClientMock, :add, fn _release, _opts -> {:error, :bad_torrent} end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      lv |> element("button[phx-value-target_id='#{target.id}']") |> render_click()
      render_async(lv)

      panel = "#ms-book-#{target.id}"
      lv |> element("#{panel} button[phx-value-index='0']", "Grab") |> render_click()

      # The panel forwards the grab to the parent as a message; rendering waits for it.
      html = render(lv)
      sentence = "This release&#39;s torrent file can&#39;t be read."
      held = Books.get_target(target.id)
      assert held.status == :held
      assert held.hold_reason == "bad_torrent"
      assert lv |> element("#flash-error") |> render() =~ sentence
      assert lv |> element("#book-target-hold-reason-ebook") |> render() =~ sentence
      refute html =~ "bad_torrent"
      assert has_element?(lv, "#book-target-state-ebook", "Needs attention")
      refute Books.Grabs.for_target(target.id)
    end

    test "a client hiccup (non-permanent error) leaves the target monitored with generic copy",
         %{conn: conn} do
      {target, _work} = ebook_target(title: "The Dispossessed")

      stub_indexer([indexer_result("Ursula K. Le Guin - The Dispossessed (EPUB)")])

      expect(Cinder.Download.ClientMock, :find_by_operation_key, fn _key ->
        {:error, :unreachable}
      end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      lv |> element("button[phx-value-target_id='#{target.id}']") |> render_click()
      render_async(lv)

      panel = "#ms-book-#{target.id}"
      lv |> element("#{panel} button[phx-value-index='0']", "Grab") |> render_click()

      assert render(lv) =~ "submit this release"
      assert has_element?(lv, "#book-target-state-ebook", "Approved")
    end

    # #495: changing the language while the panel stays open must restart the search under the
    # new preference, and a search that was already in flight under the OLD preference must
    # never land afterward — even when it completes later than the fresh, post-change search.
    # `search_ebook` is called once per `Books.candidates/2` invocation (the search's structured
    # query, run by `Acquisition.BookSearch`), so blocking the FIRST call and racing a language
    # change against it exercises the real `start_async`/`cancel_async` ref machinery, not just
    # `update/2`.
    test "changing the language mid-search restarts it, and a late pre-change result never lands",
         %{conn: conn} do
      {target, _work} = ebook_target(title: "The Dispossessed")
      test_pid = self()

      Mox.expect(IndexerMock, :search_ebook, fn _author, _title, _opts ->
        send(test_pid, {:old_search_started, self()})

        receive do
          :release -> :ok
        end

        {:ok, [indexer_result("Ursula K. Le Guin - The Dispossessed (Stale English) (EPUB)")]}
      end)

      Mox.expect(IndexerMock, :search_ebook, fn _author, _title, _opts ->
        {:ok, [indexer_result("Ursula K. Le Guin - The Dispossessed (French) (EPUB)")]}
      end)

      stub(IndexerMock, :search_ebook_query, fn _query, _opts -> {:ok, []} end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      lv |> element("button[phx-value-target_id='#{target.id}']") |> render_click()
      assert_receive {:old_search_started, old_task}

      {:ok, _target} = Books.set_target_language(target, "fr")

      panel = "#ms-book-#{target.id}"

      # Bounded wait for the fast, post-change search to land — not a race against the stale one,
      # which stays deliberately blocked until explicitly released below.
      assert Enum.reduce_while(1..50, false, fn _, _ ->
               if has_element?(lv, panel, "French") do
                 {:halt, true}
               else
                 Process.sleep(10)
                 {:cont, false}
               end
             end),
             "the post-change search never landed"

      refute has_element?(lv, panel, "Stale English")

      send(old_task, :release)
      Process.sleep(200)

      refute has_element?(lv, panel, "Stale English")
      assert has_element?(lv, panel, "French")
    end
  end

  describe "language preference" do
    test "an unrecognized language code is refused, not persisted verbatim", %{conn: conn} do
      {target, _work} = ebook_target()

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")

      render_change(lv, "set_language", %{
        "target_id" => to_string(target.id),
        "language" => "totally-not-a-real-language"
      })

      assert Books.get_target(target.id).preferred_language == nil
    end
  end

  describe "author monitoring policy" do
    test "the select reflects the stored policy, and reverting to Selected works applies
          immediately with no preview",
         %{conn: conn} do
      {target, work} = ebook_target()
      %{author: author} = hd(work.credits)
      profile = Catalog.get_profile(target.profile_id)

      {:ok, _policy} = Books.set_author_policy(author, :future, profile)

      {:ok, lv, _html} = live(conn, ~p"/books/#{work.id}")

      assert has_element?(
               lv,
               ~s(#author-policy-form-#{author.id} option[value="future"][selected])
             )

      # No `bibliography`/`get_work` stub is registered — a preview here would raise
      # `Mox.UnexpectedCallError` rather than silently succeeding.
      lv
      |> form("#author-policy-form-#{author.id}", %{"policy" => "specific"})
      |> render_change()

      assert Books.author_policy(author.id) == :specific
      refute has_element?(lv, "#author-policy-#{author.id}", "Confirm")
    end

    test "choosing All works previews the eligible count, and Confirm arms exactly that
          candidate",
         %{conn: conn} do
      {_target, work} = ebook_target()
      %{author: author} = hd(work.credits)

      stub(PrimaryMetadataMock, :provider, fn -> :openlibrary end)

      expect(PrimaryMetadataMock, :bibliography, fn _foreign_id ->
        {:ok, [candidate("OLNEWBOOKW")]}
      end)

      expect(PrimaryMetadataMock, :get_work, fn "OLNEWBOOKW" ->
        {:ok, provider_work("OLNEWBOOKW")}
      end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{work.id}")

      lv
      |> form("#author-policy-form-#{author.id}", %{"policy" => "all"})
      |> render_change()

      render_async(lv)

      assert has_element?(
               lv,
               "#author-policy-#{author.id}",
               "1 new eBook would be monitored"
             )

      before_count = Repo.aggregate(BookTarget, :count)

      lv
      |> element("#author-policy-#{author.id} button", "Confirm")
      |> render_click()

      assert Repo.aggregate(BookTarget, :count) == before_count + 1
      assert Books.author_policy(author.id) == :all
      assert render(lv) =~ "1 eBook is now monitored"
      refute has_element?(lv, "#author-policy-#{author.id}", "Confirm")

      # Confirming already recorded the policy — the "Preview again" escape hatch
      # (`remaining_note/1`'s own promise) is now available without toggling back to Selected.
      assert has_element?(lv, "#author-policy-#{author.id}", "Preview again")

      expect(PrimaryMetadataMock, :bibliography, fn _foreign_id ->
        {:ok, [candidate("OLNEXTW")]}
      end)

      expect(PrimaryMetadataMock, :get_work, fn "OLNEXTW" -> {:ok, provider_work("OLNEXTW")} end)

      lv
      |> element("#author-policy-#{author.id} button", "Preview again")
      |> render_click()

      render_async(lv)
      assert has_element?(lv, "#author-policy-#{author.id}", "1 new eBook would be monitored")
    end

    test "a candidate independently monitored before Confirm is reported as short of the
          preview",
         %{conn: conn} do
      {_target, work} = ebook_target()
      %{author: author} = hd(work.credits)

      stub(PrimaryMetadataMock, :provider, fn -> :openlibrary end)

      expect(PrimaryMetadataMock, :bibliography, fn _foreign_id ->
        {:ok, [candidate("OLRACEW")]}
      end)

      expect(PrimaryMetadataMock, :get_work, fn "OLRACEW" -> {:ok, provider_work("OLRACEW")} end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{work.id}")

      lv
      |> form("#author-policy-form-#{author.id}", %{"policy" => "all"})
      |> render_change()

      render_async(lv)

      # The race, before Confirm is ever clicked: something else monitors the same candidate
      # under a different profile.
      {:ok, race_profile} =
        Catalog.create_profile(%{name: "Raced eBooks", kind: :ebook, handling: :standard})

      {:ok, raced_work} =
        Books.import_resolution(%{provider: :openlibrary, work: provider_work("OLRACEW")})

      {:ok, raced_target} = Books.monitor_target(raced_work, :ebook, race_profile)

      lv
      |> element("#author-policy-#{author.id} button", "Confirm")
      |> render_click()

      assert render(lv) =~ "0 of 1 previewed works are now monitored"
      assert Repo.get!(BookTarget, raced_target.id).profile_id == race_profile.id
    end

    test "an ambiguous candidate is never offered as eligible", %{conn: conn} do
      {_target, work} = ebook_target()
      %{author: author} = hd(work.credits)

      stub(PrimaryMetadataMock, :provider, fn -> :openlibrary end)

      expect(PrimaryMetadataMock, :bibliography, fn _foreign_id ->
        {:ok, [candidate("OLBADW")]}
      end)

      expect(PrimaryMetadataMock, :get_work, fn "OLBADW" -> {:error, :timeout} end)

      {:ok, lv, _html} = live(conn, ~p"/books/#{work.id}")

      lv
      |> form("#author-policy-form-#{author.id}", %{"policy" => "all"})
      |> render_change()

      render_async(lv)

      assert has_element?(lv, "#author-policy-#{author.id}", "Nothing new to monitor")
      assert has_element?(lv, "#author-policy-#{author.id}", "could not be identified")

      # Confirming at 0 eligible still records the policy but creates nothing — the ambiguous
      # candidate is never monitored, by construction, since it never entered `eligible`.
      before_count = Repo.aggregate(BookTarget, :count)

      lv
      |> element("#author-policy-#{author.id} button", "Confirm")
      |> render_click()

      assert Repo.aggregate(BookTarget, :count) == before_count
      assert Books.author_policy(author.id) == :all
    end

    test "a cross-work author_id or a forged policy value is ignored", %{conn: conn} do
      {_target, work} = ebook_target()
      {_other_target, other_work} = ebook_target()
      %{author: other_author} = hd(other_work.credits)

      {:ok, lv, _html} = live(conn, ~p"/books/#{work.id}")

      render_change(lv, "set_author_policy", %{
        "author_id" => to_string(other_author.id),
        "policy" => "all"
      })

      assert Books.author_policy(other_author.id) == :specific

      %{author: author} = hd(work.credits)

      render_change(lv, "set_author_policy", %{
        "author_id" => to_string(author.id),
        "policy" => "not-a-real-policy"
      })

      assert Books.author_policy(author.id) == :specific
    end
  end

  describe "live updates" do
    test "an open page shows a client pause, then drops it when the pause ends", %{conn: conn} do
      {target, _work} = ebook_target()
      {:ok, grab} = Books.Grabs.create(target.id, "remote-1", :torrent, "Some Release")

      {:ok, lv, _html} = live(conn, ~p"/books/#{target.work_id}")
      refute has_element?(lv, "#book-target-ebook", "Paused by download client")

      {:ok, paused} = Books.Grabs.track(grab, %{client_paused: true})
      assert has_element?(lv, "#book-target-ebook", "Paused by download client")

      {:ok, _} = Books.Grabs.track(paused, %{client_paused: false})
      refute has_element?(lv, "#book-target-ebook", "Paused by download client")
      assert has_element?(lv, "#book-target-ebook", "Downloading")
    end
  end

  defp stub_indexer(releases) do
    stub(IndexerMock, :search_ebook, fn _author, _title, _opts -> {:ok, releases} end)
    stub(IndexerMock, :search_ebook_query, fn _query, _opts -> {:ok, []} end)
  end

  defp indexer_result(title, attrs \\ %{}) do
    Map.merge(
      %{
        title: title,
        size: 2_000_000,
        download_url: "http://indexer.test/#{:erlang.phash2(title)}",
        protocol: :torrent,
        query_origins: [:free_text]
      },
      attrs
    )
  end

  defp ebook_target(opts \\ []) do
    id = unique_id()

    {:ok, profile} =
      Catalog.create_profile(%{name: "Ebooks #{id}", kind: :ebook, handling: :standard})

    {:ok, work} =
      Books.upsert_work(%{
        title: Keyword.get(opts, :title, "The Dispossessed #{id}"),
        identifier: identifier(id)
      })

    {:ok, author} =
      Books.upsert_author(%{
        name: "Ursula K. Le Guin",
        identifier: %{provider: "openlibrary", kind: "author", foreign_id: "a#{id}"}
      })

    {:ok, _credit} = Books.put_credit(work, %{author_id: author.id, role: "author", position: 0})

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, :ebook, profile)

    {target, Books.get_work(work.id)}
  end

  defp audiobook_target(opts \\ []) do
    id = unique_id()

    {:ok, profile} =
      Catalog.create_profile(%{name: "Audiobooks #{id}", kind: :audiobook, handling: :standard})

    {:ok, work} =
      Books.upsert_work(%{
        title: Keyword.get(opts, :title, "The Dispossessed #{id}"),
        identifier: identifier(id)
      })

    {:ok, author} =
      Books.upsert_author(%{
        name: "Ursula K. Le Guin",
        identifier: %{provider: "openlibrary", kind: "author", foreign_id: "a#{id}"}
      })

    {:ok, _credit} = Books.put_credit(work, %{author_id: author.id, role: "author", position: 0})

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, :audiobook, profile)

    {target, Books.get_work(work.id)}
  end

  defp identifier(id),
    do: %{provider: "openlibrary", kind: "work", foreign_id: id}

  defp candidate(foreign_id) do
    %{
      provider: :openlibrary,
      foreign_id: foreign_id,
      title: "New Book #{foreign_id}",
      contributors: [%{foreign_id: "a", name: "Author", role: "author"}],
      contributors_incomplete: false,
      first_published_year: nil,
      edition_count: 1
    }
  end

  defp provider_work(foreign_id) do
    %{
      provider: :openlibrary,
      foreign_id: foreign_id,
      title: "New Book #{foreign_id}",
      first_published_on: ~D[2000-01-01],
      overview: nil,
      contributors: [%{foreign_id: "a", name: "Author", role: "author"}],
      contributors_incomplete: false,
      editions: [
        %{
          foreign_id: foreign_id <> "-ED",
          media_kind: :ebook,
          title: "New Book #{foreign_id}",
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

  defp unique_id, do: Integer.to_string(System.unique_integer([:positive]))
end
