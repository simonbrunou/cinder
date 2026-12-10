defmodule CinderWeb.IndexersNotice do
  @moduledoc """
  The status line of `CinderWeb.IndexersComponent` (`#indexers-notice`, `role="status"`) and
  the words of a finished Test on it.

  A notice is a text, or, after a Test whose captcha answer read `:captcha_expired` (#1934),
  the text with the id of the row that Test ran on. Such a notice renders "Show a new captcha"
  (`#indexers-notice-captcha`) after the status line, outside it. The button sends the
  component `"new_captcha"` with that id. The component writes every other notice as a text,
  so any later notice removes the button.
  """
  use CinderWeb, :html

  alias CinderWeb.IndexerStateText

  @typedoc "What the line shows: nothing yet, a text, or a text with a row's new-captcha button."
  @type t :: nil | String.t() | %{text: String.t(), new_captcha: pos_integer()}

  @doc """
  The notice of a Test's finish for `row`, a row the page lists: `test_text/2`'s text, with the
  row's id for the button when the Test read `:captcha_expired`.
  """
  @spec test_finished(%{id: pos_integer(), name: String.t()}, term()) :: t()
  def test_finished(row, {:ok, %{outcome: :captcha_expired}} = result),
    do: %{text: test_text(row, result), new_captcha: row.id}

  def test_finished(row, result), do: test_text(row, result)

  @doc """
  The words of `Native.test_indexer/1`'s answers: the stored outcome, a refusal for a feature
  Native lacks, a result dropped after an edit, an indexer gone or no longer decryptable, and
  the rest (a deadline, a crash, a failed write).
  """
  @spec test_text(%{name: String.t()}, term()) :: String.t()
  def test_text(row, {:ok, %{outcome: outcome}}),
    do:
      gettext("Test of %{name}: %{outcome}.",
        name: row.name,
        outcome: IndexerStateText.test_outcome(outcome)
      )

  def test_text(row, {:error, {:not_supported, _feature} = state}),
    do:
      gettext("Test of %{name}: %{outcome}.",
        name: row.name,
        outcome: IndexerStateText.detail(state, nil)
      )

  def test_text(row, {:error, :dropped}),
    do:
      gettext("Test of %{name} stored nothing: the indexer changed while it ran.",
        name: row.name
      )

  # Another page deleted it, or its secrets stopped decrypting, after this page read the rows:
  # a new click cannot work, so the notice says why instead of "Try again". The read on the
  # finish drops a deleted row.
  def test_text(row, {:error, :not_found}),
    do: gettext("%{name} no longer exists.", name: row.name)

  def test_text(row, {:error, :undecryptable_secrets}),
    do:
      gettext("Test of %{name}: %{outcome}.",
        name: row.name,
        outcome: IndexerStateText.detail(:undecryptable, nil)
      )

  def test_text(row, _error),
    do: gettext("Test of %{name} did not finish. Try again.", name: row.name)

  attr :notice, :any, required: true, doc: "a `t:t/0`"
  attr :myself, :any, required: true, doc: "the component the button's event goes to"

  @doc "The status line, then the button its notice carries, if any."
  def notice_line(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <p id="indexers-notice" role="status" class="text-sm">{text(@notice)}</p>
      <.button
        :if={is_map(@notice)}
        type="button"
        variant="neutral"
        size="xs"
        id="indexers-notice-captcha"
        phx-click="new_captcha"
        phx-value-id={@notice.new_captcha}
        phx-target={@myself}
      >
        {gettext("Show a new captcha")}
      </.button>
    </div>
    """
  end

  defp text(%{text: text}), do: text
  defp text(text), do: text
end
