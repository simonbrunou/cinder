defmodule CinderWeb.ActivityBeaconLiveTest do
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Cinder.BooksFixtures
  import Cinder.CatalogFixtures

  alias Cinder.Accounts
  alias Cinder.Books
  alias Cinder.Catalog
  alias Cinder.Catalog.Events

  setup :register_and_log_in_admin

  # The beacon is rendered standalone (via root.html.heex in the real app), outside every
  # router live_session, so mount it in isolation but with the same session shape UserAuth's
  # on_mount hooks read: a real "user_token" for a current, active admin. A fresh, unlogged-in
  # conn is required — `live_isolated/3` MERGES its `session:` opt on top of whatever the given
  # conn's own Plug session already carries, so reusing a conn that `register_and_log_in_admin`
  # already logged in would let the ambient admin token leak through any `session:` override.
  defp mount_beacon(user, extra_session \\ %{}) do
    token = Accounts.generate_user_session_token(user)

    live_isolated(Phoenix.ConnTest.build_conn(), CinderWeb.ActivityBeaconLive,
      session: Map.put(extra_session, "user_token", token)
    )
  end

  test "hides the pill when nothing is in flight", %{user: admin} do
    {:ok, _view, html} = mount_beacon(admin)

    refute html =~ "active"
    refute html =~ "need attention"
  end

  test "toasts and drops the active count when a movie goes available", %{user: admin} do
    {:ok, movie} = Catalog.add_movie(%{tmdb_id: 2, title: "Arrival"})

    {:ok, view, _html} = mount_beacon(admin)
    assert render(view) =~ "1 active"

    Events.movie_updated(%{movie | status: :available})

    html = render(view)
    assert html =~ "is now available"
    refute html =~ "1 active"
  end

  test "toasts and counts attention when a movie parks", %{user: admin} do
    {:ok, movie} = Catalog.add_movie(%{tmdb_id: 3, title: "Solaris"})

    {:ok, view, _html} = mount_beacon(admin)

    Events.movie_updated(%{movie | status: :no_match})

    html = render(view)
    assert html =~ "needs attention"
    assert html =~ "1 need attention"
  end

  test "toasts once and counts attention when a series enters an anime hold", %{user: admin} do
    series = series_fixture(%{title: "Re:Zero"})
    {:ok, view, _html} = mount_beacon(admin)

    {:ok, held} = Catalog.set_anime_hold(series, "original_language_required")

    assert has_element?(view, "#activity-beacon-toasts .alert", "“Re:Zero” needs attention.")
    assert has_element?(view, ~s(a[aria-label="Pipeline: 1 need attention"]))

    # A new reason keeps it in attention: no second toast. Lifting the hold drops the count.
    {:ok, held} = Catalog.set_anime_hold(held, "subtitle_language_required")

    assert view
           |> element("#activity-beacon-toasts")
           |> render()
           |> String.split("Re:Zero")
           |> length() == 2

    {:ok, _cleared} = Catalog.set_anime_hold(held, nil)
    refute has_element?(view, ~s(a[aria-label*="need attention"]))
  end

  test "toasts once when a book target is held, and drops the count once it is retried", %{
    user: admin
  } do
    work = book_work_fixture(title: "The Lathe of Heaven")
    target = monitored_book_target(:audiobook, work)
    _already_held = book_target_in(:held, :ebook)

    {:ok, view, _html} = mount_beacon(admin)
    assert has_element?(view, ~s(a[aria-label="Pipeline: 1 need attention"]))
    # A target already held at mount does not toast.
    refute has_element?(view, "#activity-beacon-toasts .alert")

    {:ok, held} = Books.hold_target(target, "identity conflict")

    assert has_element?(
             view,
             "#activity-beacon-toasts .alert",
             "“The Lathe of Heaven” needs attention."
           )

    assert has_element?(view, ~s(a[aria-label="Pipeline: 2 need attention"]))

    # A later broadcast for the still-held target (a language change) does not toast again.
    {:ok, held} = Books.set_target_language(held, nil)

    assert view
           |> element("#activity-beacon-toasts")
           |> render()
           |> String.split("Lathe")
           |> length() == 2

    {:ok, _retried} = Books.retry_target(held)
    assert has_element?(view, ~s(a[aria-label="Pipeline: 1 need attention"]))
  end

  test "an unauthenticated session cannot mount the beacon" do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} =
             live_isolated(Phoenix.ConnTest.build_conn(), CinderWeb.ActivityBeaconLive,
               session: %{}
             )
  end

  test "a non-admin session cannot mount the beacon" do
    member = Cinder.AccountsFixtures.user_fixture()
    token = Accounts.generate_user_session_token(member)

    assert {:error, {:redirect, %{to: "/"}}} =
             live_isolated(Phoenix.ConnTest.build_conn(), CinderWeb.ActivityBeaconLive,
               session: %{"user_token" => token}
             )
  end

  test "replaying a beacon token after the admin session is revoked cannot mount", %{
    user: admin
  } do
    token = Accounts.generate_user_session_token(admin)
    Accounts.delete_user_session_token(token)

    assert {:error, {:redirect, %{to: "/users/log-in"}}} =
             live_isolated(Phoenix.ConnTest.build_conn(), CinderWeb.ActivityBeaconLive,
               session: %{"user_token" => token}
             )
  end

  test "replaying a beacon token after the admin is demoted cannot mount", %{user: admin} do
    token = Accounts.generate_user_session_token(admin)

    # Simulate a still-valid session token surviving a role change (defense in depth for the
    # on_mount :require_admin re-check, independent of update_user_role/3's own token wipe).
    admin |> Ecto.Changeset.change(role: :user) |> Cinder.Repo.update!()

    assert {:error, {:redirect, %{to: "/"}}} =
             live_isolated(Phoenix.ConnTest.build_conn(), CinderWeb.ActivityBeaconLive,
               session: %{"user_token" => token}
             )
  end
end
