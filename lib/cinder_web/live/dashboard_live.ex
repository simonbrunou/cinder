defmodule CinderWeb.DashboardLive do
  @moduledoc """
  The admin inbox at `/dashboard` lists items needing attention, pending approvals,
  recent activity, available movies, service health, disk space and maintenance.
  Read-mostly; approve/deny route through `Cinder.Requests` exactly as `/requests` does — no
  new gate. Live via the `movies` + `series` + `requests` topics; health and disk each run in
  their own `start_async` task so a slow service (or a hung `df`) can't block render.

  The health panel also has a row for each directory walk `Cinder.Library.BoundedWalk` counts as
  stuck, and one more while those reach its cap, read in the health task (#948).
  """
  use CinderWeb, :live_view

  import CinderWeb.BookComponents, only: [book_state_badge: 1]
  import CinderWeb.LiveHelpers

  import CinderWeb.RequestHelpers,
    only: [
      approval_error_message: 1,
      default_profile_id: 2,
      normalize_profile: 2,
      profile_kind: 1,
      profiles_for: 2
    ]

  alias Cinder.{Accounts, Catalog, Disk, Health, Library, Notifier, Requests, Settings}
  alias Cinder.Catalog.{Attention, Refresher}
  alias Cinder.Download.{Poller, TvPoller}
  alias Cinder.Library.BoundedWalk
  alias Cinder.Subtitles.Sweeper
  alias CinderWeb.{DomainLabels, IndexerStateText}

  require Logger

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      # The pending-request and operator-hold hooks already subscribe to the catalog,
      # request and book target topics.
      Accounts.subscribe()
    end

    {:ok,
     socket
     |> assign(
       health_loading?: true,
       disk: :loading,
       denying: nil,
       maintenance_actions: maintenance_actions(),
       running_maintenance: [],
       maintenance_results: %{}
     )
     |> stream(:health, [])
     |> load()
     |> check_health()
     |> check_disk()}
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_async(:health, {:ok, results}, socket),
    do: {:noreply, show_health(socket, results)}

  def handle_async(:disk, {:ok, results}, socket),
    do: {:noreply, assign(socket, disk: results)}

  def handle_async(:disk, {:exit, reason}, socket) do
    Logger.warning("disk check failed: #{inspect(reason)}")
    {:noreply, assign(socket, disk: :error)}
  end

  def handle_async({:approve, _id}, {:ok, {:ok, _req}}, socket), do: {:noreply, socket}

  def handle_async({:approve, _id}, error_or_exit, socket),
    do: {:noreply, put_flash(socket, :error, approval_error_message(error_or_exit))}

  # Same row shape as `Health.check_all/0`: `label` is an English msgid the template translates.
  def handle_async(:health, {:exit, reason}, socket) do
    row = %{
      id: "health_check",
      label: gettext_noop("Health check"),
      adapter: nil,
      help: nil,
      status: {:error, reason}
    }

    {:noreply, show_health(socket, [row])}
  end

  def handle_async({:maintenance, key}, {:ok, :ok}, socket) do
    Notifier.notify({:maintenance_completed, key})
    {:noreply, finish_maintenance(socket, key, :ok)}
  end

  def handle_async({:maintenance, key}, {:ok, {:error, reason}}, socket),
    do: {:noreply, maintenance_failed(socket, key, reason)}

  def handle_async({:maintenance, key}, {:exit, reason}, socket),
    do: {:noreply, maintenance_failed(socket, key, reason)}

  @impl true
  def handle_event("recheck_health", _params, socket),
    do:
      {:noreply,
       socket |> cancel_async(:health) |> assign(health_loading?: true) |> check_health()}

  def handle_event("approve", %{"_id" => id, "profile_id" => raw_profile}, socket) do
    case find_pending(socket, id) do
      nil ->
        {:noreply, socket}

      req ->
        # A season approval does blocking TMDB I/O (1 + N season fetches) — run it off the
        # LiveView (matching /requests) so a single click can't freeze the page for seconds.
        # Keyed per request so overlapping approvals don't overwrite each other's results.
        admin = socket.assigns.current_scope.user

        case normalize_profile(raw_profile, profile_kind(req)) do
          {:ok, profile} ->
            {:noreply,
             start_async(socket, {:approve, req.id}, fn ->
               Requests.approve_request(req, admin, profile)
             end)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Choose a valid media profile."))}
        end
    end
  end

  def handle_event("approve", %{"_id" => id, "profile" => raw_profile}, socket) do
    handle_event("approve", %{"_id" => id, "profile_id" => raw_profile}, socket)
  end

  def handle_event("start_deny", %{"id" => id}, socket),
    do: {:noreply, assign(socket, denying: id)}

  def handle_event("dismiss_deny", _params, socket),
    do: {:noreply, assign(socket, denying: nil)}

  def handle_event("deny", %{"_id" => id, "reason" => reason}, socket) do
    req = find_pending(socket, id)

    case req && Requests.deny_request(req, socket.assigns.current_scope.user, reason) do
      {:error, _} ->
        {:noreply,
         socket
         |> assign(denying: nil)
         |> put_flash(:error, gettext("Couldn't deny that request."))}

      _ ->
        {:noreply, assign(socket, denying: nil)}
    end
  end

  def handle_event("run_maintenance", %{"action" => id}, socket) do
    case Enum.find(socket.assigns.maintenance_actions, &(&1.id == id)) do
      %{key: key} ->
        if key in socket.assigns.running_maintenance do
          {:noreply, socket}
        else
          {:noreply,
           socket
           |> assign(:running_maintenance, [key | socket.assigns.running_maintenance])
           |> assign(:maintenance_results, Map.delete(socket.assigns.maintenance_results, key))
           |> start_async({:maintenance, key}, fn -> run_maintenance(key) end)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Client-controlled payloads — ignore anything unmatched rather than crash.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp find_pending(socket, id), do: find_by_id(socket.assigns.pending, id)

  defp load(socket) do
    counts = Catalog.movie_status_counts()
    %{movie: movies} = phases = socket.assigns.attention_counts

    assign(socket,
      pending: Requests.list_pending(),
      profiles: Catalog.list_profiles(),
      recent: Catalog.recent_movies(8),
      available: Catalog.recent_available_movies(4),
      attention_items: Attention.recent_items(phases, 5),
      stats: %{
        movies_total: counts |> Map.values() |> Enum.sum(),
        movies_available: Map.get(counts, :available, 0),
        in_pipeline: movies.active,
        needs_attention: movies.attention,
        series_total: Catalog.count_series(),
        tv_wanted: Catalog.count_wanted_episodes(),
        downloading: Catalog.count_grabs_downloading(),
        pending_accounts: Accounts.count_pending_accounts()
      }
    )
  end

  # Every health answer replaces the whole list. The list leaves the page while a check runs, so
  # each answer streams every row again with `reset: true`.
  defp show_health(socket, rows),
    do: socket |> stream(:health, rows, reset: true) |> assign(health_loading?: false)

  defp check_health(socket) do
    if connected?(socket),
      do: start_async(socket, :health, &health_rows/0),
      else: socket
  end

  # `BoundedWalk.stuck_roots/1` never raises or waits past its own short timeout, so a guard that
  # does not answer leaves the probe rows and adds none, and never reaches the `{:exit, _}` clause.
  # It reads the guard after the probes, so the rows show the walks stuck once the probes finish.
  defp health_rows do
    rows = Health.check_all()
    rows ++ stuck_walk_rows(BoundedWalk.stuck_roots())
  end

  # Same row shape as `Health.check_all/0`, one row per stuck walk. A root that is a download folder
  # now also says Cinder can refuse imports from it; any other root, such as a library folder
  # `Cinder.Library.Adoption` scans, says only that Cinder can refuse new reads of it.
  defp stuck_walk_rows(%{roots: roots, cap_reached?: cap_reached?}) do
    download_folders = Enum.map(Settings.import_roots(), &Path.expand/1)

    walk_rows =
      roots
      |> Enum.with_index(1)
      |> Enum.map(fn {root, n} ->
        stuck_row(
          "stuck_walk_#{n}",
          gettext_noop("Folder read still running"),
          stuck_walk(root, download_folders)
        )
      end)

    cap_row =
      if cap_reached?,
        do: [stuck_row("stuck_walk_cap", gettext_noop("Folder reads"), :stuck_walk_cap)],
        else: []

    walk_rows ++ cap_row
  end

  defp stuck_walk(root, download_folders) when is_binary(root) do
    if root in download_folders,
      do: {:stuck_walk, :download_folder, root},
      else: {:stuck_walk, :folder, root}
  end

  # `:unknown_root`, a walk a restarted guard took over, and any root that is not a path.
  defp stuck_walk(_root, _download_folders), do: {:stuck_walk, :unknown_root}

  defp stuck_row(id, label, reason),
    do: %{id: id, label: label, adapter: nil, help: nil, status: {:warning, reason}}

  # A per-indexer row of the built-in source (#1657): its label is the indexer's own name, never
  # a msgid, and it shows its detail line for every colour, green included.
  defp indexer_row?(row), do: Map.has_key?(row, :indexer_state)

  # A per-indexer row that waits itself out names its definition code under the wait (#1791).
  defp definition_line(%{indexer_state: state, definition_code: code}),
    do: IndexerStateText.definition_beside(state, code)

  defp definition_line(_row), do: nil

  defp health_label(row) do
    if indexer_row?(row), do: row.label, else: DomainLabels.t(row.label)
  end

  # `{:msgid, label}` is an option label of a setting, which translates; any other adapter is a
  # module's short name, which does not.
  defp health_adapter({:msgid, label}), do: DomainLabels.t(label)
  defp health_adapter(name), do: name

  defp check_disk(socket) do
    if connected?(socket),
      do: start_async(socket, :disk, &Disk.check_all/0),
      else: socket
  end

  defp maintenance_actions do
    [
      %{
        id: "movie-pipeline",
        key: :movie_pipeline,
        label: gettext("Movie pipeline"),
        description: gettext("Advance movie searches, downloads, imports, and upgrades.")
      },
      %{
        id: "tv-pipeline",
        key: :tv_pipeline,
        label: gettext("TV pipeline"),
        description: gettext("Advance monitored TV searches, downloads, and imports.")
      },
      %{
        id: "series-refresh",
        key: :series_refresh,
        label: gettext("Check monitored series for updates"),
        description: gettext("Check TMDB for changes to monitored series and episodes.")
      },
      %{
        id: "subtitle-backfill",
        key: :subtitle_backfill,
        label: gettext("Find missing subtitles"),
        description: gettext("Find missing subtitles for imported movies and episodes.")
      },
      %{
        id: "scan-movies",
        key: :scan_movies,
        label: gettext("Movie library scan"),
        description: gettext("Request a movie-library refresh from the media server.")
      },
      %{
        id: "scan-tv",
        key: :scan_tv,
        label: gettext("TV library scan"),
        description: gettext("Request a TV-library refresh from the media server.")
      }
    ]
  end

  defp run_maintenance(:movie_pipeline), do: Poller.poll()
  defp run_maintenance(:tv_pipeline), do: TvPoller.poll()
  defp run_maintenance(:series_refresh), do: Refresher.poll()
  defp run_maintenance(:subtitle_backfill), do: Sweeper.poll()
  defp run_maintenance(:scan_movies), do: Library.scan(:movies)
  defp run_maintenance(:scan_tv), do: Library.scan(:tv)

  defp finish_maintenance(socket, key, result) do
    socket
    |> assign(:running_maintenance, List.delete(socket.assigns.running_maintenance, key))
    |> assign(:maintenance_results, Map.put(socket.assigns.maintenance_results, key, result))
  end

  defp maintenance_failed(socket, key, reason) do
    Logger.warning("maintenance #{key} failed: #{inspect(reason)}")
    Notifier.notify({:maintenance_failed, key, reason})
    finish_maintenance(socket, key, :error)
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :suffix, :any, default: nil
  attr :icon, :string, required: true

  defp stat_card(assigns) do
    ~H"""
    <div class="flex items-baseline gap-2">
      <.icon name={@icon} class="size-4 shrink-0 self-center text-base-content/70" />
      <span class="text-lg font-semibold tabular-nums">{@value}</span>
      <span class="text-sm text-base-content/70">{@label}</span>
      <span :if={@suffix} class="text-xs text-base-content/70">· {@suffix}</span>
    </div>
    """
  end

  # Below 10% free is flagged with the warning style — a full disk otherwise only shows up when
  # an import already fails with :enospc.
  @disk_warning_threshold 0.10

  attr :kind, :atom, required: true
  attr :status, :any, required: true

  defp disk_card(assigns) do
    ~H"""
    <li
      id={"disk-#{@kind}"}
      class="flex items-center justify-between gap-3 rounded-box border border-base-300 bg-base-200/50 px-4 py-2.5"
    >
      <span class="font-medium">{disk_root_label(@kind)}</span>
      <span :if={match?({:error, _}, @status)} class="text-xs text-error">
        {gettext("Unavailable")}
      </span>
      <span
        :if={match?({:ok, _}, @status)}
        class={["text-sm tabular-nums", low_disk?(@status) && "font-medium text-warning"]}
      >
        {disk_summary(@status)}
      </span>
    </li>
    """
  end

  defp disk_root_label(:movies), do: gettext("Movies")
  defp disk_root_label(:tv), do: gettext("TV")
  defp disk_root_label(:ebook), do: gettext("Ebooks")
  defp disk_root_label(:audiobook), do: gettext("Audiobooks")
  defp disk_root_label(:anime_movies), do: gettext("Anime movies")
  defp disk_root_label(:anime_tv), do: gettext("Anime TV")
  # :database (the DB-volume row) falls through to the capitalize fallback → "Database".
  defp disk_root_label(kind), do: kind |> to_string() |> String.capitalize()

  # The database volume is always monitored; the library roots may not be configured yet. Show
  # the "set a library path" nudge only when no *library* root is present (the caller guards this
  # with is_list/1), so the Database row still renders on a fresh install.
  defp library_root?(disk), do: Enum.any?(disk, &(&1.kind != :database))

  defp low_disk?({:ok, %{free_bytes: free, total_bytes: total}}) when total > 0,
    do: free / total < @disk_warning_threshold

  defp low_disk?(_status), do: false

  defp disk_summary({:ok, %{free_bytes: free, total_bytes: total}}) do
    gettext("%{free} free of %{total}",
      free: humanize_disk_bytes(free),
      total: humanize_disk_bytes(total)
    )
  end

  # Disk sizes routinely reach into the TB range (unlike the movie/episode file sizes
  # `CinderWeb.LiveHelpers.humanize_bytes/1` formats), so this stays a separate, dashboard-local
  # helper rather than growing that one past its deliberate GB ceiling.
  @tb 1_099_511_627_776
  @gb 1_073_741_824
  @mb 1_048_576
  @kb 1_024

  defp humanize_disk_bytes(bytes) when is_integer(bytes) and bytes >= @tb,
    do: "#{Float.round(bytes / @tb, 1)} TB"

  defp humanize_disk_bytes(bytes) when is_integer(bytes) and bytes >= @gb,
    do: "#{Float.round(bytes / @gb, 1)} GB"

  defp humanize_disk_bytes(bytes) when is_integer(bytes) and bytes >= @mb,
    do: "#{Float.round(bytes / @mb, 1)} MB"

  defp humanize_disk_bytes(bytes) when is_integer(bytes) and bytes >= @kb,
    do: "#{Float.round(bytes / @kb, 1)} KB"

  defp humanize_disk_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"

  defp item_title(:book, target, _locale), do: target.work.title
  defp item_title(:grab, %{episodes: [ep | _]}, locale), do: media_title(ep.season.series, locale)
  defp item_title(:grab, grab, _locale), do: grab.release_title || gettext("Unknown series")
  defp item_title(_kind, item, locale), do: media_title(item, locale)

  defp item_reason(:anime_hold, item), do: anime_hold_reason(item.anime_hold_reason)
  defp item_reason(:held, item), do: book_hold_reason(item.hold_reason)
  defp item_reason(:needs_mapping, item), do: mapping_reason(item.mapping_issue)

  defp item_reason(:residual_files, item),
    do: grab_file_hold_reason(length(Catalog.unresolved_grab_files(item)))

  defp item_reason(_, %{failure_reason: reason} = item), do: reason || pipeline_hint(item)
  defp item_reason(_, _), do: nil

  defp activity_path(:book, id), do: ~p"/activity#held-book-#{id}"
  defp activity_path(:series, id), do: ~p"/activity#held-series-#{id}"
  defp activity_path(:grab, id), do: ~p"/activity#grab-#{id}"
  defp activity_path(:movie, id), do: ~p"/activity#movie-#{id}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      pending_count={@pending_count}
      holds_count={@holds_count}
    >
      <.header home class="mb-5">
        {gettext("Household inbox")}
        <:actions>
          <.button navigate={~p"/"} class="px-5">
            <.icon name="hero-plus" class="size-5" />{gettext("New request")}
          </.button>
        </:actions>
      </.header>

      <div class="inbox-columns">
        <div class="min-w-0 space-y-9">
          <section :if={@attention_items != [] or @stats.pending_accounts > 0} id="inbox-attention">
            <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-xl font-semibold">{gettext("Needs attention")}</h2>
              <.link
                :if={@attention_items != []}
                navigate={~p"/activity"}
                class="link link-hover text-sm"
              >
                {gettext("View all")} <.icon name="hero-arrow-right" class="size-3.5" />
              </.link>
            </div>
            <div class="divide-y divide-base-300 rounded-box bg-base-200 px-4">
              <.link
                :for={{kind, item, attention} <- @attention_items}
                id={"attention-#{kind}-#{item.id}"}
                navigate={activity_path(kind, item.id)}
                class="group flex flex-wrap items-center gap-3 py-4"
              >
                <div class="min-w-36 flex-1">
                  <p class="break-words font-medium group-hover:underline">
                    {item_title(kind, item, @locale)}
                  </p>
                  <p
                    :if={reason = item_reason(attention.reason, item)}
                    class="mt-1 line-clamp-2 text-sm text-base-content/70"
                  >
                    {reason}
                  </p>
                </div>
                <.book_state_badge
                  :if={kind == :book}
                  kind={item.media_kind}
                  state={book_badge_state(nil, item.status)}
                />
                <.status_badge :if={kind != :book} kind={kind} status={attention.badge} />
                <.icon name="hero-chevron-right" class="size-4" />
              </.link>
              <.link
                :if={@stats.pending_accounts > 0}
                navigate={~p"/users"}
                class="flex items-center gap-3 py-4 font-medium hover:underline"
              >
                <.icon name="hero-exclamation-circle" class="size-5 text-warning" />
                {gettext("Pending accounts")}
                <span class="ml-auto tabular-nums">{@stats.pending_accounts}</span>
                <.icon name="hero-chevron-right" class="size-4" />
              </.link>
            </div>
          </section>
          <section id="inbox-approvals">
            <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-xl font-semibold">
                {gettext("Pending approvals")}
                <span class="badge badge-sm ml-2 align-middle">{length(@pending)}</span>
              </h2>
              <.link
                navigate={~p"/requests"}
                class="link link-hover inline-flex items-center gap-1 text-sm"
              >
                {gettext("All requests")}<.icon name="hero-arrow-right" class="size-3.5" />
              </.link>
            </div>
            <.empty_state
              :if={@pending == []}
              icon="hero-check-circle"
              title={gettext("Nothing to approve")}
              message={gettext("New requests appear here.")}
            />
            <ul :if={@pending != []} class="divide-y divide-base-300 rounded-box bg-base-200">
              <li :for={r <- @pending} id={"pending-#{r.id}"} class="p-4">
                <div class="flex flex-wrap items-center gap-3">
                  <.thumb_poster poster_path={r.poster_path} title={request_title(r, @locale)} />
                  <div class="min-w-32 flex-1">
                    <p class="truncate font-medium">
                      {request_title(r, @locale)}
                      <span :if={r.year} class="text-base-content/70">({r.year})</span>
                    </p>
                    <p class="truncate text-sm text-base-content/70">{r.user.email}</p>
                    <p
                      :if={audio_pick_label(r.preferred_language)}
                      class="truncate text-sm text-base-content/70"
                    >
                      {gettext("Audio: %{pick}", pick: audio_pick_label(r.preferred_language))}
                    </p>
                  </div>
                  <.status_badge id={"dash-request-status-#{r.id}"} kind={:request} status={r.status} />
                </div>
                <div class="mt-3 flex flex-wrap items-center gap-2">
                  <form
                    :if={Requests.approvable_target?(r)}
                    id={"dashboard-approval-form-#{r.id}"}
                    phx-submit="approve"
                    class="flex min-w-0 flex-wrap items-center gap-2"
                  >
                    <input type="hidden" name="_id" value={r.id} />
                    <label for={"dashboard-approval-profile-#{r.id}"} class="sr-only">
                      {gettext("Confirmed media profile for %{title}",
                        title: request_title(r, @locale)
                      )}
                    </label>
                    <.media_profile_select
                      id={"dashboard-approval-profile-#{r.id}"}
                      name="profile_id"
                      value={default_profile_id(@profiles, r)}
                      profiles={profiles_for(@profiles, r)}
                      include_auto={false}
                      class="select select-sm w-full sm:w-auto"
                    />
                    <.button
                      type="submit"
                      variant="primary"
                      size="sm"
                      phx-disable-with={gettext("Approving…")}
                    >
                      {gettext("Approve")}
                    </.button>
                  </form>
                  <.button
                    :if={@denying != to_string(r.id)}
                    variant="ghost"
                    size="sm"
                    phx-click="start_deny"
                    phx-value-id={r.id}
                  >
                    {gettext("Deny")}
                  </.button>
                  <.deny_form
                    :if={@denying == to_string(r.id)}
                    event="deny"
                    id={r.id}
                    reason_label={gettext("Denial reason")}
                    submit_label={gettext("Confirm deny")}
                    on_cancel="dismiss_deny"
                    class="flex-1"
                  />
                </div>
              </li>
            </ul>
          </section>

          <section>
            <div class="mb-3 flex items-center justify-between">
              <h2 class="text-lg font-semibold">{gettext("Recent activity")}</h2>
              <.link
                navigate={~p"/activity"}
                class="link link-hover inline-flex items-center gap-1 text-sm"
              >
                {gettext("View all")}<.icon name="hero-arrow-right" class="size-3.5" />
              </.link>
            </div>
            <.empty_state
              :if={@recent == []}
              icon="hero-film"
              title={gettext("No activity yet")}
              message={gettext("Request a movie to get started.")}
            />
            <ul :if={@recent != []} class="divide-y divide-base-300 rounded-box bg-base-200 px-4">
              <li
                :for={m <- @recent}
                id={"recent-#{m.id}"}
                class="flex flex-wrap items-center gap-3 py-3"
              >
                <.link
                  navigate={~p"/movies/#{m.id}"}
                  class="min-w-0 flex-1 flex flex-wrap items-center gap-3"
                >
                  <.thumb_poster poster_path={m.poster_path} title={media_title(m, @locale)} />
                  <span class="min-w-28 flex-1 truncate font-medium">
                    {media_title(m, @locale)}
                    <span :if={m.year} class="text-sm text-base-content/70">({m.year})</span>
                  </span>
                  <.status_badge
                    id={"dash-movie-status-#{m.id}"}
                    kind={:movie}
                    status={Attention.classify(m).badge}
                    progress={m.download_progress}
                    speed={m.download_speed}
                    eta={m.download_eta}
                    paused_at={m.download_paused_at}
                  />
                </.link>
                <time
                  datetime={DateTime.to_iso8601(m.updated_at)}
                  class="ml-auto whitespace-nowrap text-xs tabular-nums text-base-content/70"
                >
                  {format_date(m.updated_at)}
                </time>
              </li>
            </ul>
          </section>
          <section>
            <h2 class="mb-3 text-lg font-semibold">{gettext("Pipeline at a glance.")}</h2>
            <div class="flex flex-col gap-3 rounded-box border border-base-300 bg-base-200/50 p-4 sm:flex-row sm:flex-wrap sm:items-center sm:gap-x-8">
              <.stat_card
                label={gettext("Movies available")}
                value={@stats.movies_available}
                suffix={gettext("of %{count} total", count: @stats.movies_total)}
                icon="hero-film"
              />
              <.stat_card
                label={gettext("In pipeline")}
                value={@stats.in_pipeline}
                suffix={
                  @stats.needs_attention > 0 &&
                    ngettext(
                      "%{count} movie needs attention",
                      "%{count} movies need attention",
                      @stats.needs_attention
                    )
                }
                icon="hero-arrow-path"
              />
              <.stat_card
                label={gettext("TV wanted")}
                value={@stats.tv_wanted}
                suffix={gettext("%{count} series", count: @stats.series_total)}
                icon="hero-tv"
              />
              <.stat_card
                label={gettext("Pending requests")}
                value={length(@pending)}
                suffix={
                  @stats.downloading > 0 && gettext("%{count} downloading", count: @stats.downloading)
                }
                icon="hero-inbox-arrow-down"
              />
              <.link navigate={~p"/users"} class="contents">
                <.stat_card
                  label={gettext("Pending accounts")}
                  value={@stats.pending_accounts}
                  icon="hero-user-plus"
                />
              </.link>
            </div>
          </section>
        </div>
        <div class="min-w-0 space-y-8">
          <section :if={@available != []} id="available-movies">
            <h2 class="mb-4 text-xl font-semibold">{gettext("Available movies")}</h2>
            <div class="grid grid-cols-2 gap-4 sm:grid-cols-4 lg:grid-cols-2">
              <.link :for={m <- @available} id={"available-#{m.id}"} navigate={~p"/movies/#{m.id}"}>
                <.media_card
                  title={media_title(m, @locale)}
                  year={m.year}
                  poster_path={m.poster_path}
                />
              </.link>
            </div>
          </section>
          <section>
            <div class="mb-3 flex items-center justify-between">
              <h2 class="text-lg font-semibold">{gettext("Service health")}</h2>
              <.button
                variant="ghost"
                size="sm"
                phx-click="recheck_health"
                phx-disable-with={gettext("Checking…")}
                aria-label={gettext("Recheck service health")}
              >
                {gettext("Recheck")}
              </.button>
            </div>
            <.spinner :if={@health_loading?} label={gettext("Checking services…")} />
            <ul
              :if={not @health_loading?}
              id="dashboard-health"
              phx-update="stream"
              class="w-full divide-y divide-base-300 overflow-hidden rounded-box border border-base-300 bg-base-200"
            >
              <li
                :for={{dom_id, h} <- @streams.health}
                id={dom_id}
                class={[
                  "flex items-center justify-between gap-3 py-2.5 pr-4",
                  if(indexer_row?(h), do: "pl-8", else: "pl-4")
                ]}
              >
                <div class="min-w-0">
                  <span>{health_label(h)}</span>
                  <span :if={h.adapter} class="text-sm text-base-content/70">
                    ({health_adapter(h.adapter)})
                  </span>
                  <p
                    :if={indexer_row?(h) and h.status == :ok}
                    class="text-xs text-success break-words"
                  >
                    {IndexerStateText.detail(h.indexer_state, h.checked_at)}
                  </p>
                  <p
                    :if={h.help}
                    id={"dash-health-help-#{h.id}"}
                    class="text-xs text-base-content/70 break-words"
                  >
                    {DomainLabels.t(h.help)}
                  </p>
                  <p :if={match?({:error, _}, h.status)} class="text-xs text-error break-words">
                    {health_reason(elem(h.status, 1))}
                  </p>
                  <p
                    :if={match?({:warning, _}, h.status)}
                    class="text-xs text-warning break-words"
                  >
                    {health_reason(elem(h.status, 1))}
                  </p>
                  <p
                    :if={definition_line(h)}
                    id={"dash-health-definition-#{h.id}"}
                    class="text-xs text-warning break-words"
                  >
                    {definition_line(h)}
                  </p>
                </div>
                <.status_badge
                  id={"dash-health-status-#{h.id}"}
                  kind={:health}
                  status={h.status}
                />
              </li>
            </ul>
          </section>

          <section>
            <h2 class="mb-3 text-lg font-semibold">{gettext("Disk space")}</h2>
            <.spinner :if={@disk == :loading} label={gettext("Checking disk space…")} />
            <p :if={@disk == :error} class="text-sm text-error">
              {gettext("Couldn't check disk space.")}
            </p>
            <ul :if={is_list(@disk) and @disk != []} id="dashboard-disk" class="space-y-2">
              <.disk_card :for={d <- @disk} kind={d.kind} status={d.status} />
            </ul>
            <p
              :if={is_list(@disk) and not library_root?(@disk)}
              class="mt-2 text-sm text-base-content/70"
            >
              {gettext("No library paths configured")} · {gettext(
                "Set a library path in Settings to see free space here."
              )}
            </p>
          </section>
        </div>
      </div>
      <section class="mt-8">
        <div class="mb-3">
          <h2 class="text-lg font-semibold">{gettext("Run maintenance")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext("Run a background pass now without changing its schedule.")}
          </p>
        </div>
        <ul class="grid grid-cols-1 gap-3 sm:grid-cols-2 xl:grid-cols-3">
          <li
            :for={action <- @maintenance_actions}
            class="flex items-center justify-between gap-4 rounded-box border border-base-300 bg-base-200/50 p-4"
          >
            <div class="min-w-0">
              <p class="font-medium">{action.label}</p>
              <p class="text-sm text-base-content/70">{action.description}</p>
              <p
                :if={Map.get(@maintenance_results, action.key)}
                id={"maintenance-result-#{action.id}"}
                role="status"
                aria-live="polite"
                class={[
                  "mt-1 text-xs font-medium",
                  Map.get(@maintenance_results, action.key) == :ok && "text-success",
                  Map.get(@maintenance_results, action.key) == :error && "text-error"
                ]}
              >
                {if Map.get(@maintenance_results, action.key) == :ok,
                  do: gettext("Completed"),
                  else: gettext("Failed")}
              </p>
            </div>
            <.button
              id={"maintenance-#{action.id}"}
              variant="neutral"
              size="sm"
              phx-click="run_maintenance"
              phx-value-action={action.id}
              disabled={action.key in @running_maintenance}
              aria-label={
                if action.key in @running_maintenance,
                  do: gettext("Running: %{action}", action: action.label),
                  else: gettext("Run now: %{action}", action: action.label)
              }
            >
              {if action.key in @running_maintenance, do: gettext("Running…"), else: gettext("Run")}
            </.button>
          </li>
        </ul>
      </section>
    </Layouts.app>
    """
  end
end
