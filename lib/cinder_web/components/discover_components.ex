defmodule CinderWeb.DiscoverComponents do
  @moduledoc """
  Shared Discover markup: the poster grid and its per-type action slot (movie Add
  form, TV season-picker link, person/collection View button), used by both
  `DiscoverLive` and `EntityDiscoveryLive`. `use CinderWeb, :html` — brings
  VerifiedRoutes (`~p`) and gettext, which `CoreComponents` doesn't otherwise need.
  """
  use CinderWeb, :html

  alias Cinder.Requests.Target

  attr :features, :list, required: true
  attr :slide, :integer, required: true
  attr :request_status, :map, required: true
  attr :movie_status, :map, required: true

  def cinema_feature(assigns) do
    item = Enum.at(assigns.features, assigns.slide, hd(assigns.features))

    assigns =
      assign(assigns,
        item: item,
        state: title_state(item.tmdb_id, assigns.request_status, assigns.movie_status)
      )

    ~H"""
    <section class="cinema-feature" aria-labelledby="feature-title">
      <img
        id={"backdrop-#{@item.type}-#{@item.tmdb_id}"}
        data-poster
        src={poster_url(@item.backdrop_path, "w1280")}
        alt=""
        fetchpriority="high"
      />
      <div class="feature-copy">
        <p class="flex items-center gap-2 text-sm font-semibold text-(--color-focus-ring)">
          <.icon name="hero-fire-solid" class="size-5" />
          {if @item.type == :movie, do: gettext("Featured movie"), else: gettext("Featured series")}
        </p>
        <h2 id="feature-title" aria-live="polite">{@item.title}</h2>
        <div class="flex flex-wrap items-center gap-4 text-sm">
          <span
            :if={is_number(@item[:vote_average]) and @item.vote_average > 0}
            class="flex items-center gap-1"
          >
            <.icon name="hero-star" class="size-4" />
            {CinderWeb.LiveHelpers.rating(@item.vote_average)}
          </span>
          <span :if={@item.year}>{@item.year}</span>
        </div>
        <p :if={is_binary(@item[:overview])} class="mt-4 line-clamp-3 leading-relaxed opacity-85">
          {@item.overview}
        </p>
        <div class="mt-6 flex flex-wrap items-center gap-3">
          <%= if @item.type == :movie do %>
            <.button
              :if={@state in [:none, :denied]}
              type="button"
              class="px-5"
              popovertarget={"request-#{@item.tmdb_id}"}
            >
              <.icon name="hero-plus" class="size-5" />{gettext("Request")}
            </.button>
            <.status_badge :if={@state != :none} kind={:request} status={@state} />
            <.button
              navigate={~p"/movie/tmdb/#{@item.tmdb_id}"}
              class="min-h-11 px-5"
              variant="neutral"
            >
              <.icon name="hero-information-circle" class="size-5" />{gettext("Details")}
            </.button>
          <% else %>
            <.button navigate={~p"/series/tmdb/#{@item.tmdb_id}"} class="min-h-11 px-5">
              {gettext("View seasons")}<.icon name="hero-arrow-right" class="size-4" />
            </.button>
          <% end %>
        </div>
      </div>
      <div :if={length(@features) > 1} class="feature-picker">
        <button
          :for={{item, index} <- Enum.with_index(@features)}
          type="button"
          aria-pressed={to_string(item == @item)}
          aria-label={item.title}
          phx-click="feature"
          phx-value-index={index}
        ></button>
      </div>
    </section>
    """
  end

  attr :shelf, :boolean, default: false
  attr :id, :string, required: true
  attr :results, :list, required: true
  attr :request_status, :map, required: true
  attr :movie_status, :map, required: true
  attr :series_request_status, :map, required: true
  attr :available_series, :any, required: true
  attr :movie_profiles, :list, required: true

  # One grid for search results, trending, person credits, and collection parts alike.
  def media_grid(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        @shelf && "shelf-track",
        !@shelf && "grid grid-cols-2 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 gap-4"
      ]}
    >
      <.media_card
        :for={r <- @results}
        id={"#{@id}-#{r.type}-#{r.tmdb_id}"}
        poster_path={r.poster_path}
        title={r.title}
        year={r.year}
        type={r.type}
      >
        <.result_action
          :if={r.type == :movie}
          state={title_state(r.tmdb_id, @request_status, @movie_status)}
          tmdb_id={r.tmdb_id}
          title={r.title}
          original_language={r.original_language}
          profiles={@movie_profiles}
          shelf={@shelf}
        />
        <.tv_result_action
          :if={r.type == :tv}
          state={tv_title_state(r.tmdb_id, @series_request_status, @available_series)}
          title={r.title}
          tmdb_id={r.tmdb_id}
        />
        <.person_result_action
          :if={r.type == :person}
          tmdb_id={r.tmdb_id}
          title={r.title}
          department={r.department}
        />
        <.collection_result_action :if={r.type == :collection} tmdb_id={r.tmdb_id} title={r.title} />
      </.media_card>
    </div>
    """
  end

  attr :cast, :list, required: true

  @doc """
  Compact top-billed cast strip for a detail page (movie or series): each member's photo + name
  (+ character) linking to their `/person/tmdb/:id` page. Renders nothing when the list is empty,
  so a title whose TMDB details omit credits simply shows no strip.
  """
  def cast_strip(assigns) do
    ~H"""
    <section :if={@cast != []} class="mt-8" aria-label={gettext("Top cast")}>
      <h2 class="mb-3 text-sm font-semibold text-base-content/70">{gettext("Top cast")}</h2>
      <ul class="flex gap-4 overflow-x-auto pb-2">
        <li :for={person <- @cast} id={"cast-#{person.tmdb_id}"} class="w-24 shrink-0">
          <.link navigate={~p"/person/tmdb/#{person.tmdb_id}"} class="group block text-center">
            <div class="relative aspect-[2/3] w-full overflow-hidden rounded bg-base-300">
              <div
                class="grid h-full w-full place-items-center text-base-content/40"
                aria-hidden="true"
              >
                <.icon name="hero-user" class="size-8" />
              </div>
              <img
                :if={person.profile_path}
                src={poster_url(person.profile_path, "w185")}
                alt={person.name}
                data-poster
                loading="lazy"
                decoding="async"
                class="absolute inset-0 h-full w-full object-cover"
              />
            </div>
            <p class="mt-1 truncate text-xs font-medium group-hover:underline">{person.name}</p>
            <p :if={person.character} class="truncate text-xs text-base-content/60">
              {person.character}
            </p>
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  attr :collection, :map, default: nil

  @doc """
  "Part of <collection>" link to a movie's `/collection/tmdb/:id` page. Renders nothing when the
  movie belongs to no TMDB collection (`collection` is `nil`).
  """
  def collection_link(assigns) do
    ~H"""
    <div :if={@collection} class="mt-4">
      <.link
        navigate={~p"/collection/tmdb/#{@collection.tmdb_id}"}
        class="link link-hover inline-flex items-center gap-1 text-sm"
      >
        <.icon name="hero-rectangle-stack" class="size-4" />{gettext("Part of %{name}",
          name: @collection.title
        )}
      </.link>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :results, :list, required: true
  attr :request_status, :map, required: true
  attr :movie_status, :map, required: true
  attr :series_request_status, :map, required: true
  attr :available_series, :any, required: true
  attr :movie_profiles, :list, required: true

  @doc """
  "More like this" recommendation rail for a detail page — the same `media_grid/1`
  (cards, per-user badges, Add/View flow, unique DOM ids) as the discovery landing,
  under a labelled heading. Renders nothing when `results` is empty, so a fetch
  failure or a title TMDB has no recommendations for simply shows no rail.
  """
  def more_like_this(assigns) do
    ~H"""
    <section :if={@results != []} class="mt-10" aria-labelledby={"#{@id}-heading"}>
      <h2 id={"#{@id}-heading"} class="mb-4 flex items-center gap-2 text-lg font-semibold">
        <.icon name="hero-sparkles" class="size-5 text-primary" />
        {gettext("More like this")}
      </h2>
      <.media_grid
        id={@id}
        results={@results}
        request_status={@request_status}
        movie_status={@movie_status}
        series_request_status={@series_request_status}
        available_series={@available_series}
        movie_profiles={@movie_profiles}
      />
    </section>
    """
  end

  @doc """
  Genre filter chips for the discovery landing grid. `genres` is a list of
  `{id, canonical English name}` pairs (`Cinder.Catalog.Genres.list/0`);
  `selected_id` (nil when none is active) drives both the pressed visual state
  and `aria-pressed` so the active chip is announced to assistive tech.
  """
  attr :genres, :list, required: true
  attr :selected_id, :integer, default: nil

  def genre_chips(assigns) do
    ~H"""
    <div class="mb-4 flex flex-wrap gap-2" role="group" aria-label={gettext("Filter by genre")}>
      <.button
        :for={{id, name} <- @genres}
        type="button"
        phx-click="select_genre"
        phx-value-id={id}
        variant={if @selected_id == id, do: "primary", else: "ghost"}
        size="sm"
        aria-pressed={to_string(@selected_id == id)}
      >
        {genre_label(name)}
      </.button>
    </div>
    """
  end

  attr :state, :atom, required: true
  attr :tmdb_id, :integer, required: true
  attr :title, :string, required: true
  attr :original_language, :string, default: nil
  attr :profiles, :list, required: true

  attr :shelf, :boolean, required: true

  defp result_action(assigns) do
    ~H"""
    <.status_badge
      :if={@state != :none}
      kind={:request}
      status={@state}
      class="h-auto break-words text-center"
    />
    <.button
      :if={@shelf and @state in [:none, :denied]}
      type="button"
      variant="ghost"
      class="shelf-add btn-circle min-w-11"
      popovertarget={"request-#{@tmdb_id}"}
      aria-label={gettext("Add %{title}", title: @title)}
    >
      <.icon name="hero-plus" class="size-5" />
    </.button>
    <div
      :if={@state in [:none, :denied]}
      id={"request-#{@tmdb_id}"}
      popover={@shelf && "auto"}
      role={@shelf && "dialog"}
      aria-label={@shelf && gettext("Add %{title}", title: @title)}
      class={@shelf && "request-panel"}
    >
      <div :if={@shelf} class="mb-4 flex items-center justify-between gap-4">
        <h3 class="text-xl font-semibold">{@title}</h3>
        <.button
          type="button"
          variant="ghost"
          class="btn-circle min-w-11"
          popovertarget={"request-#{@tmdb_id}"}
          popovertargetaction="hide"
          autofocus
          aria-label={gettext("close")}
        >
          <.icon name="hero-x-mark" class="size-5" />
        </.button>
      </div>
      <form
        id={"add-form-#{@tmdb_id}"}
        phx-submit="add"
        class="flex flex-col gap-1"
      >
        <input type="hidden" name="tmdb_id" value={@tmdb_id} />
        <.language_select original_label={original_option_label(@original_language)} />
        <.media_profile_select profiles={@profiles} />
        <.button
          type="submit"
          variant="primary"
          size="sm"
          class="w-full"
          aria-label={gettext("Add %{title}", title: @title)}
          phx-disable-with={gettext("Adding…")}
        >
          {gettext("Add")}
        </.button>
      </form>
    </div>
    <.button
      navigate={~p"/movie/tmdb/#{@tmdb_id}"}
      variant="ghost"
      size="xs"
      class="w-full"
      aria-label={gettext("Details for %{title}", title: @title)}
    >
      {gettext("Details")}
    </.button>
    """
  end

  attr :state, :atom, required: true
  attr :tmdb_id, :integer, required: true

  attr :title, :string, required: true

  # TV cards keep the season-picker link always (a show can be re-browsed for more seasons); the
  # badge is additive, unlike the movie card where an active state replaces the Add form.
  defp tv_result_action(assigns) do
    ~H"""
    <.status_badge
      :if={@state != :none}
      kind={:request}
      status={@state}
      class="h-auto break-words text-center"
    />
    <.button
      navigate={~p"/series/tmdb/#{@tmdb_id}"}
      aria-label={"#{gettext("View seasons")} · #{@title}"}
      variant="primary"
      size="sm"
      class="w-full"
    >
      {gettext("View seasons")}<.icon name="hero-arrow-right" class="size-3.5" />
    </.button>
    """
  end

  attr :tmdb_id, :integer, required: true
  attr :title, :string, required: true
  attr :department, :string, default: nil

  defp person_result_action(assigns) do
    ~H"""
    <p :if={@department} class="text-xs text-base-content/70">{department_label(@department)}</p>
    <.button
      navigate={~p"/person/tmdb/#{@tmdb_id}"}
      variant="primary"
      size="sm"
      class="w-full"
      aria-label={gettext("View %{title}", title: @title)}
    >
      {gettext("View")}<.icon name="hero-arrow-right" class="size-3.5" />
    </.button>
    """
  end

  attr :tmdb_id, :integer, required: true
  attr :title, :string, required: true

  defp collection_result_action(assigns) do
    ~H"""
    <.button
      navigate={~p"/collection/tmdb/#{@tmdb_id}"}
      variant="primary"
      size="sm"
      class="w-full"
      aria-label={gettext("View %{title}", title: @title)}
    >
      {gettext("View")}<.icon name="hero-arrow-right" class="size-3.5" />
    </.button>
    """
  end

  @doc """
  Label for the "original language" option of the audio picker.

  Public so `MovieDiscoveryLive` names the language the same way the grid card does — the
  detail page is where a user has the most context to choose audio, so it would be the worst
  place to fall back to a bare "Original".
  """
  def original_option_label(nil), do: gettext("Original")
  def original_option_label("en"), do: gettext("Original (English)")
  def original_option_label("fr"), do: gettext("Original (French)")
  def original_option_label(_), do: gettext("Original")

  @doc """
  Human label for a TMDB `known_for_department`/`department` value (the app is
  bilingual, so this is a full map over TMDB's ~12 department values, not a
  2-case one); an unmapped value passes through raw rather than crashing.
  Public — also used by `EntityDiscoveryLive`'s person header.
  """
  def department_label("Acting"), do: gettext("Actor")
  def department_label("Directing"), do: gettext("Director")
  def department_label("Writing"), do: gettext("Writer")
  def department_label("Production"), do: gettext("Producer")
  def department_label("Sound"), do: gettext("Sound")
  def department_label("Camera"), do: gettext("Camera")
  def department_label("Art"), do: gettext("Art")
  def department_label("Editing"), do: gettext("Editing")
  def department_label("Costume & Make-Up"), do: gettext("Costume & Make-Up")
  def department_label("Visual Effects"), do: gettext("Visual Effects")
  def department_label("Crew"), do: gettext("Crew")
  def department_label("Lighting"), do: gettext("Lighting")
  def department_label(other), do: other

  # Full map over Cinder.Catalog.Genres.list/0 + tv_list/0's fixed names — an unmapped name
  # passes through raw rather than crashing (defensive, though the lists are closed).
  defp genre_label("Action"), do: gettext("Action")
  defp genre_label("Adventure"), do: gettext("Adventure")
  defp genre_label("Animation"), do: gettext("Animation")
  defp genre_label("Comedy"), do: gettext("Comedy")
  defp genre_label("Crime"), do: gettext("Crime")
  defp genre_label("Documentary"), do: gettext("Documentary")
  defp genre_label("Drama"), do: gettext("Drama")
  defp genre_label("Family"), do: gettext("Family")
  defp genre_label("Fantasy"), do: gettext("Fantasy")
  defp genre_label("History"), do: gettext("History")
  defp genre_label("Horror"), do: gettext("Horror")
  defp genre_label("Music"), do: gettext("Music")
  defp genre_label("Mystery"), do: gettext("Mystery")
  defp genre_label("Romance"), do: gettext("Romance")
  defp genre_label("Science Fiction"), do: gettext("Science Fiction")
  defp genre_label("TV Movie"), do: gettext("TV Movie")
  defp genre_label("Thriller"), do: gettext("Thriller")
  defp genre_label("War"), do: gettext("War")
  defp genre_label("Western"), do: gettext("Western")
  # TV-only genres (Cinder.Catalog.Genres.tv_list/0) not present in the movie list.
  defp genre_label("Action & Adventure"), do: gettext("Action & Adventure")
  defp genre_label("Kids"), do: gettext("Kids")
  defp genre_label("News"), do: gettext("News")
  defp genre_label("Reality"), do: gettext("Reality")
  defp genre_label("Sci-Fi & Fantasy"), do: gettext("Sci-Fi & Fantasy")
  defp genre_label("Soap"), do: gettext("Soap")
  defp genre_label("Talk"), do: gettext("Talk")
  defp genre_label("War & Politics"), do: gettext("War & Politics")
  defp genre_label(other), do: other

  @doc """
  Composite per-user state for a movie card. `request_status` is keyed by
  `Cinder.Requests.Target.key/1`; `movie_status` by the movie's tmdb_id.

  Precedence: a watchable movie outranks a stale denied/approved request. An
  `:upgrading` movie still has a playable library file, so it reads as available
  (and must not re-show the Request affordance) — `Target.watchable_movie_status?/1`,
  the same rule My requests and `Cinder.Issues` apply.

  Public so `MovieDiscoveryLive` renders the same badge as the grid card from one
  source of truth, rather than re-deriving the precedence.
  """
  def title_state(tmdb_id, request_status, movie_status) do
    request = request_status[{:movie, tmdb_id}]

    cond do
      Target.watchable_movie_status?(movie_status[tmdb_id]) -> :available
      request == :pending -> :pending
      request == :approved -> :approved
      request == :denied -> :denied
      true -> :none
    end
  end

  # Series-level composite for a TV card, same precedence as title_state/3 but sourced from the
  # user's season requests (keyed by series tmdb_id) and season availability.
  defp tv_title_state(tmdb_id, series_request_status, available_series) do
    cond do
      MapSet.member?(available_series, tmdb_id) -> :available
      series_request_status[tmdb_id] == :pending -> :pending
      series_request_status[tmdb_id] == :approved -> :approved
      series_request_status[tmdb_id] == :denied -> :denied
      true -> :none
    end
  end
end
