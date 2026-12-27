defmodule Cinder.Catalog.Attention do
  @moduledoc """
  Operator attention: the one classification of a movie, TV grab or series that every pipeline
  surface reads. `classify/1` answers, per item:

    * `phase`: `:active` (Cinder is working on it), `:attention` (it needs attention: `/activity`
      offers an action or names a fix that resolves it), `:waiting` (it waits on a change the
      operator does not make; no item classifies as waiting today. `GLOSSARY.md`'s one waiting
      item is a title a poller holds while every indexer that could take its search was skipped,
      in backoff or cut by the search deadline. The poller keeps that hold in its memory, which
      this module does not read) or `:idle` (nothing in progress);
    * `reason`: why it needs attention or waits (`nil` otherwise);
    * `badge`: the `<.status_badge>` status it wears (`nil` for a book target);
    * `actions`: its offered actions, one atom per operator function, in render order;
    * `fix`: where the operator makes the change that clears it, when that change is on another
      page (`nil` otherwise): `:detail_page` (the title's Audio pick and profile) or
      `:subtitle_settings` (the subtitle languages in Settings).

  A series classifies only on its search-time anime hold: its downloads classify as grabs.

  Buttons render from `actions`, and each operator function refuses an item that does not offer
  its action (`offers?/2`), so a view and the write it triggers can never disagree. A view picks
  its copy from `{action, reason}`: `:retry` with reason `:verification_hold` reads "Retry
  verification".

  | Action | Operator function |
  |---|---|
  | movie `:retry` | `MovieLifecycle.retry/1` |
  | movie `:cancel` | `MovieLifecycle.cancel/2` |
  | movie `:cancel_upgrade` | `MovieLifecycle.abort_upgrade/2` |
  | movie `:manual_search` | `ManualGrab.manual_grab_movie/2` |
  | grab `:retry_mapping` | `Grabs.retry_grab_mapping/1` |
  | grab `:retry_verification` | `Grabs.retry_grab_verification/1` |
  | grab `:import_anyway` | `Grabs.import_grab_anyway/2` |
  | grab `:discard` | `Grabs.cancel_mapping_grab/1` |
  | grab `:cancel` | `Grabs.cancel_grab/1` |

  A residual-files grab's per-file decisions stay with `Cinder.Download.TvPoller`. Book targets
  classify through `Cinder.Books.Attention` into the same struct, and `counts/0` tallies them too.
  """

  import Ecto.Query

  alias Cinder.Books.Attention, as: BookAttention
  alias Cinder.Books.{BookGrab, BookTarget}
  alias Cinder.Catalog.{Grab, GrabFile, Grabs, Movie, MovieLifecycle, Series}
  alias Cinder.Repo

  @enforce_keys [:phase]
  defstruct [:phase, :reason, :badge, :fix, actions: []]

  @type phase :: :active | :attention | :waiting | :idle

  @type fix :: :detail_page | :subtitle_settings

  @typedoc "An offered action: one atom per operator function (see the tables above and in `Cinder.Books.Attention`)."
  @type action ::
          :retry
          | :cancel
          | :cancel_upgrade
          | :manual_search
          | :retry_mapping
          | :retry_verification
          | :import_anyway
          | :discard
          | :clear_blocklist
          | :replace
          | :pause
          | :resume

  @type t :: %__MODULE__{
          phase: phase(),
          reason: atom() | nil,
          badge: atom() | nil,
          actions: [action()],
          fix: fix() | nil
        }

  @doc "Classifies a movie, a TV grab or a series. Pure: reads only the struct's loaded fields."
  @spec classify(Movie.t() | Grab.t() | Series.t()) :: t()
  def classify(%Movie{status: status} = movie) do
    cond do
      anime_held?(movie) ->
        anime_hold(movie.anime_hold_reason, [:cancel])

      verification_hold?(movie) ->
        attention(:verification_hold, :verification_hold, [:retry, hold_release(movie)])

      status in MovieLifecycle.parked_statuses() ->
        attention(status, status, [:retry, :manual_search])

      status == :upgrading ->
        active(status, [:cancel_upgrade])

      status in MovieLifecycle.pipeline_statuses() ->
        active(status, [:cancel])

      status == :available ->
        %__MODULE__{phase: :idle, badge: status, actions: [:manual_search]}

      status == :cancelled ->
        %__MODULE__{phase: :idle, badge: status}
    end
  end

  def classify(%Grab{mapping_status: :needs_mapping}),
    do: attention(:needs_mapping, :needs_mapping, [:retry_mapping, :discard])

  def classify(%Grab{mapping_status: :verification_blocked}),
    do:
      attention(:verification_blocked, :verification_blocked, [
        :retry_verification,
        :import_anyway,
        :cancel
      ])

  # A residual-files hold wears the `:needs_mapping` badge.
  def classify(%Grab{} = grab) do
    cond do
      Grabs.unresolved_grab_files(grab) != [] ->
        attention(:residual_files, :needs_mapping, [:cancel])

      is_nil(grab.content_path) ->
        active(:downloading, [:cancel])

      true ->
        active(:downloaded, [:cancel])
    end
  end

  # Cancelling a series, or leaving it no monitored episode, lifts its hold: no sweep would.
  def classify(%Series{anime_hold_reason: nil}), do: %__MODULE__{phase: :idle}
  def classify(%Series{anime_hold_reason: reason}), do: anime_hold(reason, [])

  @doc "True when `item` offers `action` in its current state."
  @spec offers?(Movie.t() | Grab.t() | Series.t(), action()) :: boolean()
  def offers?(item, action), do: action in classify(item).actions

  @doc "Lists Activity candidates, newest ID first. Excludes only the two idle movie statuses."
  @spec activity_movie_candidates() :: [Movie.t()]
  def activity_movie_candidates do
    # Keep these exclusions in sync with the idle cases in classify/1. Listing the other
    # statuses instead made SQLite sort the result in a temporary B-tree.
    Repo.all(
      from m in Movie, where: m.status not in [:available, :cancelled], order_by: [desc: m.id]
    )
  end

  @doc "Maps each movie ID to its `{badge, phase}` for the activity beacon, including idle movies."
  @spec movie_badges_and_phases() :: %{integer() => {atom(), phase()}}
  def movie_badges_and_phases do
    from(Movie, select: [:id, :status, :anime_hold_reason, :verification_hold_origin])
    |> Repo.all()
    |> Map.new(fn movie ->
      attention = classify(movie)
      {movie.id, {attention.badge, attention.phase}}
    end)
  end

  @doc """
  Movies, grabs, series and book targets per phase, every phase present. SQL groups the rows by
  the fields `classify/1` and `Cinder.Books.Attention.classify/2` read (a movie's status, hold
  origin and anime hold reason; a grab's mapping status and whether it has an undecided file; a
  series' anime hold reason; a book target's status and whether a grab for it exists), then one
  representative per group is classified here, so the counts never re-encode the rule. Read by
  the dashboard and, through `attention_count/1`, the Activity nav badge.
  """
  @spec counts() :: %{
          movie: %{phase() => non_neg_integer()},
          grab: %{phase() => non_neg_integer()},
          series: %{phase() => non_neg_integer()},
          book: %{phase() => non_neg_integer()}
        }
  def counts do
    movies =
      from(m in Movie,
        group_by: [m.status, m.verification_hold_origin, m.anime_hold_reason],
        select: {m.status, m.verification_hold_origin, m.anime_hold_reason, count(m.id)}
      )
      |> Repo.all()
      |> Enum.map(fn {status, origin, reason, n} ->
        {%Movie{status: status, verification_hold_origin: origin, anime_hold_reason: reason}, n}
      end)

    undecided =
      from(f in GrabFile,
        where: is_nil(f.decision),
        distinct: true,
        select: %{grab_id: f.grab_id}
      )

    grabs =
      from(g in Grab,
        left_join: u in subquery(undecided),
        on: u.grab_id == g.id,
        group_by: [g.mapping_status, fragment("? IS NOT NULL", u.grab_id)],
        select: {g.mapping_status, fragment("? IS NOT NULL", u.grab_id), count(g.id)}
      )
      |> Repo.all()
      |> Enum.map(fn {mapping_status, residual, n} ->
        files = if sql_true?(residual), do: [%GrabFile{decision: nil}], else: []
        {%Grab{mapping_status: mapping_status, grab_files: files}, n}
      end)

    series =
      from(s in Series,
        group_by: s.anime_hold_reason,
        select: {s.anime_hold_reason, count(s.id)}
      )
      |> Repo.all()
      |> Enum.map(fn {reason, n} -> {%Series{anime_hold_reason: reason}, n} end)

    grabbed =
      from(g in BookGrab, distinct: true, select: %{book_target_id: g.book_target_id})

    books =
      from(t in BookTarget,
        left_join: g in subquery(grabbed),
        on: g.book_target_id == t.id,
        group_by: [t.status, fragment("? IS NOT NULL", g.book_target_id)],
        select: {t.status, fragment("? IS NOT NULL", g.book_target_id), count(t.id)}
      )
      |> Repo.all()
      |> Enum.map(fn {status, grab, n} ->
        {BookAttention.classify(%BookTarget{status: status}, sql_true?(grab)), n}
      end)

    %{
      movie: tally(movies),
      grab: tally(grabs),
      series: tally(series),
      book: tally_phases(books)
    }
  end

  @doc "The most recently updated attention items across the nonempty groups in counts/0."
  def recent_items(counts, limit) do
    counts
    |> Enum.flat_map(fn
      {_kind, %{attention: 0}} -> []
      {kind, _} -> recent_group(kind, limit)
    end)
    |> Enum.sort_by(fn {_, item, _} -> item.updated_at end, {:desc, DateTime})
    |> Enum.take(limit)
  end

  defp recent_group(kind, limit) do
    kind
    |> candidates()
    |> order_by([item], desc: item.updated_at, desc: item.id)
    |> limit(^limit)
    |> Repo.all()
    |> Enum.map(fn item -> {kind, item, classify_item(item)} end)
    |> Enum.filter(fn {_, _, attention} -> attention.phase == :attention end)
  end

  defp candidates(:movie) do
    from m in Movie,
      where:
        m.status in ^MovieLifecycle.parked_statuses() or
          (m.status in [:requested, :searching] and not is_nil(m.anime_hold_reason))
  end

  defp candidates(:series), do: from(s in Series, where: not is_nil(s.anime_hold_reason))

  defp candidates(:grab) do
    from g in Grab,
      as: :grab,
      where:
        g.mapping_status in [:needs_mapping, :verification_blocked] or
          exists(
            from f in GrabFile, where: f.grab_id == parent_as(:grab).id and is_nil(f.decision)
          ),
      preload: [:grab_files, episodes: [season: :series]]
  end

  defp candidates(:book), do: from(t in BookTarget, where: t.status == :held, preload: :work)

  defp classify_item(%BookTarget{} = target), do: BookAttention.classify(target, false)
  defp classify_item(item), do: classify(item)

  @doc """
  How many movies, grabs, series and book targets need attention: the Activity nav badge (`0`
  hides it).
  """
  @spec attention_count() :: non_neg_integer()
  @spec attention_count(map()) :: non_neg_integer()
  def attention_count(counts \\ counts()) do
    %{
      movie: %{attention: movies},
      grab: %{attention: grabs},
      series: %{attention: series},
      book: %{attention: books}
    } = counts

    movies + grabs + series + books
  end

  # SQLite returns a boolean expression as 0/1.
  defp sql_true?(value), do: value in [true, 1]

  defp tally(groups),
    do: groups |> Enum.map(fn {item, n} -> {classify(item), n} end) |> tally_phases()

  defp tally_phases(classified) do
    Enum.reduce(classified, %{active: 0, attention: 0, waiting: 0, idle: 0}, fn {attention, n},
                                                                                acc ->
      Map.update!(acc, attention.phase, &(&1 + n))
    end)
  end

  defp anime_held?(%Movie{status: status, anime_hold_reason: reason}),
    do: status in [:requested, :searching] and is_binary(reason)

  defp anime_hold(reason, actions) do
    {phase, fix} = anime_hold_fix(reason)
    %__MODULE__{phase: phase, reason: :anime_hold, badge: :anime_hold, actions: actions, fix: fix}
  end

  # Each anime hold reason (an `AnimePreferences.resolve/2` error) and the fix that clears it.
  # Saving that fix lifts the hold at once (`MediaProfiles.reresolve_anime_hold/1`, and
  # `MediaProfiles.reresolve_anime_holds/0` for a settings save), but both reasons resolve only
  # after the operator changes something, so they need attention. A reason that cleared without
  # the operator would map to `{:waiting, nil}` here. A reason this Cinder does not know still
  # counts: a profile or Audio pick change on the detail page decides the hold again, which replaces
  # or lifts it.
  defp anime_hold_fix("original_language_required"), do: {:attention, :detail_page}
  defp anime_hold_fix("subtitle_language_required"), do: {:attention, :subtitle_settings}
  defp anime_hold_fix(_unknown), do: {:attention, :detail_page}

  defp verification_hold?(%Movie{status: :import_failed, verification_hold_origin: origin}),
    do: origin in [:download, :upgrade]

  defp verification_hold?(%Movie{}), do: false

  # A fresh-download hold is cancelled; an upgrade hold is aborted back to its live file.
  defp hold_release(%Movie{verification_hold_origin: :download}), do: :cancel
  defp hold_release(%Movie{verification_hold_origin: :upgrade}), do: :cancel_upgrade

  defp attention(reason, badge, actions),
    do: %__MODULE__{phase: :attention, reason: reason, badge: badge, actions: actions}

  defp active(badge, actions), do: %__MODULE__{phase: :active, badge: badge, actions: actions}
end
