defmodule CinderWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  augmented with daisyUI, a Tailwind CSS plugin that provides UI components
  and themes. Here are useful references:

    * [daisyUI](https://daisyui.com/docs/intro/) - a good place to get
      started and see the available components.

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: CinderWeb.Gettext

  alias Phoenix.HTML.Form
  alias Phoenix.LiveView.JS

  @image_base "https://image.tmdb.org/t/p/"

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash
        id="welcome-back"
        kind={:info}
        phx-mounted={show("#welcome-back") |> JS.remove_attribute("hidden")}
        hidden
      >
        Welcome Back!
      </.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :warning, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      role="alert"
      class="toast toast-top toast-end z-50"
      {@rest}
    >
      <div class={[
        "alert w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap",
        @kind == :info && "alert-info",
        @kind == :warning && "alert-warning",
        @kind == :error && "alert-error"
      ]}>
        <.icon :if={@kind == :info} name="hero-information-circle" class="size-5 shrink-0" />
        <.icon :if={@kind == :warning} name="hero-exclamation-triangle" class="size-5 shrink-0" />
        <.icon :if={@kind == :error} name="hero-exclamation-circle" class="size-5 shrink-0" />
        <div>
          <p :if={@title} class="font-semibold">{@title}</p>
          <p>{msg}</p>
        </div>
        <div class="flex-1" />
        <button
          type="button"
          class="group flex min-h-6 min-w-6 items-center justify-center self-start cursor-pointer rounded focus-visible:outline-2 focus-visible:outline-current"
          aria-label={gettext("close")}
          phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
        >
          <.icon
            name="hero-x-mark"
            class="size-5 opacity-40 group-hover:opacity-70 group-focus-visible:opacity-70"
          />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global,
    include:
      ~w(href navigate patch method download name value disabled type form aria-label aria-describedby target rel popovertarget popovertargetaction autofocus)

  attr :class, :any, default: nil, doc: "extra classes appended to the computed button classes"
  attr :variant, :string, default: "primary", values: ~w(primary neutral ghost danger warning)
  attr :size, :string, default: "md", values: ~w(xs sm md)
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    assigns =
      assign(assigns, :btn_class, [
        "btn",
        button_variant(assigns.variant),
        button_size(assigns.size),
        assigns.class
      ])

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@btn_class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@btn_class} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders the Plex-branded sign-in / link button — Plex gold with the Plex wordmark.
  `label` is the already-translated text; `rest` carries `href`/`navigate`.
  """
  attr :label, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(href navigate patch)

  def plex_button(assigns) do
    ~H"""
    <.link
      class={["btn w-full gap-2 border-none bg-[#e5a00d] text-black hover:bg-[#cc7b19]", @class]}
      {@rest}
    >
      <svg viewBox="0 5 24 14" fill="currentColor" class="h-4 w-auto shrink-0" aria-hidden="true">
        <path d="M3.987 8.409c-.96 0-1.587.28-2.12.933v-.72H0v8.88s.038.018.127.037c.138.03.821.187 1.331-.249.441-.377.542-.814.542-1.318v-1.283c.533.573 1.147.813 2 .813 1.84 0 3.253-1.493 3.253-3.48 0-2.12-1.36-3.613-3.266-3.613Zm16.748 5.595.406.591c.391.614.894.906 1.492.908.621-.012 1.064-.562 1.226-.755 0 0-.307-.27-.686-.72-.517-.614-1.214-1.755-1.24-1.803l-1.198 1.779Zm-3.205-1.955c0-2.08-1.52-3.64-3.52-3.64s-3.467 1.587-3.467 3.573a3.48 3.48 0 0 0 3.507 3.52c1.413 0 2.626-.84 3.253-2.293h-2.04l-.093.093c-.427.4-.72.533-1.227.533-.787 0-1.373-.506-1.453-1.266h4.986c.04-.214.054-.307.054-.52Zm-7.671-.219c0 .769.11 1.701.868 2.722l.056.069c-.306.526-.742.88-1.248.88-.399 0-.814-.211-1.138-.579a2.177 2.177 0 0 1-.538-1.441V6.409H9.86l-.001 5.421Zm9.283 3.46h-2.39l2.247-3.332-2.247-3.335h2.39l2.248 3.335-2.248 3.332Zm1.593-1.286Zm-17.162-.342c-.933 0-1.68-.773-1.68-1.72s.76-1.666 1.68-1.666c.92 0 1.68.733 1.68 1.68 0 .946-.733 1.706-1.68 1.706Zm18.361-1.974L24 8.622h-2.391l-.87 1.293 1.195 1.773Zm-9.404-.466c.16-.706.72-1.133 1.493-1.133.773 0 1.373.467 1.507 1.133h-3Z" />
      </svg>
      {@label}
    </.link>
    """
  end

  defp button_variant("primary"), do: "btn-primary"
  # plain daisyUI button — the unobtrusive secondary action. daisyUI fills it with base-200, the
  # same surface as the cards it sits on, so the border carries the button outline. Disabled keeps
  # daisyUI's own borderless look.
  defp button_variant("neutral"), do: "border-base-content/20 disabled:border-transparent"
  defp button_variant("ghost"), do: "btn-ghost"
  defp button_variant("danger"), do: "btn-error"
  defp button_variant("warning"), do: "btn-warning"

  defp button_size("md"), do: "min-h-11"
  defp button_size("sm"), do: "btn-sm min-h-6 min-w-6"
  defp button_size("xs"), do: "btn-xs min-h-6 min-w-6"

  @doc """
  A centered empty / zero state: icon, title, optional message, optional `:cta` slot.
  `variant="search-error"` renders the failed-search treatment (error icon + colour),
  distinct from an ordinary no-results state.

  ## Examples

      <.empty_state title="No grabs" message="In-flight downloads will show here." icon="hero-arrow-down-tray" />
      <.empty_state variant="search-error" title="Search failed" message="TMDB didn't respond. Try again." />
  """
  attr :title, :string, required: true
  attr :message, :string, default: nil
  attr :icon, :string, default: "hero-inbox"
  attr :variant, :string, default: "default", values: ~w(default search-error)
  slot :cta

  def empty_state(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center gap-3 py-12 text-center">
      <.icon
        name={if @variant == "search-error", do: "hero-exclamation-triangle", else: @icon}
        class={["size-10", (@variant == "search-error" && "text-error") || "text-base-content/40"]}
      />
      <div>
        <p class="font-medium">{@title}</p>
        <p :if={@message} class="mt-1 text-sm text-base-content/70">{@message}</p>
      </div>
      <div :if={@cta != []}>{render_slot(@cta)}</div>
    </div>
    """
  end

  @doc """
  Inline two-step confirmation for a destructive action: a `role="alert"` box with a
  caveat, a confirm button (emits `on_confirm`), and a cancel button (emits `on_cancel`).
  Markup only — the caller drives visibility with `:if` and keeps its own "confirming"
  assign and event names, so adoption preserves each page's existing wiring.

  ## Examples

      # in a template, caller controls visibility with :if and its own @confirming assign:
      # <.confirm_action
      #   :if={@confirming == {:delete, m.id}}
      #   id={"confirm-delete-\#{m.id}"}
      #   on_confirm="confirm_delete"
      #   on_cancel="dismiss_confirm"
      #   value={m.id}
      #   confirm_label="Delete"
      # >
      #   <:caveat>Delete this movie's record? (Library files are left on disk.)</:caveat>
      # </.confirm_action>
  """
  attr :id, :string, required: true
  attr :on_confirm, :string, required: true
  attr :on_cancel, :string, required: true
  attr :value, :any, default: nil, doc: "phx-value-id sent with the confirm event (nil = omitted)"
  attr :confirm_label, :string, default: nil
  attr :cancel_label, :string, default: nil
  attr :variant, :string, default: "error", values: ~w(error warning)
  attr :class, :any, default: nil, doc: "extra classes on the root (e.g. caller's outer margin)"

  attr :checkbox_event, :string,
    default: nil,
    doc: "optional phx-click for an inline 'also do X' checkbox; nil = no checkbox"

  attr :checkbox_checked, :boolean, default: false, doc: "checked state of the optional checkbox"
  attr :checkbox_label, :string, default: nil, doc: "label for the optional checkbox"

  attr :rest, :global,
    doc: "forwarded to both action buttons — e.g. phx-target={@myself} from a LiveComponent"

  slot :caveat, required: true

  def confirm_action(assigns) do
    ~H"""
    <div
      id={@id}
      role="alert"
      aria-live="assertive"
      class={[
        "alert flex flex-col items-start gap-2",
        @variant == "warning" && "alert-warning",
        @variant == "error" && "alert-error",
        @class
      ]}
    >
      <label
        :if={@checkbox_event}
        class="flex cursor-pointer items-center gap-2 text-sm"
      >
        <input
          type="checkbox"
          class="checkbox checkbox-sm"
          phx-click={@checkbox_event}
          checked={@checkbox_checked}
        />
        <span>{@checkbox_label}</span>
      </label>
      <p class="text-sm">{render_slot(@caveat)}</p>
      <div class="flex flex-wrap gap-2">
        <.button
          type="button"
          variant={if @variant == "warning", do: "warning", else: "danger"}
          phx-click={@on_confirm}
          phx-value-id={@value}
          phx-disable-with={gettext("Working…")}
          {@rest}
        >
          {@confirm_label || gettext("Confirm")}
        </.button>
        <.button type="button" variant="ghost" phx-click={@on_cancel} {@rest}>
          {@cancel_label || gettext("Cancel")}
        </.button>
      </div>
    </div>
    """
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as radio, are best
  written directly in your templates.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  ```

  ## Select type

  When using `type="select"`, you must pass the `options` and optionally
  a `value` to mark which option should be preselected.

  ```heex
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```

  For more information on what kind of data can be passed to `options` see
  [`options_for_select`](https://hexdocs.pm/phoenix_html/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"

  attr :rest, :global,
    include:
      ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step aria-label aria-describedby aria-labelledby)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class="label">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={@class || "checkbox checkbox-sm"}
            {input_attrs(@errors, @id, @rest)}
          />{@label}
        </span>
      </label>
      <div :if={@errors != []} id={@id && "#{@id}-error"}>
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <select
          id={@id}
          name={@name}
          class={[@class || "w-full select", @errors != [] && (@error_class || "select-error")]}
          multiple={@multiple}
          {input_attrs(@errors, @id, @rest)}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Phoenix.HTML.Form.options_for_select(@options, @value)}
        </select>
      </label>
      <div :if={@errors != []} id={@id && "#{@id}-error"}>
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <textarea
          id={@id}
          name={@name}
          class={[
            @class || "w-full textarea",
            @errors != [] && (@error_class || "textarea-error")
          ]}
          {input_attrs(@errors, @id, @rest)}
        >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      </label>
      <div :if={@errors != []} id={@id && "#{@id}-error"}>
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label for={@id}>
        <span :if={@label} class="label mb-1">{@label}</span>
        <input
          type={@type}
          name={@name}
          id={@id}
          value={Phoenix.HTML.Form.normalize_value(@type, @value)}
          class={[
            @class || "w-full input",
            @errors != [] && (@error_class || "input-error")
          ]}
          {input_attrs(@errors, @id, @rest)}
        />
      </label>
      <div :if={@errors != []} id={@id && "#{@id}-error"}>
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  # Shared attribute wiring for every input clause (spread with
  # {input_attrs(@errors, @id, @rest)}): the caller's attributes, plus, when there are errors, the
  # control flagged invalid and pointed at its error node. A caller's own `aria-describedby` (a
  # hint beside the field) comes first and keeps the error node after it, so neither replaces the
  # other. With no errors, a caller's own `aria-invalid` stays.
  defp input_attrs(errors, id, rest) do
    error_node = errors != [] && id && "#{id}-error"

    described_by =
      [rest[:"aria-describedby"], error_node]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.join(" ")

    rest
    |> Map.put(:"aria-describedby", described_by != "" && described_by)
    |> then(&if errors != [], do: Map.put(&1, :"aria-invalid", "true"), else: &1)
  end

  # Helper used by inputs to generate form errors
  defp error(assigns) do
    ~H"""
    <p class="mt-1.5 flex gap-2 items-center text-sm text-error">
      <.icon name="hero-exclamation-circle" class="size-5" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  attr :class, :any, default: nil
  attr :home, :boolean, default: false
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class={[
      @actions != [] && "flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between sm:gap-6",
      "pb-4",
      @class
    ]}>
      <div class="min-w-0">
        <h1 class={[@home && "home-heading", !@home && "text-2xl font-semibold leading-tight"]}>
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="text-sm text-base-content/70">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  A small inline loading spinner (respects `prefers-reduced-motion`).

      <.spinner label="Checking services…" />
  """
  attr :class, :any, default: "size-5"
  # nil default + gettext in the body: a compile-time attr default can't be translated, so the
  # "Loading…" fallback is resolved per-request instead.
  attr :label, :string, default: nil

  def spinner(assigns) do
    assigns = assign(assigns, :label, assigns.label || gettext("Loading…"))

    ~H"""
    <span class="inline-flex items-center gap-2 text-base-content/70">
      <.icon name="hero-arrow-path" class={["motion-safe:animate-spin", @class]} />
      <span :if={@label} class="text-sm">{@label}</span>
    </span>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  attr :rest, :global,
    doc: "decorative by default (aria-hidden); pass aria-label/role for a meaningful icon"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} aria-hidden={icon_decorative(@rest)} {@rest} />
    """
  end

  # Heroicons are decorative by default — the label lives on the parent control — so hide them
  # from assistive tech to avoid double-announcing. A caller that gives the icon meaning
  # (aria-label or role, or its own aria-hidden) opts out.
  defp icon_decorative(rest) do
    if rest[:"aria-label"] || rest[:role] || Map.has_key?(rest, :"aria-hidden"),
      do: nil,
      else: "true"
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(CinderWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(CinderWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  A status badge with an icon **and** a text label — never colour alone (a11y). One
  source of truth for every pipeline / request / episode / grab / health state.

  `kind` selects the vocabulary; `status` is the state within it. Derived-state callers
  (episode, grab) resolve the atom themselves and pass it; `health` passes `:ok`,
  `{:warning, reason}`, or `{:error, reason}` (the reason becomes the hover title). A `health`
  error reads "Unreachable", except a per-indexer row's `{:native_indexer, state, at}`, which
  reads as the `indexer` kind reads `state`.

  ## Examples

      <.status_badge kind={:movie} status={:downloading} />
      <.status_badge kind={:request} status={:pending} />
      <.status_badge kind={:episode} status={:wanted} />
      <.status_badge kind={:grab} status={:downloaded} />
      <.status_badge kind={:health} status={{:error, :timeout}} />
  """
  attr :kind, :atom,
    required: true,
    values: [:movie, :series, :request, :episode, :grab, :health, :monitored, :indexer]

  attr :status, :any, required: true
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :progress, :float, default: nil
  attr :speed, :integer, default: nil
  attr :eta, :integer, default: nil

  attr :paused_at, DateTime,
    default: nil,
    doc: "when the download client paused this download (`download_paused_at`), if it did"

  attr :rest, :global

  def status_badge(assigns) do
    client_paused? = client_paused?(assigns.kind, assigns.status, assigns.paused_at)

    {label, color, icon} =
      if client_paused?,
        do: {gettext("Paused by download client"), "badge-warning", "hero-pause-circle"},
        else: badge_spec(assigns.kind, assigns.status)

    assigns =
      assign(assigns,
        label: label,
        color: color,
        icon: icon,
        client_paused?: client_paused?,
        title: badge_title(assigns.kind, assigns.status)
      )

    ~H"""
    <div
      :if={operation_badge?(@kind, @status)}
      id={@id}
      class={["min-w-32 space-y-1 status-badge", @class]}
      role="status"
      phx-hook={if @id, do: "Kindle"}
      data-kindle={if @id, do: "#{@color}|#{@label}"}
      {@rest}
    >
      <div class="flex items-center gap-1 text-sm">
        <.icon name={@icon} class="size-4" />{@label}
      </div>
      <progress
        :if={is_number(@progress)}
        class={["progress w-full", progress_color(@client_paused?)]}
        value={@progress * 100}
        max="100"
        aria-label={@label}
      >{round(@progress * 100)}%</progress>
      <progress
        :if={is_nil(@progress)}
        class={["progress w-full", progress_color(@client_paused?)]}
        aria-label={@label}
      />
      <p :if={is_number(@progress)} class="text-xs tabular-nums">{round(@progress * 100)}%</p>
      <p
        :if={not @client_paused? and (@speed || @eta)}
        class="text-xs tabular-nums text-base-content/70"
      >
        {[format_speed(@speed), format_eta(@eta)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")}
      </p>
    </div>
    <span
      :if={!operation_badge?(@kind, @status)}
      id={@id}
      class={["badge badge-sm gap-1 shrink-0 status-badge", @color, @class]}
      title={@title}
      phx-hook={if @id, do: "Kindle"}
      data-kindle={if @id, do: "#{@color}|#{@label}"}
      {@rest}
    >
      <.icon name={@icon} class="size-3.5" />{@label}
    </span>
    """
  end

  defp operation_badge?(:movie, status)
       when status in [:searching, :downloading, :downloaded, :upgrading],
       do: true

  defp operation_badge?(:grab, status) when status in [:downloading, :downloaded], do: true
  defp operation_badge?(_, _), do: false

  # A mark left on a row that has moved on (importing, searching) says nothing about it.
  defp client_paused?(:movie, status, %DateTime{}) when status in [:downloading, :upgrading],
    do: true

  defp client_paused?(:grab, :downloading, %DateTime{}), do: true
  defp client_paused?(_kind, _status, _paused_at), do: false

  defp progress_color(true), do: "progress-warning"
  defp progress_color(false), do: "progress-info"

  defp format_speed(nil), do: nil

  defp format_speed(speed) do
    gettext("%{speed} MB/s", speed: :erlang.float_to_binary(speed / 1_000_000, decimals: 1))
  end

  defp format_eta(nil), do: nil

  defp format_eta(eta) when eta < 3_600 do
    gettext("%{minutes}m %{seconds}s remaining", minutes: div(eta, 60), seconds: rem(eta, 60))
  end

  defp format_eta(eta),
    do:
      gettext("%{hours}h %{minutes}m remaining",
        hours: div(eta, 3_600),
        minutes: rem(div(eta, 60), 60)
      )

  # movie pipeline status
  defp badge_spec(:movie, :requested), do: {gettext("Requested"), "badge-neutral", "hero-clock"}

  defp badge_spec(:movie, :searching),
    do: {gettext("Searching"), "badge-info", "hero-magnifying-glass"}

  defp badge_spec(:movie, :downloading),
    do: {gettext("Downloading"), "badge-info", "hero-arrow-down-tray"}

  defp badge_spec(:movie, :downloaded), do: {gettext("Importing"), "badge-accent", "hero-check"}

  defp badge_spec(:movie, :available),
    do: {gettext("Available"), "badge-success", "hero-check-circle"}

  defp badge_spec(:movie, :no_match),
    do: {gettext("No match"), "badge-warning", "hero-magnifying-glass"}

  defp badge_spec(:movie, :search_failed),
    do: {gettext("Search failed"), "badge-error", "hero-exclamation-triangle"}

  defp badge_spec(:movie, :import_failed),
    do: {gettext("Import failed"), "badge-error", "hero-exclamation-triangle"}

  defp badge_spec(:movie, :cancelled), do: {gettext("Cancelled"), "badge-error", "hero-x-circle"}

  defp badge_spec(:movie, :upgrading),
    do: {gettext("Upgrading"), "badge-info", "hero-arrow-up-circle"}

  # parked mid post-download verification (`Movie.verification_hold_origin` set) — a
  # distinct hold from a plain :import_failed, surfaced via `Catalog.Attention.classify/1`.
  defp badge_spec(:movie, :verification_hold),
    do: {gettext("Needs verification"), "badge-warning", "hero-exclamation-triangle"}

  # held at search time on unsatisfiable Anime preferences (`anime_hold_reason` set) —
  # distinct from a not-yet-swept "Requested"/"Searching"; needs the operator's fix, which lifts it
  # once preferences become satisfiable (`Catalog.Attention.classify/1`).
  defp badge_spec(kind, :anime_hold) when kind in [:movie, :series],
    do: {gettext("Needs preferences"), "badge-warning", "hero-pause-circle"}

  # request / composite discovery state
  defp badge_spec(:request, :pending), do: {gettext("Pending"), "badge-warning", "hero-clock"}
  defp badge_spec(:request, :approved), do: {gettext("Approved"), "badge-info", "hero-check"}
  defp badge_spec(:request, :denied), do: {gettext("Denied"), "badge-error", "hero-x-circle"}

  defp badge_spec(:request, :available),
    do: {gettext("Available"), "badge-success", "hero-check-circle"}

  # A season still airing whose aired episodes are all on the media server: it keeps its Request
  # button, so the icon differs from Available's.
  defp badge_spec(:request, :up_to_date_airing),
    do: {gettext("Up to date, airing"), "badge-success", "hero-signal"}

  # A book target the acquisition pipeline parked with an exact `hold_reason` — a dead download, a
  # refused payload, a rejected submission. Never auto-grabbed again, so it needs an operator, and
  # it must not keep reading "Approved".
  defp badge_spec(:request, :held),
    do: {gettext("Needs attention"), "badge-error", "hero-exclamation-triangle"}

  # A linked book target with no live request pointed at it, still `:unmonitored` — B5's
  # pause/resume control is the only future writer of this combination. Same label/color/icon as
  # the series/season `kind={:monitored}` false case, so "paused" reads identically everywhere.
  defp badge_spec(:request, :unmonitored),
    do: {gettext("Unmonitored"), "badge-ghost", "hero-eye-slash"}

  # episode derived-state
  defp badge_spec(:episode, :available),
    do: {gettext("Available"), "badge-success", "hero-check-circle"}

  defp badge_spec(:episode, :downloading),
    do: {gettext("Downloading"), "badge-info", "hero-arrow-down-tray"}

  defp badge_spec(:episode, :wanted), do: {gettext("Wanted"), "badge-warning", "hero-eye"}
  defp badge_spec(:episode, :upcoming), do: {gettext("Upcoming"), "badge-ghost", "hero-calendar"}

  # The sweep exhausted its search attempts and skips this episode until a manual Search or,
  # with the Rehunter on, its first pass after the cooldown.
  defp badge_spec(:episode, :search_parked),
    do: {gettext("Search failed"), "badge-error", "hero-exclamation-triangle"}

  # grab state
  defp badge_spec(:grab, :downloading),
    do: {gettext("Downloading"), "badge-info", "hero-arrow-down-tray"}

  defp badge_spec(:grab, :downloaded), do: {gettext("Importing"), "badge-success", "hero-check"}

  defp badge_spec(:grab, :needs_mapping),
    do: {gettext("Needs mapping"), "badge-warning", "hero-exclamation-triangle"}

  defp badge_spec(:grab, :verification_blocked),
    do: {gettext("Needs verification"), "badge-warning", "hero-exclamation-triangle"}

  # series monitoring (boolean flag, not pipeline state) — icon + label so it isn't colour-alone
  defp badge_spec(:monitored, true), do: {gettext("Monitored"), "badge-success", "hero-eye"}

  defp badge_spec(:monitored, false),
    do: {gettext("Unmonitored"), "badge-ghost", "hero-eye-slash"}

  # service health
  defp badge_spec(:health, :ok), do: {gettext("OK"), "badge-success", "hero-check-circle"}

  defp badge_spec(:health, {:warning, _reason}),
    do: {gettext("Warning"), "badge-warning", "hero-exclamation-triangle"}

  # A dashboard per-indexer row the admin must act on: its state names no network failure, so the
  # badge takes the words and icon the indexers table in `/settings` gives that state (#1799).
  defp badge_spec(:health, {:error, {:native_indexer, state, _at}}),
    do: badge_spec(:indexer, state)

  defp badge_spec(:health, {:error, _reason}),
    do: {gettext("Unreachable"), "badge-error", "hero-exclamation-triangle"}

  # A configured indexer's `IndexerState` state (#1660): grey when the admin turned it off, else
  # the colour `Cinder.Health.native_indexer_level/1` gives the dashboard's per-indexer rows. A
  # state that function does not name reads yellow.
  defp badge_spec(:indexer, :disabled),
    do: {gettext("Disabled"), "badge-ghost", "hero-pause-circle"}

  defp badge_spec(:indexer, state) do
    case Cinder.Health.native_indexer_level(state) do
      :ok -> {gettext("OK"), "badge-success", "hero-check-circle"}
      :warning -> {gettext("Warning"), "badge-warning", "hero-exclamation-triangle"}
      :error -> {gettext("Needs attention"), "badge-error", "hero-exclamation-circle"}
    end
  end

  # safe fallback — a view must never crash over an unmapped state
  defp badge_spec(_kind, status),
    do: {humanize_status(status), "badge-neutral", "hero-question-mark-circle"}

  defp badge_title(:health, {:warning, reason}), do: health_reason(reason)
  defp badge_title(:health, {:error, reason}), do: health_reason(reason)
  defp badge_title(_kind, _status), do: nil

  @doc """
  Maps a service-health error reason to a short, human-readable string. Used both
  for the badge's hover title and for the visible reason text on `/dashboard`.
  """
  def health_reason(:not_configured), do: gettext("Not configured")
  def health_reason(:none_reachable), do: gettext("None reachable")
  def health_reason(:timeout), do: gettext("Timed out")
  def health_reason(:nxdomain), do: gettext("Host not found")
  def health_reason(:ehostunreach), do: gettext("Host unreachable")
  def health_reason(:econnrefused), do: gettext("Connection refused")
  def health_reason(:closed), do: gettext("Connection closed")

  def health_reason(:token_rejected), do: gettext("plex.tv rejected the Plex token")

  # `Cinder.Accounts.PlexAuth.SignInProbe` names the step that failed; the reason reads the same
  # without it.
  def health_reason({step, reason})
      when step in [:owner_account, :server_machine_id, :server_shares],
      do: health_reason(reason)

  def health_reason({:sabnzbd_config, warnings}),
    do: Enum.map_join(warnings, " ", &sabnzbd_warning/1)

  # Placed above the generic integer-tuple clauses below — `count` is an integer, so it would
  # otherwise render as a bogus "HTTP <count>".
  def health_reason({:undecryptable_secrets, count}) do
    ngettext(
      "1 stored secret can't be decrypted. The encryption key changed; re-enter it in Settings.",
      "%{count} stored secrets can't be decrypted. The encryption key changed; re-enter them in Settings.",
      count
    )
  end

  # Placed above the generic integer-tuple clauses below for the same reason as
  # {:undecryptable_secrets, _}: `count` counts configured indexers (#1657).
  def health_reason({:undecryptable_indexer_secrets, count}) do
    ngettext(
      "1 indexer's credentials can't be decrypted. Re-enter them for that indexer in Settings, under Indexers.",
      "%{count} indexers' credentials can't be decrypted. Re-enter them for each indexer in Settings, under Indexers.",
      count
    )
  end

  def health_reason({:undecryptable_secrets, settings, indexers}),
    do:
      health_reason({:undecryptable_secrets, settings}) <>
        " " <> health_reason({:undecryptable_indexer_secrets, indexers})

  # The built-in indexer source (#1657): its reasons and each per-indexer row's state.
  def health_reason(:no_indexer_added), do: gettext("No indexer added")
  def health_reason(:no_indexer_enabled), do: gettext("No indexer is enabled")

  # Only `/setup`'s Indexers requirement gives it, on its checklist row and its Test badge.
  def health_reason(:no_protocol_match),
    do: gettext("No usable indexer uses the same protocol as a working download client.")

  def health_reason({:native_indexers, listed, more, at}),
    do: CinderWeb.IndexerStateText.indexers(listed, more, at)

  def health_reason({:native_indexer, state, at}),
    do: CinderWeb.IndexerStateText.detail(state, at)

  # Placed above the generic integer-tuple clauses below for the same reason as
  # {:undecryptable_secrets, _}: `paths` is a list, not an HTTP status.
  def health_reason({:retained_sidecars, paths}) do
    intro =
      ngettext(
        "1 sidecar file was kept aside because Cinder could not prove it owned the file. Review it and delete it if it is not yours:",
        "%{count} sidecar files were kept aside because Cinder could not prove it owned them. Review them and delete them if they are not yours:",
        length(paths)
      )

    intro <> " " <> preview_paths(paths)
  end

  # A walk `Cinder.Library.BoundedWalk` counts as stuck (#948). It may be a healthy walk whose
  # page closed mid-walk (#1168), so the text never says the folder missed a deadline. The guard
  # refuses only a new walk keyed to the same folder, and some reads of a folder skip the guard
  # (`Sidecars.sweep_temps/2`), so Cinder "can" refuse them: an import from a download folder
  # nested inside this one is keyed to that one.
  def health_reason({:stuck_walk, :download_folder, path}),
    do:
      gettext(
        "A read under %{path} has not returned. Its mount may be wedged or slow, or the page that started the read may have closed. Until it returns, Cinder can refuse new reads of this folder, imports from it included.",
        path: path
      )

  def health_reason({:stuck_walk, :folder, path}),
    do:
      gettext(
        "A read under %{path} has not returned. Its mount may be wedged or slow, or the page that started the read may have closed. Until it returns, Cinder can refuse new reads of this folder.",
        path: path
      )

  def health_reason({:stuck_walk, :unknown_root}),
    do:
      gettext(
        "A folder read that was running when Cinder's folder-read guard restarted has not returned. Its folder is unknown."
      )

  # More walks than the cap can be stuck at once, so the refusal lasts until fewer than two remain,
  # not until one returns. The guard then refuses every walk under any folder, but some folder
  # reads skip it, so Cinder "can" refuse them.
  def health_reason(:stuck_walk_cap),
    do:
      gettext(
        "Two or more folder reads have not returned, so until fewer than two remain, Cinder can refuse any new folder read, imports from every download folder included."
      )

  def health_reason({:path_mapping_local_prefix_unreadable, path}),
    do: gettext("Local path prefix is not an existing readable directory: %{path}", path: path)

  # Service impls emit namespaced status tuples ({:prowlarr_status, 401}, {:qbittorrent_status, n},
  # …) as well as the bare {:status, n}, so match any 2-tuple whose second element is an HTTP code.
  def health_reason({_tag, status}) when is_integer(status) and status in [401, 403],
    do: gettext("Authentication failed")

  def health_reason({_tag, status}) when is_integer(status),
    do: gettext("HTTP %{status}", status: status)

  def health_reason({:error, reason}), do: health_reason(reason)

  # Unwrap transport/HTTP error structs, e.g. %Req.TransportError{reason: :econnrefused},
  # so the visible reason reads "Connection refused" rather than a raw struct dump.
  def health_reason(%{reason: reason}), do: health_reason(reason)
  def health_reason(%{__exception__: true}), do: gettext("Check failed")
  def health_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 80)
  def health_reason(reason), do: reason |> inspect() |> String.slice(0, 80)

  # Up to 3 paths, comma-joined, with a "+N more" suffix once there are more than that — enough
  # to identify the affected release without turning the warning row into a wall of text.
  defp preview_paths(paths) do
    case Enum.split(paths, 3) do
      {shown, []} ->
        Enum.join(shown, ", ")

      {shown, rest} ->
        Enum.join(shown, ", ") <> " " <> gettext("(+%{count} more)", count: length(rest))
    end
  end

  defp sabnzbd_warning({:folder_max_length, length}),
    do: gettext("Folder name limit is %{length}; raise it to 246 or higher.", length: length)

  defp sabnzbd_warning({:duplicate_handling, :series, _mode}),
    do:
      gettext("Series duplicate detection is enabled; turn it off or exclude Cinder's category.")

  defp sabnzbd_warning({:duplicate_handling, :pause_on_duplicates, _mode}),
    do: gettext("Pause on Duplicates is enabled; turn it off or exclude Cinder's category.")

  defp sabnzbd_warning(warning), do: inspect(warning)

  @doc """
  Inline "deny request" form: an optional free-text reason, a danger submit, and an optional
  Cancel button. One component for the three near-identical deny forms (the `/requests` bulk
  bar + per-row, and the `/dashboard` queue). Pass `id` to deny a single request (rendered as
  a hidden `_id`); omit it for the bulk action.

  ## Examples

      <.deny_form event="deny" id={r.id} reason_label={gettext("Denial reason")}
        submit_label={gettext("Confirm deny")} on_cancel="dismiss_deny" />
      <.deny_form event="deny_selected" reason_label={gettext("Denial reason for the selected requests")}
        submit_label={gettext("Deny selected")} class="flex-1" />
  """
  attr :event, :string, required: true
  attr :id, :any, default: nil, doc: "request id → hidden _id; omit for the bulk form"
  attr :reason_label, :string, required: true
  attr :submit_label, :string, required: true
  attr :on_cancel, :string, default: nil, doc: "cancel event; nil renders no Cancel button"
  attr :class, :any, default: nil
  attr :rest, :global

  def deny_form(assigns) do
    ~H"""
    <form phx-submit={@event} class={["flex flex-wrap items-center gap-2", @class]} {@rest}>
      <input :if={@id} type="hidden" name="_id" value={@id} />
      <input
        type="text"
        name="reason"
        placeholder={gettext("Reason (optional)")}
        aria-label={@reason_label}
        class="input input-sm input-bordered flex-1"
      />
      <.button variant="danger" size="sm" type="submit" phx-disable-with={gettext("Denying…")}>
        {@submit_label}
      </.button>
      <.button :if={@on_cancel} type="button" variant="ghost" size="sm" phx-click={@on_cancel}>
        {gettext("Cancel")}
      </.button>
    </form>
    """
  end

  defp humanize_status(status) when is_atom(status),
    do: status |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  defp humanize_status(status), do: inspect(status)

  @doc """
  A poster card for a movie or TV result/record. Renders the TMDB poster (or a
  "No poster" placeholder), the title + optional year, an optional film/TV corner
  chip, and an action affordance via the inner block (Add button, status badge,
  season-picker link, admin controls). Single source of truth for the discover/
  library poster card — replaces the duplicated `movie_card`/`series_card`.

  `poster_path` is the TMDB path fragment (`/abc.jpg`); the full URL is built here.

  ## Examples

      <.media_card poster_path={m.poster_path} title={m.title} year={m.year} type={:movie}>
        <.status_badge kind={:movie} status={m.status} />
      </.media_card>
  """
  attr :id, :string,
    default: nil,
    doc:
      "set when :for-iterated with no keyed wrapper (e.g. DiscoverComponents.media_grid/1). " <>
        "Measured only on /library's rows, keyed by an id on a wrapper (#1234): under " <>
        "prefers-reduced-motion, a live insert can leave a keyless card whose new poster is " <>
        "still loading on the previous title's poster for one frame in Chromium, where a " <>
        "keyed one shows the placeholder"

  attr :poster_path, :string, default: nil
  attr :title, :string, required: true
  attr :year, :integer, default: nil
  attr :type, :atom, default: nil, values: [nil, :movie, :tv, :person, :collection]
  slot :inner_block

  def media_card(assigns) do
    ~H"""
    <div id={@id} class="card bg-base-200 shadow-sm">
      <figure class="poster-frame relative overflow-hidden">
        <div
          class="poster-fallback grid aspect-[2/3] w-full place-items-center text-sm text-base-content"
          style={poster_fallback_style(@title)}
        >
          <span class="poster-fallback-text">{gettext("No poster")}</span>
        </div>
        <img
          :if={@poster_path}
          src={poster_url(@poster_path)}
          alt={@title}
          data-poster
          loading="lazy"
          decoding="async"
          class="absolute inset-0 h-full w-full object-cover"
        />
        <span
          :if={@type}
          class="badge badge-sm absolute left-2 top-2 gap-1 border-0 bg-base-100"
        >
          <.icon name={type_icon(@type)} class="size-3" />{type_label(@type)}
        </span>
      </figure>
      <div class="card-body gap-2 p-3">
        <h3 class="text-sm font-semibold leading-tight">
          {@title}
          <span :if={@year} class="font-normal text-base-content/70">({@year})</span>
        </h3>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  defp type_icon(:movie), do: "hero-film"
  defp type_icon(:tv), do: "hero-tv"
  defp type_icon(:person), do: "hero-user"
  defp type_icon(:collection), do: "hero-rectangle-stack"
  defp type_label(:movie), do: gettext("Film")
  defp type_label(:tv), do: gettext("TV")
  defp type_label(:person), do: gettext("Person")
  defp type_label(:collection), do: gettext("Collection")

  # Lightness is theme-aware, not pinned dark: the function below emits only the per-title
  # --poster-hue/--poster-hue2 custom properties (keeping the identity hue — same
  # `:erlang.phash2(title, 360_000)` and `hue + 40` split — untouched); app.css owns two
  # gradients keyed off `.poster-fallback` and `[data-theme=light] .poster-fallback`, a dark
  # ramp (hsl(*, 55%, 26%) -> hsl(*, 55%, 14%)) and a light ramp on the same hues (hsl(*, 45%,
  # 88%) -> hsl(*, 45%, 80%)), so the tile always tracks its own theme instead of a dark tile
  # floating on warm paper (#599). That lets the "No poster" label use the theme's own
  # `text-base-content` instead of a pinned `text-white`. Worst-case measured contrast
  # (base-content vs. the ramp stop closest to it in lightness, across all 360 hues): dark
  # 4.850:1 (hue 60, 93% content over the 26% stop), light 8.813:1 (hue 240, 22% content over
  # the 80% stop) — both clear WCAG AA's 4.5:1 for body text, dark with real margin this time
  # instead of "only just".
  defp poster_fallback_style(title) do
    hue = :erlang.phash2(title, 360_000) |> rem(360)
    hue2 = rem(hue + 40, 360)
    "--poster-hue: #{hue}; --poster-hue2: #{hue2};"
  end

  @doc """
  Builds a full TMDB image URL from a `poster_path` fragment (`/abc.jpg`). `size`
  is the TMDB image size token — `"w342"` for cards (default), `"w92"` for thumbnails.
  """
  def poster_url(path, size \\ "w342"), do: @image_base <> size <> path

  @doc """
  Hero poster for a title's own detail/discovery page (movie, series, person, collection) — the
  larger portrait next to the page header, distinct from `media_card`'s grid card. The "No
  poster" placeholder is always rendered as a base layer with the image layered on top, so a
  poster that fails to load (TMDB 404, blocked CDN, network error) degrades to the exact same
  box as a title with no poster at all, instead of the browser's broken-image glyph sitting
  next to the alt text.
  """
  attr :poster_path, :string, default: nil
  attr :title, :string, required: true

  def detail_poster(assigns) do
    ~H"""
    <div class="poster-frame relative aspect-[2/3] w-40 shrink-0 overflow-hidden rounded bg-base-300">
      <div class="grid h-full w-full place-items-center text-sm text-base-content/70">
        <span class="poster-fallback-text">{gettext("No poster")}</span>
      </div>
      <img
        :if={@poster_path}
        src={poster_url(@poster_path)}
        alt={@title}
        data-poster
        loading="lazy"
        decoding="async"
        class="absolute inset-0 h-full w-full object-cover"
      />
    </div>
    """
  end

  @doc """
  Small (`w-12`) poster thumbnail for a list row — the admin approval queue and the requests
  list. Distinct from `detail_poster`'s larger hero treatment: a plain fixed-size box, not a
  "No poster" label (there's no room to set that text at this size). Same base-layer-plus-
  overlay technique, so a poster that fails to load degrades to the same empty box as a title
  with no poster at all, instead of the browser's broken-image glyph in the middle of a list row.
  """
  attr :poster_path, :string, default: nil
  attr :title, :string, required: true

  def thumb_poster(assigns) do
    ~H"""
    <div class="relative aspect-[2/3] w-12 shrink-0 overflow-hidden rounded bg-base-300">
      <img
        :if={@poster_path}
        src={poster_url(@poster_path, "w92")}
        alt={@title}
        data-poster
        loading="lazy"
        decoding="async"
        class="absolute inset-0 h-full w-full object-cover"
      />
    </div>
    """
  end

  @doc """
  The per-title Audio `<select>` shared across the request/edit surfaces: four options
  (Original / French / French + original / Any) with values `"original"` / `"french"` /
  `"dual"` / `"any"`. For an Anime title this same pick also drives the Anime audio mode
  (see `Cinder.Acquisition.AnimePreferences`). `value` is the currently-selected option
  (the matching option gets `selected`); pass `original_label` to show a language-qualified
  label like "Original (English)". The enclosing `<form>` carries the `phx-change`/`phx-submit`
  binding.

      <.language_select value={@preferred_language} />
      <.language_select original_label={original_option_label(@original_language)} />
  """
  attr :value, :string, default: nil
  attr :class, :any, default: "select select-sm w-full"
  attr :original_label, :string, default: nil
  attr :rest, :global

  def language_select(assigns) do
    ~H"""
    <select name="preferred_language" class={@class} aria-label={gettext("Audio")} {@rest}>
      <option value="original" selected={@value == "original"}>
        {@original_label || language_label("original")}
      </option>
      <option value="french" selected={@value == "french"}>{language_label("french")}</option>
      <option value="dual" selected={@value == "dual"}>{language_label("dual")}</option>
      <option value="any" selected={@value == "any"}>{language_label("any")}</option>
    </select>
    """
  end

  @doc "Human label for a per-title Audio pick value; the labels shown by `language_select/1`."
  def language_label("french"), do: gettext("French")
  def language_label("dual"), do: gettext("French + original")
  def language_label("any"), do: gettext("Any language")
  def language_label(_original_or_other), do: gettext("Original")

  @doc "Label for a non-default Audio pick, or `nil` for a plain \"original\" request (so a badge can hide itself)."
  def audio_pick_label(pick) when pick in [nil, "original"], do: nil
  def audio_pick_label(pick), do: language_label(pick)

  attr :name, :string, default: "proposed_profile_id"
  attr :value, :any, default: nil
  attr :profiles, :list, required: true
  attr :include_auto, :boolean, default: true
  attr :class, :any, default: "select select-sm w-full"
  attr :rest, :global

  def media_profile_select(assigns) do
    ~H"""
    <select name={@name} class={@class} aria-label={gettext("Media profile")} {@rest}>
      <option :if={@include_auto} value="auto" selected={@value in [nil, :auto, "auto"]}>
        {gettext("Auto")}
      </option>
      <option
        :for={profile <- @profiles}
        value={profile.id}
        selected={to_string(@value) == to_string(profile.id)}
      >
        {profile.name}
      </option>
    </select>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :profiles, :list, required: true
  attr :include_auto, :boolean, default: true
  attr :class, :any, default: "select select-sm w-full"

  def profile_select(assigns) do
    options =
      Enum.map(assigns.profiles, &{&1.name, &1.id})
      |> then(fn options ->
        if assigns.include_auto, do: [{gettext("Auto"), "auto"} | options], else: options
      end)

    assigns = assign(assigns, :options, options)

    ~H"""
    <.input
      field={@field}
      type="select"
      label={gettext("Media profile")}
      options={@options}
      class={@class}
    />
    """
  end

  attr :id, :string, required: true
  attr :summary, :map, required: true

  def profile_summary(assigns) do
    ~H"""
    <div
      id={@id}
      data-selected={@summary.selected}
      data-effective={@summary.effective}
      class="text-xs leading-relaxed text-base-content/60"
    >
      <span class="font-medium text-base-content/75">
        {profile_label(@summary.selected)} <span aria-hidden="true">→</span>
        <span class="sr-only">{gettext("effective")}</span> {profile_label(@summary.effective)}
      </span>
      <span :if={@summary.suggestion}>
        · {gettext("%{profile} suggested by %{evidence}. Auto remains %{effective} until selected.",
          profile: profile_label(@summary.suggestion),
          evidence: evidence_label(@summary.evidence),
          effective: profile_label(@summary.effective)
        )}
      </span>
    </div>
    """
  end

  defp profile_label(:auto), do: gettext("Auto")
  defp profile_label(:standard), do: gettext("Standard")
  defp profile_label(:anime), do: gettext("Anime")

  defp evidence_label(evidence) do
    Enum.map_join(evidence, gettext(" and "), &evidence_item_label/1)
  end

  defp evidence_item_label(:japanese_animation), do: gettext("Japanese animation")
  defp evidence_item_label(:absolute_episode_group), do: gettext("an absolute episode group")

  @doc """
  Human label for a TV season number: "Specials" for season 0, "Season N" otherwise.
  """
  def season_label(0), do: gettext("Specials")
  def season_label(n), do: gettext("Season %{number}", number: n)
end
