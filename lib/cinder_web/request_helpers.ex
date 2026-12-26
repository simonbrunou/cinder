defmodule CinderWeb.RequestHelpers do
  @moduledoc """
  Shared LiveView-effectful machinery for requesting a movie and tracking its live
  request/pipeline status, used by `DiscoverLive` and `EntityDiscoveryLive`. Unlike
  `CinderWeb.LiveHelpers` (pure functions only), this touches the socket/process —
  `start_async`, `put_flash`, and the assigns that feed `DiscoverComponents.media_grid/1`'s
  per-card badge. Each consuming LiveView keeps its own thin `handle_event("add", ...)` /
  `handle_async/3` / `handle_info/2` clauses (callbacks can't live in a helper module) and
  delegates into these.
  """
  import Phoenix.Component
  import Phoenix.LiveView

  use Gettext, backend: CinderWeb.Gettext

  import CinderWeb.LiveHelpers

  alias Cinder.Catalog
  alias Cinder.Catalog.MediaServerSeasons
  alias Cinder.LibraryKind
  alias Cinder.Requests
  alias Cinder.Requests.Target

  # Every managed media kind, not just the video pair: `profile_kind/1` resolves a book request to
  # `:ebook`/`:audiobook`, and a narrower guard here would silently drop the admin's pick and make
  # a pending book request unapprovable from `/requests`.
  @kinds LibraryKind.all()

  def normalize_profile(nil, _kind), do: {:ok, nil}
  def normalize_profile("auto", _kind), do: {:ok, nil}

  def normalize_profile(legacy, kind)
      when legacy in ["standard", "anime"] and kind in @kinds do
    handling = String.to_existing_atom(legacy)

    case default_for_handling(Catalog.list_profiles(kind), handling) do
      nil -> {:error, :invalid_media_profile}
      profile -> {:ok, profile}
    end
  end

  def normalize_profile(raw, kind) when is_binary(raw) and kind in @kinds do
    with {id, ""} <- Integer.parse(raw),
         %{kind: ^kind} = profile <- Catalog.get_profile(id) do
      {:ok, profile}
    else
      _ -> {:error, :invalid_media_profile}
    end
  end

  def normalize_profile(_raw, _kind), do: {:error, :invalid_media_profile}

  @doc "The request's profile kind, or `nil`: `Cinder.Requests.profile_kind/1`."
  defdelegate profile_kind(request), to: Requests

  def profiles_for(profiles, request) do
    kind = profile_kind(request)
    Enum.filter(profiles, &(&1.kind == kind))
  end

  def default_profile_id(profiles, request) do
    Map.get(request, :proposed_profile_id) ||
      case default_for_handling(profiles_for(profiles, request), :standard) do
        nil -> nil
        profile -> profile.id
      end
  end

  defp default_for_handling(profiles, handling) do
    profiles
    |> Enum.filter(&(&1.handling == handling))
    |> Enum.min_by(& &1.id, fn -> nil end)
  end

  @doc """
  The error flash for one admin approval that did not succeed: the `handle_async/3` result of a
  `Requests.approve_request/3` task, either `{:ok, {:error, reason}}` or `{:exit, reason}`.
  `/requests` and the dashboard approval queue both call it, so a new refusal reads the same on
  both pages (#810). A reason with no clause of its own gets the generic "try again" message.
  """
  # A stale double-click: the first approval already committed (flip_pending is DB-guarded), so
  # "try again" would be a lie. Say what actually happened.
  def approval_error_message({:ok, {:error, :not_pending}}),
    do: gettext("That request was already decided.")

  # A hold is an operator-visible conflict only an operator clears, so "try again" would be a
  # lie: retrying cannot succeed until someone acts on the hold.
  def approval_error_message({:ok, {:error, :target_held}}),
    do: gettext("That title is on hold. Clear the hold before approving it.")

  # The approver's account was deleted mid-approval, so "try again" would be a lie: the same FK
  # failure reproduces until someone signs in as a live admin.
  def approval_error_message({:ok, {:error, :approver_deleted}}),
    do: gettext("Your admin account was deleted. Sign in again to approve requests.")

  # A pending row filed before #770 whose target type no approval can create: no retry approves
  # it, so "try again" would be a lie. Denying it stays the admin's call.
  def approval_error_message({:ok, {:error, :unsupported_target}}),
    do: gettext("This kind of request isn't supported yet.")

  def approval_error_message(_error_or_exit),
    do: gettext("Couldn't approve that request. Please try again.")

  @doc "Starts the off-process `Requests.create_request/2` call behind a movie's Add form."
  def add(socket, movie, preferred, profile) do
    user = socket.assigns.current_scope.user

    attrs = %{
      target_type: "movie",
      target_id: movie.tmdb_id,
      title: movie.title,
      year: movie.year,
      poster_path: movie.poster_path,
      original_language: movie.original_language,
      preferred_language: preferred,
      proposed_profile_id: profile && profile.id,
      proposed_media_profile: profile && profile.handling
    }

    start_async(socket, {:add, movie.tmdb_id, movie.title}, fn ->
      Requests.create_request(user, attrs)
    end)
  end

  @doc """
  Sets the flash for a request result. For approved and pending requests, it also calls
  `assign_request_state/1` unless the view is `BookDiscoveryLive`, which handles its own badges.
  """
  def request_result(socket, title, result) do
    case result do
      {:ok, %{status: :approved}} ->
        socket
        |> put_flash(:info, gettext("%{title} added.", title: title))
        |> refresh_cards_on_success()

      {:ok, %{status: :pending}} ->
        socket
        |> put_flash(
          :info,
          gettext("%{title} requested. Awaiting approval.", title: title)
        )
        |> refresh_cards_on_success()

      {:error, :quota_exceeded} ->
        put_flash(
          socket,
          :error,
          gettext("You've reached your request limit. Wait for an earlier request to finish.")
        )

      {:error, %Ecto.Changeset{} = cs} ->
        # Only a duplicate-pending unique-constraint is the benign "already requested" case;
        # any other changeset failure is a real error, not a reassuring info toast.
        if duplicate_request?(cs) do
          put_flash(socket, :info, gettext("%{title} is already requested.", title: title))
        else
          put_flash(
            socket,
            :error,
            gettext("Couldn't request %{title}. Try again.", title: title)
          )
        end

      {:error, _} ->
        put_flash(
          socket,
          :error,
          gettext("Couldn't request %{title}. Try again.", title: title)
        )
    end
  end

  defp refresh_cards_on_success(%{view: CinderWeb.BookDiscoveryLive} = socket), do: socket
  defp refresh_cards_on_success(socket), do: assign_request_state(socket)

  @doc """
  Assigns the user's newest request status per target key (`Cinder.Requests.Target.key/1`, so a
  book's work id never badges the movie card that shares its number). For TV cards,
  `series_request_status` keys the user's newest season request status by series TMDB ID.

  `assign_available_series/1` and `assign_movie_status/1` supply the availability data for
  the card types the view can show.
  """
  def assign_request_state(socket) do
    assign_request_state(socket, Requests.list_badges_for_user(socket.assigns.current_scope.user))
  end

  @doc "Like `assign_request_state/1`, given the current viewer's requests in newest-first order."
  def assign_request_state(socket, requests) do
    # `requests` is newest first, so the first status kept per series is the newest.
    series_request_status =
      for r <- requests, {:season, tmdb_id, _n} <- [Target.key(r)], reduce: %{} do
        acc -> Map.put_new(acc, tmdb_id, r.status)
      end

    socket
    |> assign(
      request_status: latest_status_by(requests, &Target.key/1),
      series_request_status: series_request_status
    )
    |> assign_available_series()
    |> assign_movie_status()
  end

  @doc """
  Assigns the set of series TMDB IDs for TV badges. The shared grid requires this set,
  but the TMDB contract tags movie recommendations and collection parts as `type: :movie`.
  Those two grids get an empty set without reading season availability.

  Otherwise it combines imported seasons with the inventory for the active media server type.
  With no type selected, it includes every stored server season.
  """
  def assign_available_series(%{view: CinderWeb.MovieDiscoveryLive} = socket) do
    assign(socket, available_series: MapSet.new())
  end

  def assign_available_series(
        %{view: CinderWeb.EntityDiscoveryLive, assigns: %{live_action: :collection}} = socket
      ) do
    assign(socket, available_series: MapSet.new())
  end

  def assign_available_series(socket) do
    imported = MapSet.new(Catalog.available_season_keys(), fn {tid, _n} -> tid end)

    assign(socket,
      available_series: MapSet.union(imported, MediaServerSeasons.series_tmdb_ids())
    )
  end

  @doc """
  Assigns an empty movie status map on `SeriesDiscoveryLive`. The shared grid requires the
  map, but the TMDB contract tags each `recommended_tv/2` result as `type: :tv`.

  For other views, reads the full movie status map from the database. A refresh after
  approval can then use the committed status without relying on the order of `:movie_created`
  on the movies topic and `:request_*` events on the requests topic.
  """
  def assign_movie_status(%{view: CinderWeb.SeriesDiscoveryLive} = socket) do
    assign(socket, movie_status: %{})
  end

  def assign_movie_status(socket) do
    assign(socket, movie_status: Catalog.movie_status_map())
  end

  @doc "Patches a single movie's status into the already-loaded map from a live broadcast."
  def patch_movie_status(socket, movie) do
    assign(socket,
      movie_status: Map.put(socket.assigns.movie_status, movie.tmdb_id, movie.status)
    )
  end
end
