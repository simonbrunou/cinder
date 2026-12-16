defmodule CinderWeb.MovieDetailLive do
  @moduledoc """
  Admin movie console at `/movies/:id`: descriptive TMDB metadata (overview / runtime / genres /
  rating / release date — refreshed on each detail view via `Catalog.enrich_movie/1`, off-process
  so it never blocks render), the downloaded-file panel, **and** management — cancel / delete,
  retry a parked movie, "Find a better match", cancel an in-flight upgrade, and set the preferred
  language. Mirrors the `/series/:id` console so movies and TV behave identically. Every write goes
  through an existing `Catalog` function; subscribes to the `movies` topic so a status change (its
  own or another tab's) advances the page live.
  """
  use CinderWeb, :live_view

  import CinderWeb.AliasHelpers,
    only: [alias_form: 0, alias_kind_options: 0, alias_kind_label: 1]

  import CinderWeb.LiveHelpers,
    only: [
      format_date_year: 1,
      humanize_bytes: 1,
      rating: 1,
      media_title: 2,
      media_overview: 2
    ]

  import CinderWeb.RequestHelpers, only: [normalize_profile: 2]

  alias Cinder.Acquisition.Language
  alias Cinder.Catalog
  alias Cinder.Catalog.{Attention, Movie, MovieLifecycle}
  alias CinderWeb.AliasHelpers

  @picks Language.preferences()

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    # :id is client-controlled; a non-integer must not reach Repo.get (CastError).
    with {id, ""} <- Integer.parse(id),
         %Movie{} = movie <- Catalog.get_movie_by_id(id) do
      if connected?(socket), do: Catalog.subscribe()

      {:ok,
       socket
       |> assign(
         movie: movie,
         attention: Attention.classify(movie),
         confirming: nil,
         alias_form: alias_form(),
         delete_files: false,
         searching?: false
       )
       |> refresh_identity(movie)
       |> maybe_enrich(movie)}
    else
      _ ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Movie not found."))
         |> push_navigate(to: ~p"/library")}
    end
  end

  # Refresh descriptive metadata off the render path whenever the detail page opens.
  defp maybe_enrich(socket, %Movie{} = movie) do
    if connected?(socket),
      do: start_async(socket, :enrich, fn -> Catalog.enrich_movie(movie) end),
      else: socket
  end

  # --- cancel / delete ---
  @impl true
  def handle_event("ask_cancel", _params, socket),
    do: {:noreply, assign(socket, confirming: :cancel)}

  def handle_event("ask_delete", _params, socket),
    do: {:noreply, assign(socket, confirming: :delete, delete_files: false)}

  def handle_event("toggle_delete_files", _params, socket),
    do: {:noreply, assign(socket, delete_files: !socket.assigns.delete_files)}

  def handle_event("dismiss_confirm", _params, socket),
    do: {:noreply, assign(socket, confirming: nil, delete_files: false)}

  def handle_event("confirm_cancel", _params, socket) do
    actor = socket.assigns.current_scope.user

    case MovieLifecycle.cancel(socket.assigns.movie, actor) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(confirming: nil)
         |> assign_fresh(socket.assigns.movie.id)
         |> put_flash(:info, gettext("Movie cancelled."))}

      {:error, :not_cancellable} ->
        {:noreply,
         socket
         |> assign(confirming: nil)
         |> put_flash(:error, gettext("That movie can't be cancelled."))}

      _ ->
        {:noreply,
         socket
         |> assign(confirming: nil)
         |> put_flash(:error, gettext("Couldn't cancel that movie."))}
    end
  end

  def handle_event("confirm_delete", _params, socket) do
    actor = socket.assigns.current_scope.user

    case Catalog.delete_movie(socket.assigns.movie, actor,
           delete_files: socket.assigns.delete_files
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Movie deleted."))
         |> push_navigate(to: ~p"/library")}

      _ ->
        {:noreply,
         socket
         |> assign(confirming: nil)
         |> put_flash(:error, gettext("Couldn't delete that movie."))}
    end
  end

  # --- pipeline actions ---
  def handle_event("retry", _params, socket) do
    # A guarded miss (the movie already re-entered the pipeline) must not be silent —
    # the badge visibly doesn't reset otherwise.
    socket =
      case MovieLifecycle.retry(socket.assigns.movie) do
        {:error, _} ->
          put_flash(socket, :error, gettext("Couldn't retry: that movie has already moved on."))

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("cancel_upgrade", _params, socket) do
    socket =
      case MovieLifecycle.abort_upgrade(socket.assigns.movie, socket.assigns.current_scope.user) do
        {:error, _} ->
          put_flash(
            socket,
            :error,
            gettext("Couldn't cancel: that upgrade has already moved on.")
          )

        _ ->
          socket
      end

    {:noreply, socket}
  end

  # Toggle the manual-search panel (re-clicking closes it).
  def handle_event("manual_search", _params, socket),
    do: {:noreply, assign(socket, searching?: !socket.assigns.searching?)}

  def handle_event("set_movie_language", %{"preferred_language" => lang}, socket)
      when lang in @picks do
    # On success the {:movie_updated} broadcast reloads @movie; on error the dropdown visually
    # snaps back, so say why — mirrors set_series_language on /series/:id.
    case Catalog.set_movie_language(socket.assigns.movie, lang) do
      {:ok, _} ->
        {:noreply, socket}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't update the language."))}
    end
  end

  def handle_event("set_media_profile", %{"profile_id" => raw}, socket) do
    # On success the {:movie_updated} broadcast reloads @movie — same idiom as
    # set_movie_language above.
    with {:ok, profile} <- normalize_profile(raw, :movies),
         {:ok, _} <- Catalog.assign_profile(socket.assigns.movie, profile) do
      {:noreply, socket}
    else
      {:error, :acquisition_in_progress} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("The profile can't change while a download is in progress.")
         )}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't update the profile."))}
    end
  end

  def handle_event("set_media_profile", %{"media_profile" => raw}, socket) do
    handle_event("set_media_profile", %{"profile_id" => raw}, socket)
  end

  def handle_event("save_alias", %{"alias" => params}, socket) when is_map(params) do
    AliasHelpers.save_alias(socket, socket.assigns.movie, params, &refresh_identity/2)
  end

  def handle_event("edit_alias", %{"id" => id}, socket),
    do: AliasHelpers.edit_alias(socket, socket.assigns.movie, id)

  def handle_event("cancel_alias_edit", _params, socket),
    do: AliasHelpers.cancel_alias_edit(socket)

  def handle_event("delete_alias", %{"id" => id}, socket),
    do: AliasHelpers.delete_alias(socket, socket.assigns.movie, id, &refresh_identity/2)

  # Client-controlled payloads — ignore anything unmatched rather than crash.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:enrich, {:ok, %Movie{}}, socket),
    do: {:noreply, assign_fresh(socket, socket.assigns.movie.id)}

  # A failed refresh leaves the current row on screen; the page still renders.
  def handle_async(:enrich, {:exit, _reason}, socket), do: {:noreply, socket}

  # The manual-search panel forwards a chosen release back here (it owns no Catalog writes).
  @impl true
  def handle_info({:manual_grab, :movie, _movie, release}, socket) do
    {level, msg} = grab_flash(Catalog.manual_grab_movie(socket.assigns.movie, release))
    {:noreply, socket |> assign(searching?: false) |> put_flash(level, msg)}
  end

  def handle_info({:movie_updated, %Movie{id: id}}, socket) do
    if id == socket.assigns.movie.id,
      do: {:noreply, assign_fresh(socket, id)},
      else: {:noreply, socket}
  end

  def handle_info({:movie_deleted, id}, socket) do
    if id == socket.assigns.movie.id do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Movie deleted."))
       |> push_navigate(to: ~p"/library")}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp grab_flash({:ok, _movie}), do: {:info, gettext("Grabbing the selected release…")}

  defp grab_flash({:error, :not_grabbable}),
    do: {:error, gettext("That movie can't be grabbed right now.")}

  defp grab_flash({:error, :indexer_changed}),
    do: {:error, gettext("This release's indexer changed after the search. Search again.")}

  defp grab_flash({:error, :indexer_auth_failed}),
    do: {:error, gettext("The indexer rejected Cinder's credentials. Update them in Settings.")}

  defp grab_flash({:error, _reason}), do: {:error, gettext("Couldn't grab that release.")}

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
      <.link navigate={~p"/library"} class="link link-hover mb-6 inline-flex items-center gap-1">
        <.icon name="hero-arrow-left" class="size-3.5" />{gettext("Library")}
      </.link>

      <div class="mb-4 flex flex-wrap items-center gap-2">
        <.button
          :if={:cancel in @attention.actions}
          type="button"
          variant="warning"
          size="sm"
          phx-click="ask_cancel"
        >
          {gettext("Cancel")}
        </.button>
        <.button
          :if={:cancel not in @attention.actions}
          type="button"
          variant="danger"
          size="sm"
          phx-click="ask_delete"
        >
          {gettext("Delete")}
        </.button>
        <.button
          :if={@movie.file_path}
          id="movie-subtitle-sync"
          navigate={~p"/subtitle-sync?movie=#{@movie.id}"}
          variant="neutral"
          size="sm"
        >
          {gettext("Subtitle sync")}
        </.button>
      </div>

      <.confirm_action
        :if={@confirming == :cancel}
        id="confirm-cancel-movie"
        class="mb-6"
        on_confirm="confirm_cancel"
        on_cancel="dismiss_confirm"
        confirm_label={gettext("Cancel movie")}
        variant="warning"
      >
        <:caveat>{gettext("Cancel this movie and remove its download?")}</:caveat>
      </.confirm_action>

      <.confirm_action
        :if={@confirming == :delete}
        id="confirm-delete-movie"
        class="mb-6"
        on_confirm="confirm_delete"
        on_cancel="dismiss_confirm"
        confirm_label={gettext("Delete")}
        checkbox_event="toggle_delete_files"
        checkbox_checked={@delete_files}
        checkbox_label={gettext("Also delete the file from disk")}
      >
        <:caveat>{gettext("Delete this movie's record?")}</:caveat>
      </.confirm_action>

      <div class="flex flex-col gap-6 sm:flex-row">
        <.detail_poster poster_path={@movie.poster_path} title={media_title(@movie, @locale)} />

        <div class="min-w-0 flex-1">
          <.header>
            {media_title(@movie, @locale)}
            <span :if={@movie.year} class="font-normal text-base-content/70">({@movie.year})</span>
            <:actions>
              <.status_badge
                id={"movie-detail-status-#{@movie.id}"}
                kind={:movie}
                status={@attention.badge}
                progress={@movie.download_progress}
                speed={@movie.download_speed}
                eta={@movie.download_eta}
                paused_at={@movie.download_paused_at}
              />
            </:actions>
          </.header>

          <div class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-sm text-base-content/70">
            <span :if={@movie.release_date} class="inline-flex items-center gap-1">
              <.icon name="hero-calendar" class="size-4" />{format_date_year(@movie.release_date)}
            </span>
            <span
              :if={is_integer(@movie.runtime) and @movie.runtime > 0}
              class="inline-flex items-center gap-1"
            >
              <.icon name="hero-clock" class="size-4" />{gettext("%{n} min", n: @movie.runtime)}
            </span>
            <span
              :if={is_number(@movie.vote_average) and @movie.vote_average > 0}
              class="inline-flex items-center gap-1"
            >
              <.icon name="hero-star" class="size-4" />{rating(@movie.vote_average)}
            </span>
          </div>

          <div :if={@movie.genres not in [nil, []]} class="mt-3 flex flex-wrap gap-1">
            <span :for={g <- @movie.genres} class="badge badge-outline badge-sm">{g}</span>
          </div>

          <p :if={media_overview(@movie, @locale)} class="mt-4 max-w-prose text-sm leading-relaxed">
            {media_overview(@movie, @locale)}
          </p>
          <p :if={is_nil(media_overview(@movie, @locale))} class="mt-4 text-sm text-base-content/50">
            {gettext("No description available.")}
          </p>
        </div>
      </div>

      <div class="mt-4 grid gap-3 sm:grid-cols-2 xl:grid-cols-4">
        <form id="movie-language-form" phx-change="set_movie_language">
          <div class="fieldset mb-2">
            <label>
              <span class="label mb-1">{gettext("Audio")}</span>
              <.language_select value={@movie.preferred_language} />
            </label>
          </div>
        </form>
        <div>
          <.form for={@profile_form} id="movie-profile-form" phx-change="set_media_profile">
            <.profile_select field={@profile_form[:profile_id]} profiles={@movie_profiles} />
          </.form>
          <.profile_summary id="movie-profile-summary" summary={@profile_summary} />
        </div>
      </div>

      <section class="mt-6" aria-labelledby="movie-aliases-heading">
        <h2 id="movie-aliases-heading" class="mb-2 text-lg font-semibold">
          {gettext("Title aliases")}
        </h2>
        <p
          :if={@alias_form[:id].value not in [nil, ""]}
          id="movie-alias-edit-status"
          role="status"
          aria-live="polite"
          phx-mounted={JS.focus(to: "#movie-alias-title")}
          class="mb-2 text-sm text-base-content/60"
        >
          {gettext("Editing alias %{title}", title: @alias_form[:title].value)}
        </p>
        <.form
          for={@alias_form}
          id="movie-alias-form"
          phx-submit="save_alias"
          class="grid items-end gap-x-2 sm:grid-cols-2 lg:grid-cols-5"
        >
          <.input field={@alias_form[:id]} type="hidden" />
          <.input
            field={@alias_form[:title]}
            id="movie-alias-title"
            label={gettext("Alias title")}
            required
          />
          <.input
            field={@alias_form[:kind]}
            type="select"
            label={gettext("Alias kind")}
            options={alias_kind_options()}
          />
          <.input field={@alias_form[:country_code]} label={gettext("Country (optional)")} />
          <.input field={@alias_form[:language_code]} label={gettext("Language (optional)")} />
          <div class="mb-2 flex gap-1">
            <.button type="submit" variant="primary" size="sm" phx-disable-with={gettext("Saving…")}>{gettext(
              "Save alias"
            )}</.button>
            <.button
              :if={@alias_form[:id].value not in [nil, ""]}
              type="button"
              variant="ghost"
              size="sm"
              phx-click="cancel_alias_edit"
            >
              {gettext("Cancel")}
            </.button>
          </div>
        </.form>

        <div id="movie-title-aliases" phx-update="stream" class="divide-y divide-base-200">
          <p
            :if={@aliases_empty?}
            id="movie-aliases-empty"
            class="py-2 text-sm text-base-content/60"
          >
            {gettext("No title aliases.")}
          </p>
          <div
            :for={{id, title_alias} <- @streams.title_aliases}
            id={id}
            data-alias={title_alias.title}
            data-source={title_alias.source}
            class="flex flex-wrap items-center gap-x-3 gap-y-1 py-2 text-sm"
          >
            <span class="font-medium">{title_alias.title}</span>
            <span class="text-xs text-base-content/60">{alias_kind_label(title_alias.kind)}</span>
            <span :if={title_alias.country_code} class="badge badge-ghost badge-xs">
              {title_alias.country_code}
            </span>
            <span :if={title_alias.language_code} class="badge badge-outline badge-xs">
              {title_alias.language_code}
            </span>
            <span class="text-xs text-base-content/50">
              {gettext("Source: %{source}", source: title_alias.source)}
            </span>
            <span :if={title_alias.precedence == :manual} class="ml-auto flex gap-1">
              <.button
                id={"edit-movie-alias-#{title_alias.id}"}
                type="button"
                variant="ghost"
                size="sm"
                phx-click={JS.push("edit_alias")}
                phx-value-id={title_alias.id}
                aria-label={gettext("Edit alias %{title}", title: title_alias.title)}
              >
                {gettext("Edit")}
              </.button>
              <.button
                id={"delete-movie-alias-#{title_alias.id}"}
                type="button"
                variant="danger"
                size="sm"
                phx-click="delete_alias"
                phx-value-id={title_alias.id}
                aria-label={gettext("Delete alias %{title}", title: title_alias.title)}
                data-confirm={gettext("Delete this alias?")}
              >
                {gettext("Delete")}
              </.button>
            </span>
          </div>
        </div>
      </section>

      <div
        :if={Enum.any?([:retry, :manual_search, :cancel_upgrade], &(&1 in @attention.actions))}
        class="mt-4 flex flex-wrap items-center gap-2"
      >
        <.button
          :if={:retry in @attention.actions}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="retry"
          phx-disable-with={gettext("Retrying…")}
        >
          {if @attention.reason == :verification_hold,
            do: gettext("Retry verification"),
            else: gettext("Retry")}
        </.button>
        <.button
          :if={:manual_search in @attention.actions}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="manual_search"
        >
          {gettext("Find a better match")}
        </.button>
        <.button
          :if={:cancel_upgrade in @attention.actions}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="cancel_upgrade"
        >
          {gettext("Cancel upgrade")}
        </.button>
      </div>

      <.live_component
        :if={@searching?}
        module={CinderWeb.ManualSearchComponent}
        id={"ms-movie-#{@movie.id}"}
        mode={:movie}
        target={@movie}
        alias_titles={@alias_titles}
      />

      <section :if={has_file?(@movie)} class="mt-8">
        <h2 class="mb-2 text-lg font-semibold">{gettext("Downloaded file")}</h2>
        <div class="rounded-box bg-base-200/50 p-4">
          <dl class="grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-4">
            <div :if={@movie.imported_resolution}>
              <dt class="text-base-content/60">{gettext("Resolution")}</dt>
              <dd class="font-medium">{@movie.imported_resolution}</dd>
            </div>
            <div :if={humanize_bytes(@movie.imported_size)}>
              <dt class="text-base-content/60">{gettext("Size")}</dt>
              <dd class="font-medium">{humanize_bytes(@movie.imported_size)}</dd>
            </div>
            <div :if={@movie.imported_source}>
              <dt class="text-base-content/60">{gettext("Source")}</dt>
              <dd class="font-medium">{@movie.imported_source}</dd>
            </div>
            <div :if={@movie.imported_language}>
              <dt class="text-base-content/60">{gettext("Language")}</dt>
              <dd class="font-medium">{@movie.imported_language}</dd>
            </div>
            <div :if={@movie.imported_audio_languages not in [nil, []]}>
              <dt class="text-base-content/60">{gettext("Audio")}</dt>
              <dd class="flex flex-wrap gap-1 font-medium">
                <span :for={l <- @movie.imported_audio_languages} class="badge badge-ghost badge-xs">{l}</span>
              </dd>
            </div>
            <div :if={
              @movie.imported_embedded_subtitles not in [nil, []] or
                @movie.imported_sidecar_subtitles not in [nil, []]
            }>
              <dt class="text-base-content/60">{gettext("Subtitles")}</dt>
              <dd class="flex flex-wrap gap-1 font-medium">
                <span
                  :for={l <- @movie.imported_embedded_subtitles || []}
                  class="badge badge-ghost badge-xs"
                >
                  {l} <span class="opacity-60">{gettext("embedded")}</span>
                </span>
                <span
                  :for={l <- @movie.imported_sidecar_subtitles || []}
                  class="badge badge-outline badge-xs"
                >
                  {l} <span class="opacity-60">{gettext("sidecar")}</span>
                </span>
              </dd>
            </div>
          </dl>
          <p :if={default_audio_mismatch?(@movie)} class="mt-3 text-xs text-warning">
            {gettext(
              "Plays as %{language} by default: the language you asked for is in the file, but it isn't the default audio track.",
              language: @movie.imported_default_audio_language
            )}
          </p>
          <div :if={@movie.release_title} class="mt-3 border-t border-base-300 pt-3">
            <dt class="text-sm text-base-content/60">{gettext("Release")}</dt>
            <dd class="break-all font-mono text-xs">{@movie.release_title}</dd>
          </div>
        </div>
      </section>
    </Layouts.app>
    """
  end

  # Re-read the row fresh from the DB — used after the async refresh, a `:movie_updated`
  # broadcast, and every write. A write's result may come from the caller's in-memory struct, which
  # may predate this row's metadata refresh (enrich doesn't broadcast); re-reading pulls both the
  # current status and the persisted metadata. A row deleted
  # mid-flight leaves the current assign in place (the `:movie_deleted` handler drives the redirect).
  defp assign_fresh(socket, id) do
    case Catalog.get_movie_by_id(id) do
      nil ->
        socket

      movie ->
        socket
        |> assign(movie: movie, attention: Attention.classify(movie))
        |> refresh_identity(movie)
    end
  end

  defp refresh_identity(socket, movie) do
    aliases = Catalog.list_title_aliases(movie)

    socket
    |> assign(
      profile_form: profile_form(movie),
      profile_summary: Catalog.media_profile_summary(movie),
      movie_profiles: Catalog.list_profiles(:movies),
      alias_titles: Enum.map(aliases, & &1.title),
      aliases_empty?: aliases == []
    )
    |> stream(:title_aliases, aliases, reset: true)
  end

  defp profile_form(movie),
    do: to_form(%{"profile_id" => Map.get(movie, :profile_id) || "auto"})

  defp has_file?(%Movie{file_path: fp}), do: is_binary(fp) and fp != ""

  # The wanted language is in the file, but the default audio track isn't it (issue #197). Advisory:
  # the file is otherwise correct and re-grabbing likely lands the same release. Silent unless the
  # default track's language was actually established at import — see
  # `Language.default_audio_mismatch?/3`.
  defp default_audio_mismatch?(%Movie{} = movie) do
    Language.default_audio_mismatch?(
      Language.target(movie.preferred_language, movie.original_language),
      movie.imported_default_audio_language,
      movie.imported_audio_languages || []
    )
  end
end
