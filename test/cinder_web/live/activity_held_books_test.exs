defmodule CinderWeb.ActivityHeldBooksTest do
  # #773: a held book target needs attention, so /activity lists it with the Retry and Clear
  # blocklist actions its classification offers, and the Activity nav badge counts it.
  use CinderWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Cinder.BooksFixtures

  alias Cinder.Books
  alias Cinder.Books.BookTarget
  alias Cinder.Repo

  setup :register_and_log_in_admin

  # Moves a target's status in the database without a broadcast, so the open view keeps the
  # snapshot it rendered: the next click acts on a target that has moved on. Only a held target
  # carries a hold reason (`book_targets_hold_reason_valid`).
  defp move_silently(%BookTarget{id: id}, status) do
    {1, _} =
      Repo.update_all(from(t in BookTarget, where: t.id == ^id),
        set: [status: status, hold_reason: nil]
      )

    Repo.get!(BookTarget, id)
  end

  describe "Retry" do
    test "returns the target to monitored through Books.retry_target/1 and drops its row", %{
      conn: conn
    } do
      held = book_target_in(:held, :ebook)
      {:ok, view, _html} = live(conn, ~p"/activity")

      view |> element("#retry-book-#{held.id}") |> render_click()

      assert Repo.get!(BookTarget, held.id).status == :monitored
      refute has_element?(view, "#held-book-#{held.id}")
      # Retry keeps the failed release blocked, as on /books/:id.
      assert Books.blocked_release_titles(held.id) == ["Dead Release"]
    end

    test "refuses a target that is no longer held and leaves it unchanged", %{conn: conn} do
      held = book_target_in(:held, :audiobook)
      {:ok, view, _html} = live(conn, ~p"/activity")
      moved = move_silently(held, :available)

      view |> element("#retry-book-#{held.id}") |> render_click()

      assert has_element?(view, "#flash-error", "Couldn't retry this target. Try again.")
      assert Repo.get!(BookTarget, held.id) == moved
      refute has_element?(view, "#held-book-#{held.id}")
    end
  end

  describe "Clear blocklist" do
    test "clears the blocked releases through Books.clear_blocklist/1 and keeps the target held",
         %{conn: conn} do
      held = book_target_in(:held, :audiobook)
      {:ok, view, _html} = live(conn, ~p"/activity")

      view |> element("#clear-book-blocklist-#{held.id}") |> render_click()

      assert Books.blocked_release_titles(held.id) == []
      assert Repo.get!(BookTarget, held.id).status == :held
      refute has_element?(view, "#clear-book-blocklist-#{held.id}")
      assert has_element?(view, "#retry-book-#{held.id}")
    end

    test "refuses a target that is no longer held and keeps its blocklist", %{conn: conn} do
      held = book_target_in(:held, :ebook)
      {:ok, view, _html} = live(conn, ~p"/activity")
      moved = move_silently(held, :monitored)

      view |> element("#clear-book-blocklist-#{held.id}") |> render_click()

      assert has_element?(
               view,
               "#flash-error",
               "This target is no longer held, so its blocklist stays."
             )

      assert Books.blocked_release_titles(held.id) == ["Dead Release"]
      assert Repo.get!(BookTarget, held.id) == moved
      refute has_element?(view, "#held-book-#{held.id}")
    end
  end

  describe "live updates" do
    test "the Activity nav badge counts a held target and drops it once retried", %{conn: conn} do
      target = monitored_book_target(:audiobook)
      {:ok, view, _html} = live(conn, ~p"/calendar")
      refute has_element?(view, ~s(a[href="/activity"] .badge))

      {:ok, held} = Books.hold_target(target, "identity conflict")
      assert has_element?(view, ~s(a[href="/activity"] .badge[aria-label="1 need attention"]))

      {:ok, _retried} = Books.retry_target(held)
      refute has_element?(view, ~s(a[href="/activity"] .badge))
    end
  end
end
