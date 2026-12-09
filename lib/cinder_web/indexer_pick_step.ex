defmodule CinderWeb.IndexerPickStep do
  @moduledoc """
  Step 1 of Add indexer in `CinderWeb.IndexersComponent` (#1661, #1676, #2151): the generic
  Newznab and Torznab types, then the Cardigann sites of the definitions mirror
  (`Cinder.Indexers.Definitions.picker/0`), read when the dialog opens.

  The search form, which holds the search field, the Filters button and the count of listed
  sites, stays at the top of the dialog's scrolling body. Until the definitions first load, the
  form holds only the search field. The filter panel follows the form and scrolls with the list.
  Once the definitions are loaded, the panel is rendered on every patch, hidden until Filters
  opens it, and its inputs join the search form through their `form` attribute, so a change sent
  while it is closed still carries every filter. The unavailable sites' section is rendered on
  every patch too, hidden while no site is unavailable. Filters and the unavailable sites' button
  toggle on the client with `JS.toggle_attribute/2`, which a patch keeps, and a new dialog renders
  both closed.

  The search text keeps a type or site whose name or description holds it, case aside. The
  filters narrow the sites only: checks in one group add up, and the groups and the search text
  narrow together. A site with no language is hidden while a language is chosen, and a site with
  no stored category names while a category is checked. A site whose copy does not load (not
  supported, fails, not checked yet) is listed greyed, with no click, behind the unavailable
  sites' button.
  """
  use CinderWeb, :html

  alias CinderWeb.DefinitionText

  @privacy ~w(public semi-private private)

  @doc "The step as it opens, Back included: no search text and no filter."
  @spec new([map()] | :not_loaded) :: map()
  def new(picker),
    do: %{step: :pick, query: "", picker: picker, privacy: [], categories: [], language: ""}

  @doc """
  The step after a change of the search form. A key the form leaves out is a group with nothing
  checked, and a value the step does not list drops.
  """
  @spec change(map(), map()) :: map()
  def change(dialog, %{"query" => query} = params) when is_binary(query) do
    languages = dialog.picker |> languages() |> Enum.map(&elem(&1, 0))

    %{
      dialog
      | query: query,
        privacy: picked(params["privacy"], @privacy),
        categories: picked(params["categories"], Enum.map(categories(), &elem(&1, 0))),
        language: if(params["language"] in languages, do: params["language"], else: "")
    }
  end

  defp picked(values, allowed) when is_list(values), do: Enum.filter(allowed, &(&1 in values))
  defp picked(_values, _allowed), do: []

  attr :dialog, :map, required: true
  attr :myself, :any, required: true

  @doc "The step's body, under the dialog's header."
  def pick_step(assigns) do
    %{query: query, picker: picker} = dialog = assigns.dialog
    {sites, unavailable} = sites(dialog)

    assigns =
      assign(assigns,
        kinds: matching_kinds(query),
        sites: sites,
        unavailable: unavailable,
        languages: languages(picker),
        active:
          length(dialog.privacy) + length(dialog.categories) + min(1, byte_size(dialog.language)),
        not_loaded?: picker == :not_loaded,
        form: to_form(%{"query" => query})
      )

    ~H"""
    <div id="indexer-dialog-pick" phx-mounted={JS.focus_first()}>
      <.form
        for={@form}
        id="indexer-kind-search"
        phx-change="search"
        phx-submit="search"
        phx-target={@myself}
        class="sticky top-0 z-10 -mx-4 border-b border-base-content/10 bg-base-100 px-4 pt-4 sm:-mx-6 sm:px-6"
      >
        <div class="flex items-end gap-2">
          <div class="min-w-0 flex-1">
            <.input
              type="search"
              field={@form[:query]}
              id="indexer-kind-query"
              label={gettext("Search indexer types")}
              autocomplete="off"
              phx-debounce="200"
              class="input w-full text-base sm:text-sm"
            />
          </div>
          <button
            :if={not @not_loaded?}
            type="button"
            id="indexer-filters-toggle"
            class="btn mb-2 sm:btn-sm"
            aria-expanded="false"
            aria-controls="indexer-filters"
            phx-click={
              JS.toggle_attribute({"hidden", ""}, to: "#indexer-filters")
              |> JS.toggle_attribute({"aria-expanded", "true", "false"})
            }
          >
            <.icon name="hero-funnel" class="size-4" />
            {if @active == 0,
              do: gettext("Filters"),
              else: gettext("Filters (%{count})", count: @active)}
          </button>
        </div>
        <p
          :if={not @not_loaded?}
          id="indexer-sites-count"
          aria-live="polite"
          class="pb-2 text-sm text-base-content/70"
        >
          {ngettext("%{count} site", "%{count} sites", length(@sites))}
        </p>
      </.form>
      <%!-- Outside the sticky form, so an open panel scrolls with the list; `form=` keeps its
      inputs in the form's change events. --%>
      <div :if={not @not_loaded?} id="indexer-filters" hidden class="space-y-3 pt-3">
        <.chips
          legend={gettext("Privacy")}
          name="privacy[]"
          options={privacy_options()}
          checked={@dialog.privacy}
        />
        <.chips
          legend={gettext("Category")}
          name="categories[]"
          options={Enum.map(categories(), fn {value, label, _rule} -> {value, label} end)}
          checked={@dialog.categories}
        />
        <label for="indexer-filter-language" class="block">
          <span class="label mb-1 text-sm">{gettext("Language")}</span>
          <select
            id="indexer-filter-language"
            name="language"
            form="indexer-kind-search"
            class="select w-full text-base sm:w-auto sm:text-sm"
          >
            <option value="">{gettext("All languages")}</option>
            <option
              :for={{code, count} <- @languages}
              value={code}
              selected={code == @dialog.language}
            >
              {code} ({count})
            </option>
          </select>
        </label>
      </div>
      <ul id="indexer-kinds" class="space-y-2 pt-3">
        <li :for={kind <- @kinds}>
          <button
            type="button"
            id={"indexer-kind-#{kind.type}"}
            phx-click="pick"
            phx-value-type={kind.type}
            phx-target={@myself}
            class={row_class(true)}
          >
            <span class="block font-medium">{kind.name}</span>
            <span class="block text-sm text-base-content/70">{kind.description}</span>
          </button>
        </li>
        <li :for={entry <- @sites}>
          <button
            type="button"
            id={"indexer-definition-#{entry.index}"}
            phx-click="pick_definition"
            phx-value-name={entry.file}
            phx-target={@myself}
            class={row_class(true)}
          >
            <.entry_text entry={entry} />
          </button>
        </li>
      </ul>
      <div id="indexer-unavailable-section" hidden={@unavailable == []} class="pt-3">
        <button
          type="button"
          id="indexer-unavailable-toggle"
          class="group btn btn-ghost btn-sm"
          aria-expanded="false"
          aria-controls="indexer-unavailable"
          phx-click={
            JS.toggle_attribute({"hidden", ""}, to: "#indexer-unavailable")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
        >
          <.icon name="hero-chevron-down" class="size-4 group-aria-expanded:rotate-180" />
          <span class="group-aria-expanded:hidden">
            {ngettext(
              "Show %{count} unavailable site",
              "Show %{count} unavailable sites",
              length(@unavailable)
            )}
          </span>
          <span class="hidden group-aria-expanded:inline">
            {ngettext(
              "Hide %{count} unavailable site",
              "Hide %{count} unavailable sites",
              length(@unavailable)
            )}
          </span>
        </button>
        <ul id="indexer-unavailable" hidden class="space-y-2 pt-2">
          <li :for={entry <- @unavailable}>
            <div
              id={"indexer-definition-#{entry.index}"}
              aria-disabled="true"
              class={row_class(false)}
            >
              <.entry_text entry={entry} />
              <span class="block text-sm" id={"indexer-definition-#{entry.index}-reason"}>
                {unavailable(entry.result)}
              </span>
            </div>
          </li>
        </ul>
      </div>
      <p :if={@not_loaded?} id="indexer-definitions-none" class="pt-2 text-sm text-base-content/70">
        {gettext("Indexer definitions not loaded yet")}
      </p>
      <p
        :if={@kinds == [] and @sites == [] and @unavailable == []}
        id="indexer-kinds-none"
        class="pt-2 text-sm text-base-content/70"
      >
        {gettext("No indexer type matches.")}
      </p>
      <div class="flex justify-end pt-4">
        <.button type="button" variant="ghost" phx-click={JS.push("close", target: @myself)}>
          {gettext("Cancel")}
        </.button>
      </div>
    </div>
    """
  end

  attr :legend, :string, required: true
  attr :name, :string, required: true
  attr :options, :list, required: true, doc: "`{value, label}` pairs"
  attr :checked, :list, required: true

  # A group of checkboxes drawn as chips. The empty hidden value makes the group's key reach
  # the handler with nothing checked; `change/2` drops it.
  defp chips(assigns) do
    ~H"""
    <fieldset>
      <legend class="mb-1 text-sm">{@legend}</legend>
      <input type="hidden" name={@name} value="" form="indexer-kind-search" />
      <div class="flex flex-wrap gap-2">
        <label
          :for={{value, label} <- @options}
          class="btn rounded-full has-checked:btn-primary has-focus-visible:outline-2 has-focus-visible:outline-offset-2 has-focus-visible:outline-(--color-focus-ring) sm:btn-sm"
        >
          <input
            type="checkbox"
            name={@name}
            value={value}
            form="indexer-kind-search"
            checked={value in @checked}
            class="sr-only"
          />
          {label}
        </label>
      </div>
    </fieldset>
    """
  end

  attr :entry, :map, required: true

  defp entry_text(assigns) do
    ~H"""
    <span class="flex items-baseline justify-between gap-2">
      <span class="min-w-0 truncate font-medium">{@entry.title}</span>
      <span class="shrink-0 text-xs text-base-content/70">
        {privacy(@entry.privacy)}<span :if={@entry.language}> · {@entry.language}</span>
      </span>
    </span>
    <span :if={@entry.description} class="line-clamp-1 text-sm text-base-content/70">
      {@entry.description}
    </span>
    """
  end

  defp row_class(true),
    do:
      "w-full rounded-box border border-base-content/20 px-3 py-2 text-left hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-(--color-focus-ring)"

  defp row_class(false),
    do: "w-full rounded-box border border-base-content/10 px-3 py-2 text-left opacity-60"

  defp unavailable({:not_supported, [feature | _rest]}),
    do: gettext("Not supported: %{feature}", feature: DefinitionText.feature(feature))

  defp unavailable({:fails, _reason}), do: gettext("Doesn't load on this version of Cinder")
  defp unavailable(_unchecked), do: gettext("Not checked yet")

  @doc "The words of a definition's privacy type, nil for a type the loader does not know."
  @spec privacy(String.t() | nil) :: String.t() | nil
  def privacy("public"), do: gettext("Public")
  def privacy("semi-private"), do: gettext("Semi-private")
  def privacy("private"), do: gettext("Private")
  def privacy(_type), do: nil

  defp privacy_options, do: Enum.map(@privacy, &{&1, privacy(&1)})

  # Each category check: its value, its label, and the stored category names
  # (`caps.categories` and `caps.categorymappings`, read by `Cinder.Indexers.Definitions`) it
  # matches.
  defp categories do
    [
      {"movies", gettext("Movies"), {:top, "Movies"}},
      {"tv", gettext("TV"), {:top, "TV"}},
      {"ebooks", gettext("E-books"), {:top, "Books"}},
      {"audiobooks", gettext("Audiobooks"), {:exact, "Audio/Audiobook"}}
    ]
  end

  # The generic types, with what each reaches, whose name or description holds the query.
  defp matching_kinds(query) do
    needle = needle(query)

    Enum.filter(
      [
        %{
          type: :newznab,
          name: "Newznab",
          description: gettext("Any Usenet indexer with an API key")
        },
        %{
          type: :torznab,
          name: "Torznab",
          description: gettext("Any torrent indexer with a Torznab API, or Jackett and Prowlarr")
        }
      ],
      &(holds?(&1.name, needle) or holds?(&1.description, needle))
    )
  end

  @doc """
  The Cardigann sites the step lists, as `{loads, unavailable}`: the mirror's definitions sorted
  by name, the file name standing in for a copy with no stored name, narrowed by the search text
  and the filters, then split by whether the copy loads. `index` is the site's place in the whole
  sorted list, which its element id names.
  """
  @spec sites(map()) :: {[map()], [map()]}
  def sites(%{picker: picker} = dialog) when is_list(picker) do
    needle = needle(dialog.query)

    picker
    |> Enum.map(&Map.merge(&1, %{file: &1.name, title: &1.title || &1.name}))
    |> Enum.sort_by(&{String.downcase(&1.title), &1.file})
    |> Enum.with_index(&Map.put(&1, :index, &2))
    |> Enum.filter(fn entry ->
      (holds?(entry.title, needle) or holds?(entry.description, needle)) and
        privacy?(entry, dialog.privacy) and language?(entry, dialog.language) and
        category?(entry, dialog.categories)
    end)
    |> Enum.split_with(&(&1.result == :loads))
  end

  def sites(_dialog), do: {[], []}

  defp needle(query), do: query |> String.trim() |> String.downcase()

  defp holds?(text, needle), do: String.contains?(String.downcase(text || ""), needle)

  defp privacy?(_entry, []), do: true
  defp privacy?(entry, checked), do: entry.privacy in checked

  defp language?(_entry, ""), do: true
  defp language?(entry, code), do: base_language(entry.language) == code

  defp category?(_entry, []), do: true

  defp category?(entry, checked) do
    Enum.any?(categories(), fn {value, _label, rule} ->
      value in checked and Enum.any?(entry.categories, &category_name?(&1, rule))
    end)
  end

  defp category_name?(name, {:top, top}), do: name == top or String.starts_with?(name, top <> "/")
  defp category_name?(name, {:exact, exact}), do: name == exact

  # Each base language code (the part before the first "-", lowercased) of the sites whose
  # copy loads, with how many such sites carry it, by code.
  defp languages(picker) when is_list(picker) do
    picker
    |> Enum.filter(&(&1.result == :loads))
    |> Enum.map(&base_language(&1.language))
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.sort()
  end

  defp languages(_picker), do: []

  defp base_language(language) when is_binary(language) do
    case language |> String.split("-", parts: 2) |> hd() |> String.trim() |> String.downcase() do
      "" -> nil
      code -> code
    end
  end

  defp base_language(_language), do: nil
end
