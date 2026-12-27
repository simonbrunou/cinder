defmodule CinderWeb.ActivityLive do
  @moduledoc """
  Admin live activity at `/activity`: the movie pipeline (live operation progress — each row links to
  `/movies/:id` for management) and in-flight TV downloads (grabs, delete-with-confirm),
  newest first — as cards, so it reflows cleanly on a phone. Merges the old `/status` and
  `/grabs` pages. Terminal-done movies (`:available`/`:cancelled`) drop off the pipeline —
  they live in `/library`; only in-flight or parked-needing-retry movies stay here.
  Delete routes through `Catalog.cancel_grab/1` (which also removes the tracked client
  download, so the freed episodes' re-grab doesn't collide with it). A mapping hold shows its
  reason inline and offers Retry import (`Catalog.retry_grab_mapping/1`, resolves next poller
  tick) or Discard (the state-guarded `Catalog.cancel_mapping_grab/1`); verification holds reuse
  the regular durable cancel path and add a guarded retry plus a confirmed, audited "Import
  anyway" (`Catalog.import_grab_anyway/2`). Titles held at search time on
  unsatisfiable Anime preferences (`anime_hold_reason`) show a "Needs preferences" badge with
  the reason — movies in the pipeline list, series in their own section (a held series has no
  movie row or grab to hang the badge on). Only the operator clears such a hold, so each row
  links to its fix (`Attention`'s `fix`): the title's Audio row on its detail page, or the
  Subtitles group in Settings; saving that fix lifts the hold at once. Book targets that need
  attention (`Books.list_attention_targets/0`: held e-books and audiobooks) get their own section
  with their hold reason in words, a link to `/books/:id`, and the Retry
  (`Books.retry_target/1`) and Clear blocklist (`Books.clear_blocklist/1`) buttons their
  classification offers; Clear blocklist shows only while the target has a blocked release, as on
  `/books/:id`. Live via the `movies`, `series` and `book_targets` topics. The "Background sweeps"
  section is the exception — a point-in-time snapshot read once at mount (its `last_run`/`next_run`
  values go stale until the page is reloaded), since a 12h sweep is rarely caught mid-run.
  """
  use CinderWeb, :live_view

  import CinderWeb.BookComponents, only: [book_state_badge: 1]
  import CinderWeb.LiveHelpers

  alias Cinder.Books
  alias Cinder.Books.BookTarget
  alias Cinder.Catalog
  alias Cinder.Catalog.{Attention, Episode, Movie, MovieLifecycle, Series}
  alias Cinder.Catalog.UpgradeHunter
  alias Cinder.Download.TvPoller
  alias Cinder.Subtitles.Sync.Worker

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Catalog.subscribe()
      Catalog.subscribe_series()
      Books.subscribe_targets()
      Worker.subscribe()
    end

    grabs = Catalog.list_grabs()

    {:ok,
     socket
     |> assign(
       movies: Enum.filter(Attention.activity_movie_candidates(), &listed?/1),
       grabs: grabs,
       grab_file_forms: grab_file_forms(grabs),
       grab_file_errors: %{},
       held_series: sort_held_series(Catalog.list_anime_held_series(), socket.assigns.locale),
       jobs: Cinder.Jobs.statuses(),
       subtitle_sync: Worker.status(),
       confirming: nil
     )
     |> stream_configure(:held_books, dom_id: &"held-book-#{&1.id}")
     |> refresh_held_books()}
  end

  @impl true
  def handle_info({:movie_updated, movie}, socket) do
    movies =
      if listed?(movie),
        do: upsert_by_id(socket.assigns.movies, movie),
        else: Enum.reject(socket.assigns.movies, &(&1.id == movie.id))

    {:noreply, assign(socket, movies: movies)}
  end

  def handle_info({:movie_created, movie}, socket) do
    {:noreply, assign(socket, movies: upsert_by_id(socket.assigns.movies, movie))}
  end

  def handle_info({:movie_deleted, id}, socket),
    do: {:noreply, assign(socket, movies: Enum.reject(socket.assigns.movies, &(&1.id == id)))}

  def handle_info({:series_updated, _id}, socket) do
    {:noreply,
     socket
     |> refresh_grabs()
     |> assign(
       held_series: sort_held_series(Catalog.list_anime_held_series(), socket.assigns.locale)
     )}
  end

  def handle_info({:series_deleted, _id}, socket) do
    {:noreply,
     socket
     |> refresh_grabs()
     |> assign(
       held_series: sort_held_series(Catalog.list_anime_held_series(), socket.assigns.locale)
     )}
  end

  # Every book target status change (a hold, a retry, an import) re-reads the held list. The
  # topic's grab progress ticks change no target's phase and fall through to the catch-all.
  def handle_info({:book_target_updated, _target}, socket),
    do: {:noreply, refresh_held_books(socket)}

  def handle_info({:subtitle_sync_status, status}, socket),
    do: {:noreply, assign(socket, subtitle_sync: status)}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_event("enqueue_subtitle_library", _params, socket) do
    Worker.enqueue_library()
    {:noreply, put_flash(socket, :info, gettext("Subtitle library analysis queued."))}
  end

  def handle_event("ask_delete", %{"id" => id}, socket),
    do: {:noreply, assign(socket, confirming: id)}

  def handle_event("ask_cancel_mapping", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, assign(socket, confirming: "mapping:#{id}")}

  def handle_event("ask_import_anyway", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, assign(socket, confirming: "import:#{id}")}

  def handle_event("dismiss_confirm", _params, socket),
    do: {:noreply, assign(socket, confirming: nil)}

  def handle_event("confirm_delete", %{"id" => id}, socket) do
    # cancel_grab also removes the tracked client download — a bare row delete would
    # leave it running, colliding with the freed episodes' re-grab. Re-read the row
    # first: a snapshot grab may have finished importing while the confirm sat open,
    # and cancelling THAT would remove a completed torrent (killing seeding) for nothing.
    {level, msg} =
      with %{} = snapshot <- find_by_id(socket.assigns.grabs, id),
           %{} = grab <- Catalog.get_grab(snapshot.id) do
        case Catalog.cancel_grab(grab) do
          {:ok, _} -> {:info, gettext("Download deleted.")}
          _ -> {:error, gettext("Couldn't delete the download.")}
        end
      else
        nil -> {:error, gettext("That download is already gone.")}
      end

    {:noreply,
     socket
     |> assign(confirming: nil)
     |> refresh_grabs()
     |> put_flash(level, msg)}
  end

  def handle_event("confirm_cancel_mapping", %{"id" => id}, socket) do
    {level, msg} =
      with %{} = grab <- find_by_id(socket.assigns.grabs, id),
           {:ok, _deleted} <- Catalog.cancel_mapping_grab(grab) do
        {:info, gettext("Download deleted.")}
      else
        _ -> {:error, gettext("The download could not be cancelled.")}
      end

    {:noreply,
     socket
     |> assign(confirming: nil)
     |> refresh_grabs()
     |> put_flash(level, msg)}
  end

  def handle_event("retry_verification", %{"id" => id}, socket) when is_binary(id) do
    {level, msg} =
      with {id, ""} <- Integer.parse(id),
           %{} = grab <- Catalog.get_grab(id),
           {:ok, _retried} <- Catalog.retry_grab_verification(grab) do
        {:info, gettext("Verification will retry shortly.")}
      else
        _ -> {:error, gettext("The verification could not be retried.")}
      end

    {:noreply,
     socket
     |> refresh_grabs()
     |> put_flash(level, msg)}
  end

  def handle_event("confirm_import_anyway", %{"id" => id}, socket) when is_binary(id) do
    {level, msg} =
      with {id, ""} <- Integer.parse(id),
           %{} = grab <- Catalog.get_grab(id),
           {:ok, _released} <-
             Catalog.import_grab_anyway(grab, socket.assigns.current_scope.user) do
        {:info, gettext("Import will run shortly without the checks that could not be run.")}
      else
        _ -> {:error, gettext("The download is no longer held for verification.")}
      end

    {:noreply,
     socket
     |> assign(confirming: nil)
     |> refresh_grabs()
     |> put_flash(level, msg)}
  end

  def handle_event("retry_mapping", %{"id" => id}, socket) when is_binary(id) do
    {level, msg} =
      with {id, ""} <- Integer.parse(id),
           %{} = grab <- Catalog.get_grab(id),
           {:ok, _retried} <- Catalog.retry_grab_mapping(grab) do
        {:info, gettext("Import will retry shortly.")}
      else
        _ -> {:error, gettext("The import could not be retried.")}
      end

    {:noreply,
     socket
     |> refresh_grabs()
     |> put_flash(level, msg)}
  end

  def handle_event("retry", %{"id" => id}, socket) when is_binary(id) do
    socket =
      with {_id, ""} <- Integer.parse(id),
           %{} = movie <- find_by_id(socket.assigns.movies, id) do
        case MovieLifecycle.retry(movie) do
          {:error, _} ->
            put_flash(socket, :error, gettext("Couldn't retry: that movie has already moved on."))

          _ ->
            socket
        end
      else
        _ -> put_flash(socket, :error, gettext("Couldn't retry that movie."))
      end

    {:noreply, socket}
  end

  # A held book's Retry and Clear blocklist re-read the target, so each guard sees its current
  # status, and answer a refusal with the flash `/books/:id` shows for it.
  def handle_event("retry_book_target", %{"target_id" => raw_id}, socket)
      when is_binary(raw_id) do
    socket =
      with {id, ""} <- Integer.parse(raw_id),
           %BookTarget{} = target <- Books.get_target(id),
           {:ok, _retried} <- Books.retry_target(target) do
        socket
      else
        _refused ->
          put_flash(socket, :error, gettext("Couldn't retry this target. Try again."))
      end

    {:noreply, refresh_held_books(socket)}
  end

  # `Books.clear_blocklist/1` broadcasts nothing, so this view re-reads the list itself.
  def handle_event("clear_book_blocklist", %{"target_id" => raw_id}, socket)
      when is_binary(raw_id) do
    with {id, ""} <- Integer.parse(raw_id),
         %BookTarget{} = target <- Books.get_target(id) do
      case Books.clear_blocklist(target) do
        :ok ->
          {:noreply, refresh_held_books(socket)}

        {:error, :not_held} ->
          {:noreply,
           socket
           |> refresh_held_books()
           |> put_flash(:error, gettext("This target is no longer held, so its blocklist stays."))}
      end
    else
      _invalid -> {:noreply, socket}
    end
  end

  def handle_event("resolve_grab_file", %{"resolution" => params}, socket)
      when is_map(params) do
    with {:ok, file_id} <- positive_id(params["grab_file_id"]),
         {:ok, episode_id} <- positive_id(params["episode_id"]),
         {:ok, decision} <- grab_file_decision(params["decision"]),
         {:ok, _state, _file} <- TvPoller.resolve_grab_file(file_id, episode_id, decision) do
      {:noreply,
       socket
       |> assign(grab_file_errors: Map.delete(socket.assigns.grab_file_errors, file_id))
       |> refresh_grabs()
       |> put_flash(:info, gettext("File decision saved."))}
    else
      {:error, reason} ->
        {:noreply, put_grab_file_error(socket, params["grab_file_id"], reason)}
    end
  end

  # Discard is irreversible — the row can only be decided once, and once the last file is
  # decided the grab closes, deletes its files rows and lets source cleanup remove the payload.
  # So it asks first, like every other destructive action here.
  def handle_event("ask_discard_file", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, assign(socket, confirming: "file:#{id}")}

  def handle_event("ask_discard_files", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, assign(socket, confirming: "files:#{id}")}

  def handle_event("confirm_discard_file", %{"id" => id}, socket) when is_binary(id) do
    socket = assign(socket, confirming: nil)

    case positive_id(id) do
      {:ok, file_id} -> {:noreply, discard_grab_files(socket, [file_id])}
      {:error, _reason} -> {:noreply, socket}
    end
  end

  def handle_event("confirm_discard_files", %{"id" => id}, socket) when is_binary(id) do
    file_ids =
      case find_by_id(socket.assigns.grabs, id) do
        nil -> []
        grab -> Enum.map(Catalog.unresolved_grab_files(grab), & &1.id)
      end

    {:noreply, socket |> assign(confirming: nil) |> discard_grab_files(file_ids)}
  end

  def handle_event("hold_grab_file", %{"id" => id}, socket) when is_binary(id) do
    case positive_id(id) do
      {:ok, file_id} ->
        {:noreply,
         socket
         |> assign(grab_file_errors: Map.delete(socket.assigns.grab_file_errors, file_id))
         |> put_flash(:info, gettext("Held. Source cleanup remains blocked."))}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  # Client-controlled payloads — ignore anything unmatched rather than crash.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Bulk Discard is per-file on purpose: each id is re-read and claimed inside the Catalog, so a
  # stale snapshot id is an idempotent no-op rather than a failure, and the guarded close is
  # attempted after every decision — it only lands once the last undecided file is gone.
  #
  # A confirmation sits open for as long as the operator takes, so by the time it fires the rows
  # may already be decided (:noop) or gone. Report on what actually landed, not on the absence of
  # errors: claiming "saved" for a click that decided nothing is how an operator comes to believe
  # a residual hold was cleared when it wasn't.
  defp discard_grab_files(socket, file_ids) do
    results = Enum.map(file_ids, &{&1, TvPoller.discard_grab_file(&1)})

    errors =
      for {file_id, {:error, reason}} <- results,
          into: %{},
          do: {file_id, grab_file_error(reason)}

    socket =
      socket
      |> assign(
        grab_file_errors:
          socket.assigns.grab_file_errors |> Map.drop(file_ids) |> Map.merge(errors)
      )
      |> refresh_grabs()

    cond do
      Enum.any?(results, &match?({_, {:ok, :decided, _}}, &1)) ->
        put_flash(socket, :info, gettext("File decision saved."))

      errors == %{} ->
        put_flash(socket, :error, gettext("Those files were already decided."))

      # The rows are gone, so refresh_grabs/1 has just pruned their inline errors — say it here or
      # the click reports nothing at all.
      Enum.all?(results, &match?({_, {:error, :grab_file_not_found}}, &1)) ->
        put_flash(socket, :error, gettext("That download is already gone."))

      true ->
        socket
    end
  end

  # Idle movies (`:available`, `:cancelled`) live in /library; every other phase stays listed here.
  defp listed?(movie), do: Attention.classify(movie).phase != :idle

  defp refresh_grabs(socket) do
    grabs = Catalog.list_grabs()
    unresolved_ids = for g <- grabs, f <- Catalog.unresolved_grab_files(g), do: f.id

    assign(socket,
      grabs: grabs,
      grab_file_forms: grab_file_forms(grabs),
      grab_file_errors: Map.take(socket.assigns.grab_file_errors, unresolved_ids)
    )
  end

  defp grab_file_forms(grabs) do
    for grab <- grabs,
        file <- Catalog.unresolved_grab_files(grab),
        into: %{} do
      params = %{"grab_file_id" => to_string(file.id), "episode_id" => ""}
      {file.id, to_form(params, as: :resolution)}
    end
  end

  defp positive_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> {:ok, id}
      _invalid -> {:error, :invalid_selection}
    end
  end

  defp positive_id(_value), do: {:error, :invalid_selection}

  defp grab_file_decision("fold"), do: {:ok, :fold}
  defp grab_file_decision("part"), do: {:ok, :part}
  defp grab_file_decision(_decision), do: {:error, :invalid_selection}

  defp put_grab_file_error(socket, file_id, reason) do
    case positive_id(file_id) do
      {:ok, file_id} ->
        assign(
          socket,
          grab_file_errors:
            Map.put(socket.assigns.grab_file_errors, file_id, grab_file_error(reason))
        )

      {:error, _reason} ->
        socket
    end
  end

  defp grab_file_error(:invalid_selection),
    do: gettext("Select a TMDB episode before choosing Fold or Keep as part.")

  defp grab_file_error(:episode_not_in_grab),
    do: gettext("That episode is no longer available for this download.")

  defp grab_file_error(_reason),
    do: gettext("The file could not be resolved and remains held.")

  defp episode_options(grab, locale) do
    grab.episodes
    |> Enum.sort_by(&{&1.season.season_number, &1.episode_number})
    |> Enum.map(&{episode_option(&1, locale), &1.id})
  end

  defp episode_option(%Episode{} = episode, locale) do
    code = Episode.code(episode.season.season_number, episode.episode_number)
    title = Catalog.localized_title(episode, locale)

    cond do
      title not in [nil, ""] and is_integer(episode.tmdb_episode_id) ->
        gettext("%{code}: %{title} (TMDB %{id})",
          code: code,
          title: title,
          id: episode.tmdb_episode_id
        )

      title not in [nil, ""] ->
        gettext("%{code}: %{title}", code: code, title: title)

      is_integer(episode.tmdb_episode_id) ->
        gettext("%{code} (TMDB %{id})", code: code, id: episode.tmdb_episode_id)

      true ->
        code
    end
  end

  defp grab_file_evidence(%{source: source, scheme: scheme, canonical_value: value})
       when is_binary(source) and is_binary(scheme) and is_binary(value),
       do:
         gettext("Provider coordinate: %{source} %{scheme} %{value}",
           source: String.upcase(source),
           scheme: scheme,
           value: value
         )

  defp grab_file_evidence(_file), do: gettext("No provider coordinate was found.")

  defp series_title(%{episodes: [ep | _]}, locale), do: media_title(ep.season.series, locale)
  defp series_title(_grab, _locale), do: gettext("Unknown series")

  # Where the operator makes an attention fix (`Attention.fix`): the title's Audio row on its detail
  # page, or the Subtitles group in Settings, opened.
  defp fix_path(:detail_page, %Movie{id: id}), do: ~p"/movies/#{id}" <> "#movie-language-form"

  defp fix_path(:detail_page, %Series{id: id}),
    do: ~p"/series/#{id}" <> "#series-detail-language-form"

  defp fix_path(:subtitle_settings, _title),
    do: ~p"/settings?#{[group: :subtitles]}" <> "#settings-group-subtitles"

  defp fix_label(:detail_page), do: gettext("Fix on detail page")
  defp fix_label(:subtitle_settings), do: gettext("Fix in Settings")

  # The visible label first, then the title: one row's link reads apart from the next.
  defp fix_aria_label(:detail_page, title),
    do: gettext("Fix on detail page: %{title}", title: title)

  defp fix_aria_label(:subtitle_settings, title),
    do: gettext("Fix in Settings: %{title}", title: title)

  # A stream, reset on every re-read. Sorted by folded work title, then kind, so a work's e-book
  # and audiobook sit together. Each row carries whether its target has a blocked release, which
  # decides whether its Clear blocklist button shows.
  defp refresh_held_books(socket) do
    held =
      Enum.sort_by(Books.list_attention_targets(), fn {target, _attention} ->
        {fold_title(target.work.title), target.media_kind}
      end)

    blocklists =
      held
      |> Enum.map(fn {target, _} -> target.id end)
      |> Books.blocked_release_titles_by_target_ids()

    rows =
      for {target, attention} <- held do
        %{
          id: target.id,
          target: target,
          attention: attention,
          blocked?: Map.get(blocklists, target.id, []) != []
        }
      end

    socket
    |> assign(held_books_count: length(rows))
    |> stream(:held_books, rows, reset: true)
  end

  # The work title and its kind: a work's two targets share a title.
  defp book_label(%BookTarget{media_kind: :ebook, work: work}),
    do: gettext("%{title} (eBook)", title: work.title)

  defp book_label(%BookTarget{media_kind: :audiobook, work: work}),
    do: gettext("%{title} (audiobook)", title: work.title)

  # SQL-ordered by canonical title (`Catalog.list_anime_held_series/0`); re-sort here by the
  # folded LOCALIZED title so FR display order is alphabetical in that locale too.
  defp sort_held_series(series, locale),
    do: Enum.sort_by(series, &fold_title(media_title(&1, locale)))

  # Human label for a background sweep module (Cinder.Jobs).
  defp job_label(Cinder.Catalog.Refresher), do: gettext("Series metadata refresh")
  defp job_label(Cinder.Catalog.Rehunter), do: gettext("Try failed title searches again")
  defp job_label(Cinder.Catalog.UpgradeHunter), do: gettext("Look for better-quality releases")
  defp job_label(Cinder.Download.Cleaner), do: gettext("Remove unneeded partial downloads")
  defp job_label(Cinder.DatabaseBackup), do: gettext("Back up the database")
  defp job_label(Cinder.Subtitles.Sweeper), do: gettext("Find missing subtitles")
  defp job_label(Cinder.Requests.WatchlistSync), do: gettext("Plex watchlist sync")
  defp job_label(Cinder.Indexers.Definitions.Updater), do: gettext("Update indexer definitions")
  defp job_label(module), do: module |> Module.split() |> List.last()

  # A sweep with an operator switch reports it, so a disabled one can't advertise a schedule it
  # will never run on. Only the upgrade hunt is switchable from /settings; the rest always run.
  defp job_enabled?(UpgradeHunter), do: UpgradeHunter.enabled?()
  defp job_enabled?(_module), do: true

  # Coarse relative times for the slow sweeps (they run hours apart — minute precision is plenty).
  defp last_run(nil), do: gettext("not yet")
  defp last_run(at), do: gettext("%{ago} ago", ago: coarse(DateTime.diff(DateTime.utc_now(), at)))

  # A sweep whose status holds the time of the pass it armed shows that time: the subtitle sweep
  # once it has armed one (#2130). Otherwise a sweep with no last run is "on schedule", and any
  # other is due one interval after its last run.
  defp next_run(%{next_run_at: %DateTime{} = at}), do: due_label(at)
  defp next_run(%{last_run_at: nil}), do: gettext("on schedule")

  defp next_run(%{last_run_at: at, interval: interval}),
    do: due_label(DateTime.add(at, interval, :millisecond))

  defp due_label(due) do
    case DateTime.diff(due, DateTime.utc_now()) do
      secs when secs <= 0 -> gettext("due now")
      secs -> gettext("in %{time}", time: coarse(secs))
    end
  end

  defp coarse(secs) when secs < 3600, do: gettext("%{n}m", n: max(div(secs, 60), 1))
  defp coarse(secs) when secs < 86_400, do: gettext("%{n}h", n: div(secs, 3600))
  defp coarse(secs), do: gettext("%{n}d", n: div(secs, 86_400))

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
      <.header>
        {gettext("Activity")}
        <:subtitle>{gettext("Live pipeline and in-flight downloads.")}</:subtitle>
      </.header>

      <section class="mt-2">
        <h2 class="pb-3 text-lg font-semibold">{gettext("Movie pipeline")}</h2>
        <.empty_state
          :if={@movies == []}
          icon="hero-film"
          title={gettext("No movies yet")}
          message={gettext("Requested movies move through here.")}
        />
        <ul :if={@movies != []} id="activity-movies" class="space-y-2">
          <li
            :for={m <- @movies}
            id={"movie-#{m.id}"}
            class="card bg-base-200 p-3 flex flex-row flex-wrap items-center gap-3"
          >
            <% attention = Attention.classify(m) %>
            <.link
              navigate={~p"/movies/#{m.id}"}
              class="link link-hover w-full truncate sm:w-auto sm:min-w-0 sm:flex-1"
            >
              {media_title(m, @locale)}<span :if={m.year} class="text-base-content/70"> ({m.year})</span>
            </.link>
            <.status_badge
              id={"activity-movie-status-#{m.id}"}
              kind={:movie}
              status={attention.badge}
              progress={m.download_progress}
              speed={m.download_speed}
              eta={m.download_eta}
              paused_at={m.download_paused_at}
            />
            <p
              :if={attention.reason == :anime_hold}
              id={"movie-#{m.id}-hold-reason"}
              class="w-full text-sm text-base-content/70"
            >
              {anime_hold_reason(m.anime_hold_reason)}
            </p>
            <p
              :if={attention.reason != :anime_hold and pipeline_hint(m)}
              id={"movie-#{m.id}-hint"}
              class="w-full text-sm text-base-content/70"
            >
              {m.failure_reason || pipeline_hint(m)}
            </p>
            <.button
              :if={:retry in attention.actions}
              id={"retry-movie-#{m.id}"}
              size="sm"
              phx-click="retry"
              phx-value-id={m.id}
              phx-disable-with={gettext("Retrying…")}
            >
              {gettext("Retry")}
            </.button>
            <.button
              :if={attention.fix}
              id={"movie-#{m.id}-fix"}
              navigate={fix_path(attention.fix, m)}
              size="sm"
              aria-label={fix_aria_label(attention.fix, media_title(m, @locale))}
            >
              {fix_label(attention.fix)}
            </.button>
          </li>
        </ul>
      </section>

      <section :if={@held_series != []} class="mt-10">
        <h2 class="pb-3 text-lg font-semibold">{gettext("Held series")}</h2>
        <p class="pb-3 text-sm text-base-content/70">
          {gettext(
            "These series are skipped by the search sweep until their Anime preferences can be satisfied. Making the change each one names lifts its hold at once."
          )}
        </p>
        <ul id="activity-held-series" class="space-y-2">
          <li
            :for={s <- @held_series}
            id={"held-series-#{s.id}"}
            class="card bg-base-200 p-3 flex flex-row flex-wrap items-center gap-3"
          >
            <.link
              navigate={~p"/series/#{s.id}"}
              class="link link-hover w-full truncate sm:w-auto sm:min-w-0 sm:flex-1"
            >
              {media_title(s, @locale)}<span :if={s.year} class="text-base-content/70"> ({s.year})</span>
            </.link>
            <% attention = Attention.classify(s) %>
            <.status_badge kind={:series} status={attention.badge} />
            <p
              id={"held-series-#{s.id}-reason"}
              class="w-full text-sm text-base-content/70"
            >
              {anime_hold_reason(s.anime_hold_reason)}
            </p>
            <.button
              :if={attention.fix}
              id={"held-series-#{s.id}-fix"}
              navigate={fix_path(attention.fix, s)}
              size="sm"
              aria-label={fix_aria_label(attention.fix, media_title(s, @locale))}
            >
              {fix_label(attention.fix)}
            </.button>
          </li>
        </ul>
      </section>

      <section :if={@held_books_count > 0} class="mt-10">
        <h2 class="pb-3 text-lg font-semibold">{gettext("Held books")}</h2>
        <p class="pb-3 text-sm text-base-content/70">
          {gettext(
            "Cinder stopped on these books until you act. Retry makes a book wanted again and keeps its failed releases blocked; Clear blocklist lets a later search offer them again."
          )}
        </p>
        <ul id="activity-held-books" phx-update="stream" class="space-y-2">
          <li
            :for={{dom_id, %{target: t, attention: attention} = row} <- @streams.held_books}
            id={dom_id}
            class="card bg-base-200 p-3 flex flex-row flex-wrap items-center gap-3"
          >
            <.link
              navigate={~p"/books/#{t.work_id}"}
              aria-label={book_label(t)}
              class="link link-hover w-full truncate sm:w-auto sm:min-w-0 sm:flex-1"
            >
              {t.work.title}
            </.link>
            <.book_state_badge
              id={"held-book-#{t.id}-state"}
              kind={t.media_kind}
              state={book_badge_state(nil, t.status)}
            />
            <p
              :if={attention.reason == :held and t.hold_reason}
              id={"held-book-#{t.id}-reason"}
              class="w-full text-sm text-base-content/70"
            >
              {book_hold_reason(t.hold_reason)}
            </p>
            <.button
              :if={:retry in attention.actions}
              id={"retry-book-#{t.id}"}
              size="sm"
              phx-click="retry_book_target"
              phx-value-target_id={t.id}
              phx-disable-with={gettext("Retrying…")}
              aria-label={gettext("Retry: %{title}", title: book_label(t))}
            >
              {gettext("Retry")}
            </.button>
            <.button
              :if={:clear_blocklist in attention.actions and row.blocked?}
              id={"clear-book-blocklist-#{t.id}"}
              variant="ghost"
              size="sm"
              phx-click="clear_book_blocklist"
              phx-value-target_id={t.id}
              aria-label={gettext("Clear blocklist: %{title}", title: book_label(t))}
            >
              {gettext("Clear blocklist")}
            </.button>
          </li>
        </ul>
      </section>

      <section class="mt-10">
        <h2 class="pb-3 text-lg font-semibold">{gettext("Downloads")}</h2>
        <.empty_state
          :if={@grabs == []}
          icon="hero-arrow-down-tray"
          title={gettext("No active downloads")}
          message={gettext("In-flight TV downloads show here.")}
        />
        <ul :if={@grabs != []} id="activity-grabs" class="space-y-3">
          <li :for={g <- @grabs} id={"grab-#{g.id}"} class="rounded-box bg-base-200/50 p-4">
            <% attention = Attention.classify(g) %>
            <div class="flex flex-wrap items-center gap-2">
              <span class="min-w-0 break-words font-semibold">{series_title(g, @locale)}</span>
              <.status_badge
                id={"activity-grab-status-#{g.id}"}
                kind={:grab}
                status={attention.badge}
                progress={g.download_progress}
                speed={g.download_speed}
                eta={g.download_eta}
                paused_at={g.download_paused_at}
              />
              <span class="text-xs text-base-content/70">{g.download_protocol}</span>
              <span class="min-w-0 truncate text-xs text-base-content/70">{g.download_id}</span>
              <.button
                :if={:retry_mapping in attention.actions}
                id={"retry-mapping-grab-#{g.id}"}
                type="button"
                size="xs"
                phx-click="retry_mapping"
                phx-value-id={g.id}
              >
                {gettext("Retry import")}
              </.button>
              <.button
                :if={:discard in attention.actions}
                id={"ask-cancel-mapping-grab-#{g.id}"}
                type="button"
                variant="danger"
                size="sm"
                class="ml-auto"
                phx-click="ask_cancel_mapping"
                phx-value-id={g.id}
              >
                {gettext("Discard")}
              </.button>
              <.button
                :if={:retry_verification in attention.actions}
                id={"retry-verification-grab-#{g.id}"}
                type="button"
                size="xs"
                phx-click="retry_verification"
                phx-value-id={g.id}
              >
                {gettext("Retry verification")}
              </.button>
              <.button
                :if={:import_anyway in attention.actions}
                id={"import-anyway-grab-#{g.id}"}
                type="button"
                size="xs"
                phx-click="ask_import_anyway"
                phx-value-id={g.id}
              >
                {gettext("Import anyway")}
              </.button>
              <.button
                :if={:cancel in attention.actions}
                id={
                  if attention.reason == :verification_blocked,
                    do: "cancel-verification-grab-#{g.id}"
                }
                type="button"
                variant="danger"
                size="sm"
                class="ml-auto"
                phx-click="ask_delete"
                phx-value-id={g.id}
                phx-disable-with={gettext("Deleting…")}
              >
                {if attention.reason == :verification_blocked,
                  do: gettext("Cancel download"),
                  else: gettext("Delete")}
              </.button>
            </div>
            <p
              :if={attention.reason == :needs_mapping}
              id={"grab-#{g.id}-mapping-reason"}
              class="mt-2 text-sm text-base-content/70"
            >
              {mapping_reason(g.mapping_issue)}
            </p>
            <p
              :if={Catalog.unresolved_grab_files(g) != []}
              id={"grab-#{g.id}-file-reason"}
              class="mt-2 text-sm text-base-content/70"
            >
              {grab_file_hold_reason(length(Catalog.unresolved_grab_files(g)))}
            </p>
            <.button
              :if={Catalog.unresolved_grab_files(g) != []}
              id={"discard-grab-files-#{g.id}"}
              type="button"
              variant="neutral"
              size="xs"
              class="mt-2"
              phx-click="ask_discard_files"
              phx-value-id={g.id}
            >
              {gettext("Discard all")}
            </.button>
            <.confirm_action
              :if={@confirming == "files:#{g.id}" and Catalog.unresolved_grab_files(g) != []}
              id={"confirm-discard-grab-files-#{g.id}"}
              class="mt-2"
              on_confirm="confirm_discard_files"
              on_cancel="dismiss_confirm"
              value={g.id}
              confirm_label={gettext("Discard all")}
              variant="warning"
            >
              <:caveat>
                {discard_all_caveat(length(Catalog.unresolved_grab_files(g)))}
              </:caveat>
            </.confirm_action>
            <div
              :for={f <- Catalog.unresolved_grab_files(g)}
              id={"grab-file-#{f.id}"}
              class="mt-3 rounded-box border border-warning/30 bg-base-100 p-3"
            >
              <div class="flex flex-wrap items-center gap-2">
                <span class="min-w-0 flex-1 break-all font-mono text-sm">
                  {f.relative_path}
                </span>
                <.status_badge kind={:grab} status={:needs_mapping} />
              </div>
              <p
                id={"grab-file-#{f.id}-evidence"}
                class="mt-1 text-sm text-base-content/70"
              >
                {grab_file_evidence(f)}
              </p>
              <.form
                :if={g.episodes != []}
                for={@grab_file_forms[f.id]}
                id={"grab-file-#{f.id}-resolution-form"}
                phx-submit="resolve_grab_file"
                class="mt-3"
              >
                <.input
                  field={@grab_file_forms[f.id][:grab_file_id]}
                  type="hidden"
                  id={"grab-file-#{f.id}-id"}
                />
                <.input
                  field={@grab_file_forms[f.id][:episode_id]}
                  type="select"
                  id={"grab-file-#{f.id}-episode"}
                  label={gettext("TMDB episode")}
                  prompt={gettext("Select an episode")}
                  options={episode_options(g, @locale)}
                  required
                  aria-label={gettext("TMDB episode for %{file}", file: f.relative_path)}
                />
                <div class="grid gap-2 sm:grid-cols-2 lg:grid-cols-4">
                  <div>
                    <.button
                      type="submit"
                      name="resolution[decision]"
                      value="fold"
                      size="sm"
                      aria-label={gettext("Fold %{file}", file: f.relative_path)}
                      aria-describedby={"grab-file-#{f.id}-fold-copy"}
                    >
                      {gettext("Fold")}
                    </.button>
                    <p
                      id={"grab-file-#{f.id}-fold-copy"}
                      class="mt-1 text-xs text-base-content/70"
                    >
                      {gettext(
                        "Bind its provider coordinate to the selected episode. This extra physical source will not be retained."
                      )}
                    </p>
                  </div>
                  <div>
                    <.button
                      type="submit"
                      name="resolution[decision]"
                      value="part"
                      size="sm"
                      aria-label={gettext("Keep %{file} as a part", file: f.relative_path)}
                      aria-describedby={"grab-file-#{f.id}-part-copy"}
                    >
                      {gettext("Keep as part")}
                    </.button>
                    <p
                      id={"grab-file-#{f.id}-part-copy"}
                      class="mt-1 text-xs text-base-content/70"
                    >
                      {gettext("Stage it at a canonical -part path and retain it on the episode.")}
                    </p>
                  </div>
                  <div>
                    <.button
                      type="button"
                      variant="neutral"
                      size="sm"
                      phx-click="ask_discard_file"
                      phx-value-id={f.id}
                      aria-label={gettext("Discard %{file}", file: f.relative_path)}
                      aria-describedby={"grab-file-#{f.id}-discard-copy"}
                    >
                      {gettext("Discard")}
                    </.button>
                    <p
                      id={"grab-file-#{f.id}-discard-copy"}
                      class="mt-1 text-xs text-base-content/70"
                    >
                      {gettext(
                        "It belongs to no episode of this download. Nothing is bound and nothing is kept."
                      )}
                    </p>
                  </div>
                  <div>
                    <.button
                      type="button"
                      variant="neutral"
                      size="sm"
                      phx-click="hold_grab_file"
                      phx-value-id={f.id}
                      aria-label={gettext("Hold %{file}", file: f.relative_path)}
                      aria-describedby={"grab-file-#{f.id}-hold-copy"}
                    >
                      {gettext("Hold")}
                    </.button>
                    <p
                      id={"grab-file-#{f.id}-hold-copy"}
                      class="mt-1 text-xs text-base-content/70"
                    >
                      {gettext("Make no change; source cleanup stays blocked.")}
                    </p>
                  </div>
                </div>
              </.form>
              <div :if={g.episodes == []} class="mt-3">
                <p class="text-sm text-warning">
                  {gettext("No eligible TMDB episode remains; discard this file or keep it held.")}
                </p>
                <div class="mt-2 flex flex-wrap gap-2">
                  <.button
                    type="button"
                    variant="neutral"
                    size="sm"
                    phx-click="ask_discard_file"
                    phx-value-id={f.id}
                    aria-label={gettext("Discard %{file}", file: f.relative_path)}
                  >
                    {gettext("Discard")}
                  </.button>
                  <.button
                    type="button"
                    variant="neutral"
                    size="sm"
                    phx-click="hold_grab_file"
                    phx-value-id={f.id}
                    aria-label={gettext("Hold %{file}", file: f.relative_path)}
                  >
                    {gettext("Hold")}
                  </.button>
                </div>
              </div>
              <p
                :if={@grab_file_errors[f.id]}
                id={"grab-file-#{f.id}-error"}
                class="mt-2 text-sm text-error"
                role="alert"
              >
                {@grab_file_errors[f.id]}
              </p>
              <.confirm_action
                :if={@confirming == "file:#{f.id}"}
                id={"confirm-discard-grab-file-#{f.id}"}
                class="mt-3"
                on_confirm="confirm_discard_file"
                on_cancel="dismiss_confirm"
                value={f.id}
                confirm_label={gettext("Discard")}
                variant="warning"
              >
                <:caveat>
                  {gettext("Discard %{file}? It is not kept and cannot be recovered here.",
                    file: f.relative_path
                  )}
                </:caveat>
              </.confirm_action>
            </div>
            <.confirm_action
              :if={@confirming == "mapping:#{g.id}"}
              id={"confirm-cancel-mapping-grab-#{g.id}"}
              on_confirm="confirm_cancel_mapping"
              on_cancel="dismiss_confirm"
              value={g.id}
              confirm_label={gettext("Discard")}
              variant="warning"
            >
              <:caveat>
                {gettext("Discard this download? Its episodes will return to the wanted queue.")}
              </:caveat>
            </.confirm_action>
            <.confirm_action
              :if={@confirming == "import:#{g.id}" and :import_anyway in attention.actions}
              id={"confirm-import-anyway-grab-#{g.id}"}
              on_confirm="confirm_import_anyway"
              on_cancel="dismiss_confirm"
              value={g.id}
              confirm_label={gettext("Import anyway")}
              variant="warning"
            >
              <:caveat>
                {gettext(
                  "Import this download without the audio and subtitle checks Cinder could not run? A file that clearly fails them is still rejected."
                )}
              </:caveat>
            </.confirm_action>
            <.confirm_action
              :if={@confirming == to_string(g.id)}
              id={"confirm-delete-grab-#{g.id}"}
              on_confirm="confirm_delete"
              on_cancel="dismiss_confirm"
              value={g.id}
              confirm_label={
                if attention.reason == :verification_blocked,
                  do: gettext("Cancel download"),
                  else: gettext("Delete")
              }
            >
              <:caveat>
                {if attention.reason == :verification_blocked,
                  do:
                    gettext(
                      "Cancel this download? Its episodes will return to the wanted queue, and this release will not be picked again."
                    ),
                  else: gettext("Delete this download? Its episodes are unlinked.")}
              </:caveat>
            </.confirm_action>
          </li>
        </ul>
      </section>

      <section class="mt-10">
        <div id="subtitle-sync-activity" class="rounded-box bg-base-200 p-4">
          <div class="flex flex-wrap items-center gap-3">
            <h2 class="text-lg font-semibold">{gettext("Subtitle synchronization")}</h2>
            <span class="text-sm text-base-content/70">
              {gettext("%{count} queued", count: @subtitle_sync.queued)}
            </span>
            <.button
              id="enqueue-subtitle-library"
              type="button"
              size="sm"
              class="ml-auto"
              phx-click="enqueue_subtitle_library"
            >
              {gettext("Analyze library")}
            </.button>
            <.button navigate={~p"/subtitle-sync"} variant="neutral" size="sm">
              {gettext("Review and adjust")}
            </.button>
          </div>
          <p :if={@subtitle_sync.current} class="mt-2 text-sm">
            {gettext("Analyzing %{label}", label: @subtitle_sync.current.label)}
          </p>
          <p class="mt-2 text-sm text-base-content/70">
            {gettext("%{aligned} aligned · %{corrected} corrected · %{review} review",
              aligned: @subtitle_sync.counts.aligned,
              corrected: @subtitle_sync.counts.corrected,
              review: @subtitle_sync.counts.review + @subtitle_sync.counts.failed
            )}
          </p>
          <ul :if={@subtitle_sync.review_items != []} class="mt-2 space-y-1 text-sm text-warning">
            <li :for={item <- @subtitle_sync.review_items}>
              {item.label}: {subtitle_sync_reason(item.reason)}
            </li>
          </ul>
        </div>
      </section>

      <section class="mt-10">
        <h2 class="pb-3 text-lg font-semibold">{gettext("Background sweeps")}</h2>
        <p class="pb-3 text-sm text-base-content/70">
          {gettext(
            "Scheduled maintenance runs on its own. These tasks retry failed searches, look for better releases, remove unneeded partial downloads, update series, back up the database, find missing subtitles, sync Plex watchlists, and update indexer definitions."
          )}
        </p>
        <ul id="activity-jobs" class="space-y-2">
          <li
            :for={j <- @jobs}
            id={"job-#{j.module |> Module.split() |> List.last()}"}
            class="card bg-base-200 p-3 flex flex-row flex-wrap items-center gap-x-4 gap-y-1"
          >
            <span class="w-full font-medium sm:w-auto sm:min-w-0 sm:flex-1">
              {job_label(j.module)}
            </span>
            <span class="text-sm text-base-content/70">
              {if job_enabled?(j.module),
                do: gettext("Last run: %{when}", when: last_run(j.last_run_at)),
                else: gettext("Off. Turn it on in Settings.")}
            </span>
            <span :if={job_enabled?(j.module)} class="text-sm text-base-content/70">
              {gettext("Next: %{when}", when: next_run(j))}
            </span>
          </li>
        </ul>
      </section>
    </Layouts.app>
    """
  end

  defp subtitle_sync_reason(nil), do: gettext("low confidence")
  defp subtitle_sync_reason(reason) when is_binary(reason), do: reason
  defp subtitle_sync_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp subtitle_sync_reason(reason), do: inspect(reason)
end
