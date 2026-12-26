defmodule Cinder.RequestsTest do
  use Cinder.DataCase, async: false
  import Mox
  alias Cinder.Accounts.IpRateLimiter
  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, MovieLifecycle}
  alias Cinder.Catalog.TitleAlias
  alias Cinder.Requests
  alias Ecto.Adapters.SQL.Sandbox
  import Cinder.AccountsFixtures
  import Cinder.CatalogFixtures, only: [seed_movie_state: 2]

  @attrs %{
    target_type: "movie",
    target_id: 603,
    title: "The Matrix",
    year: 1999,
    poster_path: "/p.jpg"
  }

  setup do
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      {:ok,
       %{
         tmdb_id: id,
         imdb_id: nil,
         title: "Movie #{id}",
         year: 1999,
         poster_path: "/p.jpg",
         original_language: "ja"
       }}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _id -> {:ok, []} end)
    :ok
  end

  test "a non-admin request is pending and creates NO movie (the gate)" do
    user = user_fixture()
    assert {:ok, req} = Requests.create_request(user, @attrs)
    assert req.status == :pending
    assert Repo.aggregate(Movie, :count) == 0
    assert Catalog.list_by_status(:requested) == []
  end

  test "captures the canonical title and localizations before inserting" do
    user = user_fixture()

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 603 ->
      {:ok,
       %{
         tmdb_id: 603,
         title: "Canonical title",
         localizations: %{"fr" => %{"title" => "Titre"}}
       }}
    end)

    assert {:ok, request} = Requests.create_request(user, @attrs)
    assert request.title == "Canonical title"
    assert request.localizations == %{"fr" => %{"title" => "Titre"}}
  end

  test "keeps the incoming title and an empty map when the snapshot fetch fails" do
    user = user_fixture()
    stub(Cinder.Catalog.TMDBMock, :get_movie, fn 603 -> {:error, :timeout} end)

    assert {:ok, request} = Requests.create_request(user, @attrs)
    assert request.title == "The Matrix"
    assert request.localizations == %{}
  end

  test "a requester's anime proposal creates no movie until an admin confirms it" do
    user = user_fixture()
    admin = admin_fixture()

    assert {:ok, request} =
             Requests.create_request(user, Map.put(@attrs, :proposed_media_profile, :anime))

    assert request.proposed_media_profile == :anime
    assert Catalog.get_movie_by_tmdb_id(request.target_id) == nil

    assert {:ok, _approved} = Requests.approve_request(request, admin, :anime)
    assert Catalog.get_movie_by_tmdb_id(request.target_id).media_profile == :anime
  end

  test "auto approve without a proposal keeps Auto effectively Standard" do
    Cinder.Settings.put("auto_approve_all", "true")
    user = user_fixture()

    assert {:ok, %{status: :approved}} = Requests.create_request(user, @attrs)
    movie = Catalog.get_movie_by_tmdb_id(@attrs.target_id)
    assert movie.media_profile == :auto
    assert %{selected: :auto, effective: :standard} = Catalog.media_profile_summary(movie)
  end

  test "admin and auto-approved requests carry an explicit Anime proposal" do
    admin = admin_fixture()

    assert {:ok, %{status: :approved}} =
             Requests.create_request(
               admin,
               Map.put(@attrs, :proposed_media_profile, :anime)
             )

    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id).media_profile == :anime

    Cinder.Settings.put("auto_approve_all", "true")
    user = user_fixture()
    attrs = @attrs |> Map.put(:target_id, 604) |> Map.put(:proposed_media_profile, :anime)
    assert {:ok, %{status: :approved}} = Requests.create_request(user, attrs)
    assert Catalog.get_movie_by_tmdb_id(604).media_profile == :anime
  end

  test "invalid profile values are rejected before request or catalog writes" do
    user = user_fixture()
    admin = admin_fixture()
    invalid = Map.put(@attrs, :proposed_media_profile, "forged")

    assert {:error, :invalid_media_profile} = Requests.create_request(user, invalid)
    assert {:error, :invalid_media_profile} = Requests.create_request(admin, invalid)
    assert Requests.list_requests() == []
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil

    {:ok, request} = Requests.create_request(user, @attrs)
    assert {:error, :invalid_media_profile} = Requests.approve_request(request, admin, :auto)
    assert Repo.reload!(request).status == :pending
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil
  end

  test "a pending request records its named profile's id and handling, and refuses another kind's" do
    user = user_fixture()
    # A second Anime movie profile, so storing the kind's default Anime profile instead fails.
    {:ok, anime} = Catalog.create_profile(%{name: "Anime 2", kind: :movies, handling: :anime})
    tv_anime = Enum.find(Catalog.list_profiles(:tv), &(&1.handling == :anime))

    assert {:error, :invalid_media_profile} =
             Requests.create_request(user, Map.put(@attrs, :proposed_profile_id, tv_anime.id))

    assert Requests.list_requests() == []

    assert {:ok, %{status: :pending} = request} =
             Requests.create_request(user, Map.put(@attrs, :proposed_profile_id, anime.id))

    request = Repo.reload!(request)
    assert {request.proposed_profile_id, request.proposed_media_profile} == {anime.id, :anime}
  end

  test "approval atomically replaces an existing movie's named profile and handling" do
    user = user_fixture()
    admin = admin_fixture()
    standard = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :standard))
    anime = Enum.find(Catalog.list_profiles(:movies), &(&1.handling == :anime))
    {:ok, movie} = Catalog.add_movie(%{tmdb_id: 603, title: "Existing"})

    {:ok, request} = Requests.create_request(user, @attrs)
    assert {:ok, _} = Requests.approve_request(request, admin, anime)
    assert Repo.reload!(movie).media_profile == :anime
    assert Repo.reload!(movie).profile_id == anime.id

    {:ok, explicit} = Catalog.add_movie(%{tmdb_id: 604, title: "Explicit"})
    {:ok, explicit} = Catalog.assign_profile(explicit, standard)
    attrs = @attrs |> Map.put(:target_id, 604) |> Map.put(:preferred_language, "french")
    {:ok, request} = Requests.create_request(user, attrs)
    Catalog.subscribe()
    assert {:ok, _} = Requests.approve_request(request, admin, anime)

    explicit = Repo.reload!(explicit)
    assert explicit.media_profile == :anime
    assert explicit.profile_id == anime.id
    assert explicit.preferred_language == "french"

    anime_id = anime.id
    explicit_id = explicit.id

    assert_receive {:movie_updated,
                    %{id: ^explicit_id, profile_id: ^anime_id, media_profile: :anime}}

    approved = Repo.reload!(request)
    assert approved.status == :approved
    assert approved.proposed_media_profile == :anime
    assert approved.proposed_profile_id == anime.id
  end

  test "approving a request for an existing PARKED movie is status-neutral: fills the pick, doesn't re-queue" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, movie} = Catalog.add_movie(%{tmdb_id: 603, title: "The Matrix"})
    {:ok, movie} = seed_movie_state(movie, %{status: :no_match, search_attempts: 3})

    attrs = Map.merge(@attrs, %{preferred_language: "french"})
    {:ok, req} = Requests.create_request(user, attrs)
    assert {:ok, _} = Requests.approve_request(req, admin, :standard)

    updated = Repo.reload!(movie)
    assert updated.status == :no_match
    assert updated.search_attempts == 3
    assert updated.preferred_language == "french"
    assert updated.media_profile == :standard
  end

  test "a racing deny wins after movie identity preparation and before any catalog write" do
    Mox.set_mox_global()
    parent = self()
    user = user_fixture()
    admin = admin_fixture()
    {:ok, request} = Requests.create_request(user, @attrs)

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      send(parent, {:movie_preparing, self()})

      receive do
        :continue ->
          {:ok,
           %{
             tmdb_id: id,
             imdb_id: nil,
             title: "The Matrix",
             year: 1999,
             poster_path: "/p.jpg",
             original_language: "en"
           }}
      end
    end)

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _ ->
      {:ok, [%{title: "Matrix, The", country_code: "US"}]}
    end)

    task =
      Task.async(fn ->
        receive do
          :go -> Requests.approve_request(request, admin, :anime)
        end
      end)

    Sandbox.allow(Cinder.Repo, self(), task.pid)
    send(task.pid, :go)
    assert_receive {:movie_preparing, provider_task}

    assert {:ok, _} = Requests.deny_request(request, admin, "no")
    send(provider_task, :continue)

    assert {:error, :not_pending} = Task.await(task)
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil
    assert Repo.aggregate(TitleAlias, :count) == 0
  end

  test "an approver deleted after approval starts is refused, not raised" do
    Mox.set_mox_global()
    parent = self()
    user = user_fixture()
    actor = admin_fixture()
    approver = admin_fixture()
    {:ok, request} = Requests.create_request(user, @attrs)

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      send(parent, {:movie_preparing, self()})

      receive do
        :continue ->
          {:ok,
           %{
             tmdb_id: id,
             imdb_id: nil,
             title: "The Matrix",
             year: 1999,
             poster_path: "/p.jpg",
             original_language: "en"
           }}
      after
        # Without this, a failed assertion before `:continue` hangs the stub and surfaces as a
        # Task.await timeout instead of the real failure.
        5_000 -> {:error, :test_stub_never_released}
      end
    end)

    task = Task.async(fn -> Requests.approve_request(request, approver, :standard) end)
    Sandbox.allow(Cinder.Repo, self(), task.pid)
    assert_receive {:movie_preparing, provider_task}

    assert {:ok, _, _} = Cinder.Accounts.delete_user(actor, approver)
    send(provider_task, :continue)

    assert {:error, :approver_deleted} = Task.await(task)
    assert Repo.reload!(request).status == :pending
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil
  end

  # #393: the auto-approve INSERT path has the same approver-row-vanished exposure as
  # `flip_pending/2`'s UPDATE path above, but a strictly wider window (three provider round-trips
  # instead of one) and it raises `Ecto.ConstraintError` rather than a raw `Exqlite.Error` (the
  # insert reaches `to_constraints`; the update bypasses it via `update_all`).
  test "an admin deleted mid-request during their own auto-approve is refused, not raised" do
    Mox.set_mox_global()
    parent = self()
    actor = admin_fixture()
    admin = admin_fixture()

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _id ->
      send(parent, {:aliases_preparing, self()})

      receive do
        :continue -> {:ok, []}
      after
        5_000 -> {:error, :test_stub_never_released}
      end
    end)

    task = Task.async(fn -> Requests.create_request(admin, @attrs) end)
    Sandbox.allow(Cinder.Repo, self(), task.pid)
    assert_receive {:aliases_preparing, provider_task}

    assert {:ok, _, _} = Cinder.Accounts.delete_user(actor, admin)
    send(provider_task, :continue)

    assert {:error, :approver_deleted} = Task.await(task)
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil
    assert Repo.aggregate(Cinder.Requests.Request, :count) == 0
  end

  test "a non-admin requester deleted mid-request under auto_approve_all is refused, not raised" do
    Mox.set_mox_global()
    parent = self()
    Cinder.Settings.put("auto_approve_all", "true")
    admin = admin_fixture()
    user = user_fixture()

    stub(Cinder.Catalog.TMDBMock, :get_movie_alternative_titles, fn _id ->
      send(parent, {:aliases_preparing, self()})

      receive do
        :continue -> {:ok, []}
      after
        5_000 -> {:error, :test_stub_never_released}
      end
    end)

    task = Task.async(fn -> Requests.create_request(user, @attrs) end)
    Sandbox.allow(Cinder.Repo, self(), task.pid)
    assert_receive {:aliases_preparing, provider_task}

    assert {:ok, _, _} = Cinder.Accounts.delete_user(admin, user)
    send(provider_task, :continue)

    assert {:error, :invalid_requester} = Task.await(task)
    assert Catalog.get_movie_by_tmdb_id(@attrs.target_id) == nil
    assert Repo.aggregate(Cinder.Requests.Request, :count) == 0
  end

  test "a requester deleted mid-request before a pending insert is refused, not raised" do
    Mox.set_mox_global()
    parent = self()
    admin = admin_fixture()
    user = user_fixture()

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      send(parent, {:movie_preparing, self()})

      receive do
        :continue ->
          {:ok,
           %{
             tmdb_id: id,
             imdb_id: nil,
             title: "The Matrix",
             year: 1999,
             poster_path: "/p.jpg",
             original_language: "en"
           }}
      after
        5_000 -> {:error, :test_stub_never_released}
      end
    end)

    task = Task.async(fn -> Requests.create_request(user, @attrs) end)
    Sandbox.allow(Cinder.Repo, self(), task.pid)
    assert_receive {:movie_preparing, provider_task}

    assert {:ok, _, _} = Cinder.Accounts.delete_user(admin, user)
    send(provider_task, :continue)

    assert {:error, :invalid_requester} = Task.await(task)
    assert Repo.aggregate(Cinder.Requests.Request, :count) == 0
  end

  # deny_request/3 is the one request flip that runs outside a transaction, so the refusal comes
  # back as a tuple rather than rolling back an approval frame.
  test "a denial whose admin was deleted mid-flight is refused, not raised" do
    user = user_fixture()
    actor = admin_fixture()
    approver = admin_fixture()
    {:ok, request} = Requests.create_request(user, @attrs)

    assert {:ok, _, _} = Cinder.Accounts.delete_user(actor, approver)

    assert {:error, :approver_deleted} =
             Requests.deny_request(request, approver, "no thanks")

    assert Repo.reload!(request).status == :pending
  end

  test "an admin request auto-approves and creates the movie" do
    admin = admin_fixture()
    assert {:ok, req} = Requests.create_request(admin, @attrs)
    assert req.status == :approved
    assert req.approved_by_id == admin.id
    assert [%Movie{status: :requested, tmdb_id: 603}] = Catalog.list_by_status(:requested)
  end

  test "approve_request creates the movie and marks approved" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    Catalog.subscribe()
    assert {:ok, approved} = Requests.approve_request(req, admin, :standard)
    assert approved.status == :approved
    assert approved.approved_by_id == admin.id

    assert [%Movie{status: :requested, media_profile: :standard}] =
             Catalog.list_by_status(:requested)

    # Post-commit announcement: the approval's find-or-create runs inside the approval
    # transaction and never broadcasts itself (Cinder.Catalog.find_or_create_at_requested/2).
    assert_receive {:movie_created, %Movie{tmdb_id: 603}}
  end

  test "approving an already-available movie does not reset it" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, movie} = Catalog.add_movie(%{tmdb_id: 603, title: "The Matrix"})
    {:ok, _} = seed_movie_state(movie, %{status: :available})
    Catalog.subscribe()
    {:ok, _} = Requests.approve_request(req, admin, :standard)
    assert [%Movie{status: :available}] = Catalog.list_by_status(:available)
    assert Catalog.list_by_status(:requested) == []
    refute_receive {:movie_created, _}
  end

  test "deny_request sets denied + reason" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    assert {:ok, denied} = Requests.deny_request(req, admin, "not for the household")
    assert denied.status == :denied
    assert denied.denial_reason == "not for the household"
  end

  test "approve/deny only act on pending requests" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, approved} = Requests.approve_request(req, admin, :standard)
    assert {:error, :not_pending} = Requests.deny_request(approved, admin, "x")
  end

  test "a stale approve cannot overwrite a concurrent deny (guarded on DB status)" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)

    # Another admin session denies while this session still holds the :pending struct.
    {:ok, _} = Requests.deny_request(req, admin, "no")

    assert {:error, :not_pending} = Requests.approve_request(req, admin, :standard)
    # The deny stands and no movie was ever created.
    assert Repo.reload!(req).status == :denied
    assert Catalog.list_by_status(:requested) == []
  end

  test "a stale deny cannot overwrite a concurrent approve (guarded on DB status)" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)

    {:ok, _} = Requests.approve_request(req, admin, :standard)

    assert {:error, :not_pending} = Requests.deny_request(req, admin, "x")
    assert Repo.reload!(req).status == :approved
  end

  test "no duplicate pending request for the same target" do
    user = user_fixture()
    {:ok, _} = Requests.create_request(user, @attrs)
    assert {:error, _} = Requests.create_request(user, @attrs)
  end

  test "a double-fired auto-approved request creates one approved row" do
    admin = admin_fixture()

    assert {:ok, %{status: :approved}} = Requests.create_request(admin, @attrs)
    assert {:error, changeset} = Requests.create_request(admin, @attrs)
    assert "has already been taken" in errors_on(changeset).user_id
    assert [%{status: :approved}] = Requests.list_for_user(admin)
  end

  test "a user can re-request the same target after it was denied" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, _} = Requests.deny_request(req, admin, "not this time")
    # The partial unique index ignores denied rows, so one must not block a fresh request.
    assert {:ok, %{status: :pending}} = Requests.create_request(user, @attrs)
  end

  test "reopen_request returns a denied request to pending and clears the reason" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, denied} = Requests.deny_request(req, admin, "not this time")

    assert {:ok, reopened} = Requests.reopen_request(denied, admin)
    assert reopened.status == :pending
    assert reopened.denial_reason == nil
  end

  test "reopen_request only acts on denied requests" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    assert {:error, :not_denied} = Requests.reopen_request(req, admin)
  end

  test "a stale denied snapshot cannot reopen an approved request" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, denied} = Requests.deny_request(req, admin, "not this time")
    {:ok, reopened} = Requests.reopen_request(denied, admin)
    {:ok, approved} = Requests.approve_request(reopened, admin, :standard)

    assert {:error, :not_denied} = Requests.reopen_request(denied, admin)
    assert Repo.reload!(approved).status == :approved
  end

  test "reopen_request returns {:error, :already_active} when a pending request already holds the slot" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, denied} = Requests.deny_request(req, admin, "no")
    # a fresh pending request now occupies that target's partial-unique pending slot
    {:ok, _pending} = Requests.create_request(user, @attrs)
    assert {:error, :already_active} = Requests.reopen_request(denied, admin)
  end

  # The partial unique index covers approved rows too. The refused write leaves the row as the
  # deny left it, and nothing is announced.
  test "reopen_request onto a slot an approved request holds is :already_active and stays denied" do
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, denied} = Requests.deny_request(req, admin, "no")
    {:ok, pending} = Requests.create_request(user, @attrs)
    {:ok, approved} = Requests.approve_request(pending, admin, :standard)
    assert approved.status == :approved
    Requests.subscribe()

    assert Requests.reopen_request(denied, admin) == {:error, :already_active}
    assert %{status: :denied, denial_reason: "no"} = Repo.reload!(denied)
    refute_received {:request_created, _}
  end

  test "auto_approve_all on → a non-admin add creates the movie" do
    Cinder.Settings.put("auto_approve_all", "true")
    user = user_fixture()
    assert {:ok, %{status: :approved}} = Requests.create_request(user, @attrs)
    assert [%Movie{status: :requested}] = Catalog.list_by_status(:requested)
  end

  test "concurrent-pending quota blocks the over-limit request (different targets)" do
    admin = admin_fixture()
    user = user_fixture()
    {:ok, user} = Cinder.Accounts.update_user_quota(admin, user, 1)

    assert {:ok, %{status: :pending}} = Requests.create_request(user, @attrs)
    other = Map.put(@attrs, :target_id, 604)
    assert {:error, :quota_exceeded} = Requests.create_request(user, other)
  end

  test "a quota reduction applies to a stale session user immediately" do
    admin = admin_fixture()
    stale_user = user_fixture()
    assert {:ok, _updated} = Cinder.Accounts.update_user_quota(admin, stale_user, 0)

    assert {:error, :quota_exceeded} = Requests.create_request(stale_user, @attrs)
    assert Requests.list_for_user(stale_user) == []
  end

  test "quota does not apply to admins" do
    admin = admin_fixture()
    {:ok, admin} = Cinder.Accounts.update_user_quota(admin, admin, 0)
    assert {:ok, %{status: :approved}} = Requests.create_request(admin, @attrs)
  end

  test "over-quota users are refused before snapshot even with auto_approve_all on" do
    admin = admin_fixture()
    Cinder.Settings.put("auto_approve_all", "true")
    user = user_fixture()
    {:ok, user} = Cinder.Accounts.update_user_quota(admin, user, 0)

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      send(self(), {:snapshot_called, id})
      {:error, :unexpected}
    end)

    assert {:error, :quota_exceeded} =
             Requests.create_request(user, Map.put(@attrs, :target_id, 605))

    refute_received {:snapshot_called, 605}
    assert Requests.list_for_user(user) == []
    assert Catalog.get_movie_by_tmdb_id(605) == nil
  end

  test "nil quota is unlimited" do
    user = user_fixture()
    assert {:ok, %{status: :pending}} = Requests.create_request(user, @attrs)

    assert {:ok, %{status: :pending}} =
             Requests.create_request(user, Map.put(@attrs, :target_id, 606))
  end

  describe "quota under auto_approve_all (#650)" do
    setup do
      Cinder.Settings.put("auto_approve_all", "true")
      admin = admin_fixture()
      {:ok, user} = Cinder.Accounts.update_user_quota(admin, user_fixture(), 1)
      %{user: user, admin: admin}
    end

    test "an approved, not-yet-available request counts against the quota", %{user: user} do
      assert {:ok, %{status: :approved}} = Requests.create_request(user, @attrs)

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))

      assert Catalog.get_movie_by_tmdb_id(604) == nil
      assert [%{target_id: 603}] = Requests.list_for_user(user)
    end

    test "the slot frees once the movie is available", %{user: user} do
      assert {:ok, _} = Requests.create_request(user, @attrs)

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))

      movie = Catalog.get_movie_by_tmdb_id(603)
      {:ok, _} = seed_movie_state(movie, %{status: :available})

      assert {:ok, %{status: :approved}} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))
    end

    defp stub_got do
      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
        {:ok,
         %{
           tmdb_id: 1399,
           tvdb_id: 1,
           title: "GoT",
           year: 2011,
           poster_path: nil,
           seasons: [%{season_number: 1}, %{season_number: 2}]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_season, fn 1399, n, _locale ->
        {:ok,
         %{
           season_number: n,
           episodes: [
             %{tmdb_episode_id: n, episode_number: 1, title: "e", air_date: ~D[2011-01-01]}
           ]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn 1399 -> {:ok, []} end)
      stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn 1399 -> {:ok, []} end)
    end

    test "a cancelled movie stops holding the slot", %{user: user, admin: admin} do
      assert {:ok, _} = Requests.create_request(user, @attrs)

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))

      assert {:ok, _} =
               MovieLifecycle.cancel(Catalog.get_movie_by_tmdb_id(603), admin)

      assert {:ok, %{status: :approved}} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))
    end

    test "a landed movie being upgraded still counts as fulfilled", %{user: user} do
      assert {:ok, _} = Requests.create_request(user, @attrs)
      movie = Catalog.get_movie_by_tmdb_id(603)
      {:ok, movie} = seed_movie_state(movie, %{status: :available})
      {:ok, _} = seed_movie_state(movie, %{status: :upgrading})

      assert {:ok, %{status: :approved}} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))

      # An upgrade parked on a verification hold keeps its file too.
      {:ok, other} = seed_movie_state(Catalog.get_movie_by_tmdb_id(604), %{status: :available})

      Repo.update_all(from(m in Movie, where: m.id == ^other.id),
        set: [status: :import_failed, verification_hold_origin: :upgrade]
      )

      assert {:ok, %{status: :approved}} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 605))
    end

    test "a cancelled series stops holding the slot", %{user: user, admin: admin} do
      stub_got()
      season = %{target_type: "season", target_id: 1399, season_number: 2, title: "GoT"}
      assert {:ok, %{status: :approved}} = Requests.create_request(user, season)

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, %{season | season_number: 1})

      assert {:ok, _} = Catalog.cancel_series(Catalog.get_series_by_tmdb_id(1399), admin)

      assert {:ok, %{status: :approved}} = Requests.create_request(user, @attrs)
    end

    test "a season request counts until the season has landed", %{user: user} do
      stub_got()
      season = %{target_type: "season", target_id: 1399, season_number: 2, title: "GoT"}
      assert {:ok, %{status: :approved}} = Requests.create_request(user, season)

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, %{season | season_number: 1})

      series = Catalog.get_series_by_tmdb_id(1399)
      tree = Catalog.get_series_with_tree(series.id)

      for e <- Enum.find(tree.seasons, &(&1.season_number == 2)).episodes do
        Repo.update_all(from(x in Cinder.Catalog.Episode, where: x.id == ^e.id),
          set: [file_path: "/lib/got/s02e01.mkv"]
        )
      end

      assert {:ok, %{status: :approved}} =
               Requests.create_request(user, %{season | season_number: 1})
    end

    test "an admin is never limited", %{admin: admin} do
      {:ok, admin} = Cinder.Accounts.update_user_quota(admin, admin, 0)
      assert {:ok, _} = Requests.create_request(admin, @attrs)
      assert {:ok, _} = Requests.create_request(admin, Map.put(@attrs, :target_id, 604))
    end

    test "with auto_approve_all off only pending requests count", %{user: user} do
      assert {:ok, %{status: :approved}} = Requests.create_request(user, @attrs)
      Cinder.Settings.put("auto_approve_all", "false")

      assert {:ok, %{status: :pending}} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 604))

      assert {:error, :quota_exceeded} =
               Requests.create_request(user, Map.put(@attrs, :target_id, 605))
    end
  end

  test "a pending request emits a notifier event attributed to the requester" do
    Cinder.TestNotifier.subscribe()
    user = user_fixture()
    email = user.email

    {:ok, _} = Requests.create_request(user, @attrs)

    assert_receive {:notify, {:request_created, %{title: "Movie 603", user: %{email: ^email}}}}
  end

  # An admin's own request auto-approves, so it is not sitting in anyone's queue. Announcing it
  # as "awaiting approval" would page the admin about their own click.
  test "an auto-approved request announces the approval and not a pending request" do
    Cinder.TestNotifier.subscribe()
    admin = admin_fixture()

    {:ok, _} = Requests.create_request(admin, @attrs)

    assert_receive {:notify, {:request_approved, _}}
    refute_receive {:notify, {:request_created, _}}
  end

  test "approval emits a notifier event" do
    Cinder.TestNotifier.subscribe()
    user = user_fixture()
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, _} = Requests.approve_request(req, admin, :standard)
    assert_receive {:notify, {:request_approved, %{title: "Movie 603"}}}
  end

  test "denial emits a notifier event carrying the requester and reason" do
    Cinder.TestNotifier.subscribe()
    user = user_fixture()
    email = user.email
    admin = admin_fixture()
    {:ok, req} = Requests.create_request(user, @attrs)
    {:ok, _} = Requests.deny_request(req, admin, "not for the household")

    assert_receive {:notify,
                    {:request_denied, %{title: "Movie 603", user: %{email: ^email}},
                     "not for the household"}}
  end

  describe "export_for_user/1 and list_badges_for_user/1" do
    test "includes only the caller's own requests in the export and badges" do
      user = user_fixture()
      other = user_fixture()

      Repo.insert!(%Cinder.Requests.Request{
        user_id: user.id,
        target_type: "movie",
        target_id: 603,
        title: "The Matrix",
        year: 1999,
        status: :denied,
        denial_reason: "no thanks"
      })

      Repo.insert!(%Cinder.Requests.Request{
        user_id: other.id,
        target_type: "movie",
        target_id: 999,
        title: "Someone Else",
        status: :pending
      })

      assert [%{target_id: 603, status: :denied}] = Requests.list_badges_for_user(user)

      assert [row] = Requests.export_for_user(user)
      assert row.target_id == 603
      assert row.title == "The Matrix"
      assert row.status == :denied
      assert row.denial_reason == "no thanks"
      assert is_binary(row.inserted_at)
    end
  end

  describe "season requests" do
    setup do
      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
        {:ok,
         %{
           tmdb_id: 1399,
           tvdb_id: 1,
           title: "GoT",
           year: 2011,
           poster_path: nil,
           seasons: [%{season_number: 1}, %{season_number: 2}]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_season, fn 1399, n, locale ->
        {:ok,
         %{
           season_number: n,
           episodes: [
             %{
               tmdb_episode_id: n,
               episode_number: 1,
               title: if(locale == "en", do: "e", else: ""),
               air_date: ~D[2011-01-01]
             }
           ]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn 1399 -> {:ok, []} end)
      stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn 1399 -> {:ok, []} end)

      :ok
    end

    defp season_attrs do
      %{target_type: "season", target_id: 1399, season_number: 2, title: "GoT", year: 2011}
    end

    test "a non-admin season request is :pending and creates NO series (security gate)" do
      user = user_fixture()
      assert {:ok, req} = Requests.create_request(user, season_attrs())
      assert req.status == :pending
      assert Cinder.Catalog.get_series_by_tmdb_id(1399) == nil
    end

    test "approving a season request creates the series and monitors only that season" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, season_attrs())

      assert {:ok, approved} = Requests.approve_request(req, admin, :standard)
      assert approved.status == :approved

      series = Cinder.Catalog.get_series_by_tmdb_id(1399)
      assert series.media_profile == :standard
      tree = Cinder.Catalog.get_series_with_tree(series.id)
      assert Enum.find(tree.seasons, &(&1.season_number == 2)).monitored
      refute Enum.find(tree.seasons, &(&1.season_number == 1)).monitored
    end

    test "a crash during the approval TMDB fetch leaves the request pending" do
      Mox.set_mox_global()
      parent = self()
      user = user_fixture()
      admin = admin_fixture()
      {:ok, request} = Requests.create_request(user, season_attrs())

      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
        send(parent, {:approval_fetch_started, self()})

        receive do
          :never -> {:error, :unreachable}
        end
      end)

      pid =
        spawn(fn ->
          receive do
            :go -> Requests.approve_request(request, admin, :standard)
          end
        end)

      ref = Process.monitor(pid)
      Sandbox.allow(Cinder.Repo, self(), pid)
      send(pid, :go)
      assert_receive {:approval_fetch_started, ^pid}

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert Repo.reload!(request).status == :pending
      assert Cinder.Catalog.get_series_by_tmdb_id(1399) == nil
    end

    test "an admin's own season request auto-approves and creates the series immediately" do
      admin = admin_fixture()
      assert {:ok, req} = Requests.create_request(admin, season_attrs())
      assert req.status == :approved
      assert Cinder.Catalog.get_series_by_tmdb_id(1399).media_profile == :auto
    end

    test "auto-approval rolls back the series when the request insert fails" do
      admin = admin_fixture()
      attrs = Map.put(season_attrs(), :year, "not-a-year")

      assert {:error, %Ecto.Changeset{}} = Requests.create_request(admin, attrs)
      assert Requests.list_for_user(admin) == []
      assert Cinder.Catalog.get_series_by_tmdb_id(1399) == nil
    end

    test "an admin's explicit Anime season proposal auto-approves as Anime" do
      admin = admin_fixture()
      attrs = Map.put(season_attrs(), :proposed_media_profile, :anime)

      assert {:ok, %{status: :approved}} = Requests.create_request(admin, attrs)
      assert Cinder.Catalog.get_series_by_tmdb_id(1399).media_profile == :anime
    end

    test "auto_approve_all carries a non-admin's explicit Anime season proposal" do
      Cinder.Settings.put("auto_approve_all", "true")
      user = user_fixture()
      attrs = Map.put(season_attrs(), :proposed_media_profile, :anime)

      assert {:ok, %{status: :approved}} = Requests.create_request(user, attrs)
      assert Cinder.Catalog.get_series_by_tmdb_id(1399).media_profile == :anime
    end

    test "an invalid season profile is rejected without creating a series" do
      admin = admin_fixture()
      attrs = Map.put(season_attrs(), :proposed_media_profile, "forged")

      assert {:error, :invalid_media_profile} = Requests.create_request(admin, attrs)
      assert Cinder.Catalog.get_series_by_tmdb_id(1399) == nil
    end

    test "an explicit season proposal replaces the existing named profile atomically" do
      user = user_fixture()
      admin = admin_fixture()
      standard = Enum.find(Catalog.list_profiles(:tv), &(&1.handling == :standard))
      anime = Enum.find(Catalog.list_profiles(:tv), &(&1.handling == :anime))

      assert {:ok, series} =
               Cinder.Catalog.add_series(1399,
                 monitor_strategy: :none,
                 media_profile: :auto
               )

      attrs = Map.put(season_attrs(), :proposed_media_profile, :anime)
      {:ok, request} = Requests.create_request(user, attrs)
      assert {:ok, _} = Requests.approve_request(request, admin, anime)
      assert Repo.reload!(series).media_profile == :anime
      assert Repo.reload!(series).profile_id == anime.id

      assert {:ok, explicit} = Cinder.Catalog.assign_profile(Repo.reload!(series), standard)
      attrs = Map.put(season_attrs(), :season_number, 1)
      {:ok, request} = Requests.create_request(user, attrs)
      assert {:ok, _} = Requests.approve_request(request, admin, anime)

      explicit = Repo.reload!(explicit)
      assert explicit.media_profile == :anime
      assert explicit.profile_id == anime.id
    end
  end

  describe "delete_request/2" do
    test "deletes the request and returns the deleted struct" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)

      assert {:ok, deleted} = Requests.delete_request(req, admin)
      assert deleted.id == req.id
      assert Repo.get(Cinder.Requests.Request, req.id) == nil
    end

    test "writes an admin_audit row (in-transaction) recording the actor and request" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)

      {:ok, _deleted} = Requests.delete_request(req, admin)

      audit = Repo.one(Cinder.Audit.AdminAudit)
      assert audit.actor_id == admin.id
      assert audit.action == "delete_request"
      assert audit.entity_type == "Request"
      assert audit.entity_id == req.id
    end

    test "deleting an approved request leaves its catalog row and permits a fresh request" do
      # An admin's own request auto-approves AND creates the movie row.
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(admin, @attrs)
      assert req.status == :approved
      assert [%Movie{tmdb_id: 603}] = Catalog.list_by_status(:requested)

      {:ok, _deleted} = Requests.delete_request(req, admin)

      # No FK request -> movie: the catalog row survives the request deletion.
      assert [%Movie{tmdb_id: 603}] = Catalog.list_by_status(:requested)
      assert {:ok, %{status: :approved}} = Requests.create_request(admin, @attrs)
    end

    test "deleting a denied request re-opens requests_pending_unique (title requestable again)" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)
      {:ok, denied} = Requests.deny_request(req, admin, "no")

      {:ok, _deleted} = Requests.delete_request(denied, admin)

      # With the denied row gone, the same target can be requested fresh.
      assert {:ok, %{status: :pending}} = Requests.create_request(user, @attrs)
    end
  end

  describe "cancel_own_request/2" do
    test "the owner cancels their own pending request and it broadcasts request_deleted" do
      user = user_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)

      Requests.subscribe()
      assert {:ok, cancelled} = Requests.cancel_own_request(req, user)
      assert cancelled.id == req.id
      assert Repo.get(Cinder.Requests.Request, req.id) == nil

      req_id = req.id
      assert_receive {:request_deleted, %Cinder.Requests.Request{id: ^req_id}}
    end

    test "a non-owner cannot cancel someone else's pending request" do
      user = user_fixture()
      other = user_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)

      assert {:error, :not_pending} = Requests.cancel_own_request(req, other)
      assert Repo.get(Cinder.Requests.Request, req.id)
    end

    test "the owner cannot cancel their own non-pending (already-approved) request" do
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(admin, @attrs)
      assert req.status == :approved

      assert {:error, :not_pending} = Requests.cancel_own_request(req, admin)
      assert Repo.get(Cinder.Requests.Request, req.id)
    end

    test "the owner cannot cancel their own denied request" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)
      {:ok, denied} = Requests.deny_request(req, admin, "no")

      assert {:error, :not_pending} = Requests.cancel_own_request(denied, user)
      assert Repo.get(Cinder.Requests.Request, req.id)
    end

    # The :request_cancel bucket is keyed on the user id, which the SQL sandbox reuses across
    # tests, so it follows :ip_rate_limiting (off in test) and these tests opt in.
    defp enable_rate_limiting do
      previous = Application.get_env(:cinder, :ip_rate_limiting)
      Application.put_env(:cinder, :ip_rate_limiting, true)
      IpRateLimiter.reset()

      on_exit(fn ->
        IpRateLimiter.reset()

        if is_nil(previous),
          do: Application.delete_env(:cinder, :ip_rate_limiting),
          else: Application.put_env(:cinder, :ip_rate_limiting, previous)
      end)
    end

    test "a non-admin is rate-limited on cancels, and the pending row stays (#657)" do
      enable_rate_limiting()
      user = user_fixture()

      for n <- 1..10 do
        {:ok, req} = Requests.create_request(user, Map.put(@attrs, :target_id, 1000 + n))
        assert {:ok, _} = Requests.cancel_own_request(req, user)
      end

      {:ok, req} = Requests.create_request(user, @attrs)
      assert {:error, :rate_limited} = Requests.cancel_own_request(req, user)
      assert Repo.get(Cinder.Requests.Request, req.id)

      # The budget is per user.
      other = user_fixture()
      {:ok, other_req} = Requests.create_request(other, Map.put(@attrs, :target_id, 604))
      assert {:ok, _} = Requests.cancel_own_request(other_req, other)
    end
  end

  test "approved movie request carries preferred_language and original_language onto the movie row" do
    admin = admin_fixture()

    stub(Cinder.Catalog.TMDBMock, :get_movie, fn id ->
      {:ok,
       %{
         tmdb_id: id,
         imdb_id: nil,
         title: "The Matrix",
         year: 1999,
         poster_path: "/p.jpg",
         original_language: "en"
       }}
    end)

    attrs = Map.merge(@attrs, %{original_language: "en", preferred_language: "french"})

    assert {:ok, %{status: :approved}} = Requests.create_request(admin, attrs)
    movie = Catalog.get_movie_by_tmdb_id(603)
    assert movie.preferred_language == "french"
    assert movie.original_language == "en"
  end

  test "approve_request (pending path) carries preferred_language and original_language" do
    user = user_fixture()
    admin = admin_fixture()

    attrs = Map.merge(@attrs, %{original_language: "ja", preferred_language: "french"})

    {:ok, req} = Requests.create_request(user, attrs)
    assert {:ok, _} = Requests.approve_request(req, admin, :standard)
    movie = Catalog.get_movie_by_tmdb_id(603)
    assert movie.preferred_language == "french"
    assert movie.original_language == "ja"
  end

  describe "approved_requesters_for_movie/1" do
    test "returns every user with an approved request for that movie" do
      alice = user_fixture()
      bob = user_fixture()
      admin = admin_fixture()

      {:ok, req} = Requests.create_request(alice, @attrs)
      assert {:ok, _} = Requests.approve_request(req, admin, :standard)
      {:ok, req2} = Requests.create_request(bob, @attrs)
      assert {:ok, _} = Requests.approve_request(req2, admin, :standard)

      ids = Requests.approved_requesters_for_movie(603) |> Enum.map(& &1.id) |> Enum.sort()
      assert ids == Enum.sort([alice.id, bob.id])
    end

    test "excludes a still-pending or denied requester" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, @attrs)
      assert {:ok, _} = Requests.deny_request(req, admin, "no")

      assert Requests.approved_requesters_for_movie(603) == []
    end

    test "returns [] for a tmdb_id with no requests" do
      assert Requests.approved_requesters_for_movie(999_999) == []
    end
  end

  describe "approved_requesters_for_season/2" do
    setup do
      stub(Cinder.Catalog.TMDBMock, :get_series, fn 1399 ->
        {:ok,
         %{
           tmdb_id: 1399,
           tvdb_id: 1,
           title: "GoT",
           year: 2011,
           poster_path: nil,
           seasons: [%{season_number: 1}, %{season_number: 2}]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_season, fn 1399, n, locale ->
        {:ok,
         %{
           season_number: n,
           episodes: [
             %{
               tmdb_episode_id: n,
               episode_number: 1,
               title: if(locale == "en", do: "e", else: ""),
               air_date: ~D[2011-01-01]
             }
           ]
         }}
      end)

      stub(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn 1399 -> {:ok, []} end)
      stub(Cinder.Catalog.TMDBMock, :get_episode_groups, fn 1399 -> {:ok, []} end)

      :ok
    end

    defp season_request_attrs do
      %{target_type: "season", target_id: 1399, season_number: 2, title: "GoT", year: 2011}
    end

    test "returns the requester once the season request is approved" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, season_request_attrs())
      assert {:ok, _} = Requests.approve_request(req, admin, :standard)

      assert [%{id: id}] = Requests.approved_requesters_for_season(1399, 2)
      assert id == user.id
    end

    test "does not match a different season of the same series" do
      user = user_fixture()
      admin = admin_fixture()
      {:ok, req} = Requests.create_request(user, season_request_attrs())
      assert {:ok, _} = Requests.approve_request(req, admin, :standard)

      assert Requests.approved_requesters_for_season(1399, 1) == []
    end
  end

  describe "list_requests/0" do
    test "returns requests of every status, newest first, with :user preloaded" do
      user = user_fixture()
      admin = admin_fixture()

      # pending (non-admin, no auto-approve)
      {:ok, pending} = Requests.create_request(user, @attrs)
      # denied
      {:ok, to_deny} = Requests.create_request(user, Map.put(@attrs, :target_id, 604))
      {:ok, denied} = Requests.deny_request(to_deny, admin, "nope")
      # approved (admin auto-approves its own)
      {:ok, approved} = Requests.create_request(admin, Map.put(@attrs, :target_id, 605))

      results = Requests.list_requests()

      assert Enum.map(results, & &1.id) == [approved.id, denied.id, pending.id]
      assert Enum.map(results, & &1.status) == [:approved, :denied, :pending]
      # :user is preloaded (not a NotLoaded struct)
      assert Enum.all?(results, &match?(%Cinder.Accounts.User{}, &1.user))
    end

    test "returns [] when there are no requests" do
      assert Requests.list_requests() == []
    end
  end
end
