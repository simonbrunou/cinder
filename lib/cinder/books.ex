defmodule Cinder.Books do
  @moduledoc """
  The provider-neutral books catalog and per-media-kind monitoring targets.

  Discovery search is separate from `Cinder.Books.Identity.resolve/1`: identity authorizes a
  grab by returning one work or refusing, while a search grid must expose the candidates.
  """

  import Ecto.Query

  require Logger

  alias Cinder.Books.{
    Attention,
    Author,
    BookBlockedRelease,
    BookFile,
    BookGrab,
    BookOpsLog,
    BookTarget,
    BookTargetTransition,
    Credit,
    EbookAuthorPolicy,
    Edition,
    Identifier,
    Identity,
    Metadata,
    SeriesMembership,
    Work
  }

  alias Cinder.Catalog.Profile
  alias Cinder.GuardedWrite
  alias Cinder.HTTPPolicy
  alias Cinder.LibraryKind
  alias Cinder.Notifier
  alias Cinder.Repo

  @book_media_kinds LibraryKind.books()
  @targets_topic "book_targets"
  # Bounds one `preview_author_policy/2` call (or one `BibliographyRefresher` tick for one
  # policied author) to at most 1 + this many `Identity.resolve/1` HTTP requests. See
  # `preview_author_policy/2`'s doc for why the cheap local filter runs *before* this cap.
  @max_bibliography_candidates 50
  @work_preloads [
    :identifiers,
    :series_memberships,
    :targets,
    credits: [:author],
    editions: [:identifiers, credits: [:author]]
  ]

  @doc """
  Searches the configured metadata providers in order, stopping at the first non-empty answer.

  Results are not merged across providers: each owns its relevance order, and interleaving them
  would invent an unvalidated third ranking.
  """
  @spec search(String.t()) :: {:ok, [Metadata.candidate()]} | {:error, :providers_unavailable}
  def search(query), do: search_providers(Metadata.providers(), query, false)

  @spec work_ids_by_reference([{atom() | String.t(), String.t()}]) ::
          %{{String.t(), String.t()} => integer()}
  def work_ids_by_reference([]), do: %{}

  def work_ids_by_reference(references) do
    filter =
      Enum.reduce(references, dynamic(false), fn {provider, foreign_id}, filter ->
        provider = to_string(provider)

        dynamic(
          [identifier],
          ^filter or
            (identifier.provider == ^provider and identifier.foreign_id == ^foreign_id)
        )
      end)

    Repo.all(
      from identifier in Identifier,
        where: identifier.kind == "work",
        where: ^filter,
        select: {{identifier.provider, identifier.foreign_id}, identifier.work_id}
    )
    |> Map.new()
  end

  defp search_providers([], _query, true), do: {:ok, []}
  defp search_providers([], _query, false), do: {:error, :providers_unavailable}

  defp search_providers([provider_module | rest], query, answered?) do
    case provider_module.search(query) do
      {:ok, []} ->
        search_providers(rest, query, true)

      {:ok, candidates} ->
        {:ok, candidates}

      {:error, reason} ->
        Logger.info("books search: #{inspect(provider_module)} unavailable: #{inspect(reason)}")
        search_providers(rest, query, answered?)
    end
  end

  def upsert_author(attrs),
    do: upsert_by_identifier(Author, :author_id, %Author{}, attrs, &Author.changeset/2)

  def upsert_work(attrs),
    do: upsert_by_identifier(Work, :work_id, %Work{}, attrs, &Work.changeset/2)

  def upsert_edition(attrs) do
    attrs = attrs |> Map.new() |> Map.put_new(:work_id, nil)
    work_id = Map.fetch!(attrs, :work_id)

    upsert_by_identifier(
      Edition,
      :edition_id,
      %Edition{work_id: work_id},
      attrs,
      &Edition.changeset/2
    )
  end

  def put_identifier(%Author{id: id}, attrs),
    do: insert_identifier(%Identifier{author_id: id}, attrs)

  def put_identifier(%Work{id: id}, attrs),
    do: insert_identifier(%Identifier{work_id: id}, attrs)

  def put_identifier(%Edition{id: id}, attrs),
    do: insert_identifier(%Identifier{edition_id: id}, attrs)

  def put_credit(%Work{id: id}, attrs),
    do: insert_credit(%Credit{work_id: id}, attrs)

  def put_credit(%Edition{id: id}, attrs),
    do: insert_credit(%Credit{edition_id: id}, attrs)

  def put_series_membership(%Work{id: id}, attrs) do
    attrs = Map.new(attrs)

    %SeriesMembership{work_id: id}
    |> SeriesMembership.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Fetches a work with identifiers, ordered credits and their authors, series memberships,
  targets, and editions with their own identifiers and ordered credits/authors preloaded.
  """
  def get_work(id), do: Work |> Repo.get(id) |> Repo.preload(@work_preloads)

  def get_work_for_detail(id) do
    Work
    |> Repo.get(id)
    |> Repo.preload([:series_memberships, :targets, credits: [:author], editions: [:identifiers]])
  end

  @doc """
  The bare title and contributor-name list for `work_id`, with no series/target/edition
  preloads — `Cinder.Books.Refresher`'s metadata-drift check reads only these two fields, and
  `get_work/1`'s full `@work_preloads` shape (identifiers, series memberships, targets, editions
  with their own identifiers/credits/authors) costs several extra queries neither comparison
  touches. Two queries total (the work's `title`, then its credits joined to author names), not
  `get_work/1`'s much larger preload set. `nil` if the work no longer exists.
  """
  @spec work_identity_snapshot(integer()) ::
          %{title: String.t(), contributors: [String.t()]} | nil
  def work_identity_snapshot(work_id) do
    case Repo.one(from w in Work, where: w.id == ^work_id, select: w.title) do
      nil ->
        nil

      title ->
        contributors =
          Repo.all(
            from c in Credit,
              join: a in assoc(c, :author),
              where: c.work_id == ^work_id,
              select: a.name
          )

        %{title: title, contributors: contributors}
    end
  end

  def list_targets(%Work{id: id}) do
    Repo.all(from t in BookTarget, where: t.work_id == ^id, order_by: [asc: t.media_kind])
  end

  @doc """
  Every book target, work + credits + author preloaded — the `/library` books tab's row source.
  Ordered `desc: :id`, matching `Catalog.list_movies/0`'s "recently added" default. No status
  filter, for the same reason `list_movies/0` has none: a `:monitored`/`:held`/`:unmonitored`
  target is as much a managed row on that tab as an `:available` one is.
  """
  @spec list_targets() :: [BookTarget.t()]
  def list_targets do
    list_targets_without_work()
    |> Repo.preload(work: [credits: :author])
  end

  @doc "Lists all targets in descending ID order without preloading their work."
  @spec list_targets_without_work() :: [BookTarget.t()]
  def list_targets_without_work do
    Repo.all(from t in BookTarget, order_by: [desc: t.id])
  end

  @doc """
  The last `limit` `book_ops_log` rows, newest first, with `book_target: :work` preloaded — the
  `/library` books tab's "Recent activity" panel source. `book_target` (and `work`) is `nil` for
  a `metadata_drift` row, which names no single target (see `Cinder.Books.BookOpsLog`'s doc).
  """
  @spec list_recent_ops_log(pos_integer()) :: [BookOpsLog.t()]
  def list_recent_ops_log(limit \\ 20) do
    Repo.all(
      from l in BookOpsLog,
        order_by: [desc: l.id],
        limit: ^limit,
        preload: [book_target: :work]
    )
  end

  @doc """
  Bytes on disk per target, summed across its `book_files` rows and keyed by `book_target_id` —
  the `/library` books tab's size sort and size display. Mirrors
  `Catalog.SeriesCatalog.series_library_sizes/0`'s per-key SQL-sum shape: one aggregate query,
  not N+1 per row.
  """
  @spec target_sizes() :: %{integer() => integer()}
  def target_sizes do
    from(f in BookFile, group_by: f.book_target_id, select: {f.book_target_id, sum(f.size)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Audiobook targets whose on-disk content Audiobookshelf has not been told about yet — every
  `:available` audiobook target with `audiobookshelf_scanned_at: nil`. The
  `Cinder.Download.BookPoller` scan phase's source of retry work: re-derived fresh every tick, so
  a scan failure (or a full crash/restart) simply leaves the row here to be picked up again next
  tick, with no separate attempt-count/claim state to lose or exhaust.
  """
  @spec list_pending_audiobook_scans() :: [BookTarget.t()]
  def list_pending_audiobook_scans do
    Repo.all(
      from t in BookTarget,
        where:
          t.media_kind == :audiobook and t.status == :available and
            is_nil(t.audiobookshelf_scanned_at)
    )
  end

  @doc """
  Stamps `target_id`'s successful Audiobookshelf scan. No status write, no broadcast — mirrors
  `clear_blocklist/1`'s "no side effect" contract: this changes nothing the UI renders, only
  whether the poller's scan phase considers the target done.

  The `WHERE audiobookshelf_scanned_at IS NULL` guard is load-bearing, not defensive filler: a
  concurrent replace resetting the flag to `nil` (`Cinder.Books.Files.arm_target/1`) must always
  win over a stale success stamp from a scan that started before the replace landed. Today
  `Cinder.Download.BookPoller` is the flag's only writer and its ticks are strictly sequential, so
  the two writes can't actually interleave yet — but an unconditional `UPDATE` here would silently
  stop being correct the moment a second caller (a future manual-replace trigger) can race it, so
  the guard is written now rather than left for that race to discover later.
  """
  @spec mark_audiobookshelf_scanned(integer()) :: :ok
  def mark_audiobookshelf_scanned(target_id) do
    Repo.update_all(
      from(t in BookTarget, where: t.id == ^target_id and is_nil(t.audiobookshelf_scanned_at)),
      set: [audiobookshelf_scanned_at: DateTime.utc_now(:second)]
    )

    :ok
  end

  @doc """
  Every book target that needs attention (`Cinder.Books.Attention.classify/2` puts it in the
  `:attention` phase), each with its classification and its work preloaded: `/activity`'s held
  books and the beacon's tally. Classified here from its status and whether a grab for it
  exists, so a caller never re-derives the rule from `status`. Unordered.
  """
  @spec list_attention_targets() :: [{BookTarget.t(), Cinder.Catalog.Attention.t()}]
  def list_attention_targets do
    grabbed = from(g in BookGrab, distinct: true, select: %{book_target_id: g.book_target_id})

    from(t in BookTarget,
      left_join: g in subquery(grabbed),
      on: g.book_target_id == t.id,
      select: {t, type(fragment("? IS NOT NULL", g.book_target_id), :boolean)}
    )
    |> Repo.all()
    |> Enum.map(fn {target, grab?} -> {target, Attention.classify(target, grab?)} end)
    |> Enum.filter(fn {_target, attention} -> attention.phase == :attention end)
    |> Enum.unzip()
    |> then(fn {targets, attentions} -> Enum.zip(Repo.preload(targets, :work), attentions) end)
  end

  @doc "One target by id, with its work and author credits preloaded, or nil."
  @spec get_target(integer()) :: BookTarget.t() | nil
  def get_target(id),
    do: Repo.one(from t in BookTarget, where: t.id == ^id, preload: [work: [credits: :author]])

  @doc """
  Target statuses for `work_ids`, keyed `{work_id, media_kind}` — the badge lookup, without the
  full work preload a badge has no use for.
  """
  @spec target_statuses([integer()]) :: %{{integer(), atom()} => atom()}
  def target_statuses([]), do: %{}

  def target_statuses(work_ids) do
    Repo.all(
      from t in BookTarget,
        where: t.work_id in ^work_ids,
        select: {{t.work_id, t.media_kind}, t.status}
    )
    |> Map.new()
  end

  def ensure_target(%Work{id: id}, media_kind) when media_kind in @book_media_kinds do
    result =
      %BookTarget{work_id: id}
      |> BookTarget.create_changeset(%{media_kind: media_kind})
      |> Repo.insert(on_conflict: :nothing, conflict_target: [:work_id, :media_kind])

    case result do
      {:ok, _target} -> {:ok, Repo.get_by!(BookTarget, work_id: id, media_kind: media_kind)}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  The books context's guarded status write (`Cinder.GuardedWrite`): writes `attrs` to `target`
  only while its status is still `expect:` (one status or a list). `{:error, :stale_status}`
  otherwise. Publishes `{:book_target_updated, target}` after commit.
  """
  def transition_target(%BookTarget{} = target, attrs, expect: expected) do
    GuardedWrite.write(BookTargetTransition, target, attrs, status: {:in, List.wrap(expected)})
  end

  @doc """
  Parks `target` `:held` with an operator-readable `reason`.

  The one place the acquisition pipeline gives up on a target, with `hold_target_on_claim/4`, its
  form for the retry cap. Both halves route through them — `Cinder.Download` when a submission is
  permanently rejected or reaches its retry cap, `Cinder.Download.BookPoller` when a download dies
  or a payload is refused — so a failure is not left as a `:monitored` target with nothing in
  flight, unless the hold's write is refused. That state is indistinguishable from "nobody has
  picked a release yet", and this slice has no search sweep to look at it again, so a silent failure
  would be permanent.

  Guarded on `:monitored`: anything else is a more recent decision than this one — an operator
  unmonitored it, someone already held it, or an import landed — and it stands.

  `opts[:replace]` (default `false`) widens the guard to `[:monitored, :available]`. A "Find a
  better match" grab's target is `:available` for its whole download/import cycle — grabs never
  touch `book_targets.status` (see `pause_target/1`'s doc) — so a replace grab's own failure
  paths (`Download.abandon_reserved/2`, `BookPoller.hold_orphaned_target/5`, `BookPoller.hold/3`,
  and the retry cap through `hold_target_on_claim/4`) must be able to park an `:available`
  target, not just a `:monitored` one.
  A plain (non-replace) grab's target is `:monitored` for its entire cycle by construction — a
  fresh grab is only ever created for a `:monitored` target — so the guard still refuses to hold
  one that reached `:available` some other way.

  `release_title` (default `nil`) is the release that caused the hold, if one exists (a
  submission rejection or a download/import failure always has one; an orphaned-target hold does
  not). Only when the hold lands, and only when present, a best-effort `BookBlockedRelease` row
  joins it in the same `Cinder.GuardedWrite.transaction/2` — log-and-swallow when the insert is
  invalid or its statement is refused, which leaves the hold to commit — so the next manual search or "Find a better match" does not re-offer
  the same dead release. The hold's one `{:book_target_updated, held}` broadcast follows that
  commit, so a view that re-reads the blocklist on it finds the row (#773: when the row followed
  the broadcast, a live `/activity` or `/books/:id` could miss it and hide Clear blocklist).

  `transient` (default `false`) records whether this hold is worth an unattended retry later
  (`Cinder.Books.Rehunter`) — a fact the caller states explicitly, since `hold_reason` is free
  text with no closed vocabulary to infer it from.
  """
  @spec hold_target(BookTarget.t(), term(), String.t() | nil, boolean(), keyword()) ::
          {:ok, BookTarget.t()} | {:error, term()}
  def hold_target(
        %BookTarget{} = target,
        reason,
        release_title \\ nil,
        transient \\ false,
        opts \\ []
      ) do
    # A refused transition dooms the frame, which rolls back with its refusal.
    GuardedWrite.transaction(fn ->
      with {:ok, held} <- hold_write(target, reason, release_title, transient, opts), do: held
    end)
    |> notify_held()
  end

  @doc """
  `hold_target/5`, with no release title and not transient, inside the caller's own
  `Cinder.GuardedWrite.transaction/2` frame. It re-reads the target `target_id` names there and
  writes only while the hold's guard would accept its status: `{:ok, held}`. A deleted target
  answers `{:error, :not_found}` and any other status `{:error, :stale_status}`, neither of which
  dooms the frame; a write the adapter refuses still does. It sends no notification: call
  `announce_hold/1` once the outermost frame has committed.
  """
  @spec hold_target_in_frame(integer(), term(), keyword()) ::
          {:ok, BookTarget.t()} | {:error, term()}
  def hold_target_in_frame(target_id, reason, opts \\ []) do
    case Repo.get(BookTarget, target_id) do
      nil ->
        {:error, :not_found}

      %BookTarget{status: status} = target ->
        if status in hold_statuses(opts),
          do: hold_write(target, reason, nil, false, opts),
          else: {:error, :stale_status}
    end
  end

  @doc """
  Runs `claim`, then, once it answers `:ok`, `hold_target_in_frame/3`, in one
  `Cinder.GuardedWrite.transaction/2`, and announces the hold once that commits. A raise in either
  rolls both back. It raises `ArgumentError` inside another transaction, whose commit it cannot
  wait for. `Cinder.Download`'s retry cap claims the target's intent with it (#1768).

  Answers `{:ok, held}`; `:stale` when `claim` answers anything else, with nothing held; or
  `{:error, reason}` when the claim committed with no hold, the target being gone or not in a
  status the hold accepts. A refused hold write (an invalid changeset or a constraint the adapter
  names) rolls the claim back too, and `claim` runs again alone: `{:error, refusal}` when it
  answers `:ok`, `:stale` otherwise.
  """
  @spec hold_target_on_claim(integer(), term(), (-> term()), keyword()) ::
          {:ok, BookTarget.t()} | :stale | {:error, term()}
  def hold_target_on_claim(target_id, reason, claim, opts \\ []) when is_function(claim, 0) do
    if Repo.in_transaction?(),
      do: raise(ArgumentError, "hold_target_on_claim/4 must open the outermost transaction")

    fn ->
      if claim.() == :ok,
        do: hold_target_in_frame(target_id, reason, opts),
        else: :stale
    end
    |> GuardedWrite.transaction()
    |> settle_claimed_hold(target_id, claim)
  end

  defp settle_claimed_hold({:ok, {:ok, held}}, _target_id, _claim) do
    announce_hold(held)
    {:ok, held}
  end

  defp settle_claimed_hold({:ok, stale_or_not_held}, _target_id, _claim), do: stale_or_not_held

  defp settle_claimed_hold({:error, refusal}, target_id, claim) do
    Logger.warning("book target #{target_id} hold refused: #{inspect(refusal)}")
    if claim.() == :ok, do: {:error, refusal}, else: :stale
  end

  @doc """
  Sends the `{:book_target_held, target}` notification for `held`, a target that
  `hold_target_in_frame/3` held in a frame that has since committed.
  """
  @spec announce_hold(BookTarget.t()) :: :ok
  def announce_hold(%BookTarget{id: id}) do
    # `held` came from the guarded write's `RETURNING` (`transition_target/3`) — no `:work`
    # preload, so notifying with it directly would leave every transport's book title
    # (`Cinder.Notifier.Email.book_title/1` and its siblings) falling back to "book target #<id>",
    # dropping the one fact the notification exists to carry. Reload through `get_target/1`,
    # which preloads the work.
    Notifier.notify({:book_target_held, get_target(id)})
  end

  defp hold_statuses(opts),
    do: if(Keyword.get(opts, :replace, false), do: [:monitored, :available], else: [:monitored])

  defp hold_write(target, reason, release_title, transient, opts) do
    attrs = %{status: :held, hold_reason: hold_reason(reason), hold_transient: transient}

    with {:ok, held} <- transition_target(target, attrs, expect: hold_statuses(opts)) do
      maybe_block_release(held, release_title, reason)
      {:ok, held}
    end
  end

  defp notify_held({:ok, %BookTarget{} = held} = ok) do
    announce_hold(held)
    ok
  end

  # Inside a caller's own frame, `GuardedWrite.transaction/2` returns the refusal as the value;
  # that frame rolls back with it.
  defp notify_held({:ok, {:error, _reason} = error}), do: error
  defp notify_held(error), do: error

  defp maybe_block_release(_held, nil, _reason), do: :ok

  defp maybe_block_release(%BookTarget{id: id}, release_title, reason) do
    attrs = %{book_target_id: id, release_title: release_title, reason: hold_reason(reason)}

    case %BookBlockedRelease{} |> BookBlockedRelease.changeset(attrs) |> Repo.insert() do
      {:ok, _row} ->
        :ok

      {:error, changeset} ->
        Logger.warning(
          "book block_release failed for #{inspect(attrs)}: #{inspect(changeset.errors)}"
        )

        :ok
    end
  catch
    kind, value ->
      Logger.warning("book block_release raised: #{inspect({kind, value})}")
      :ok
  end

  @doc "Downcased-or-not release titles blocked for `target_id` (the exact strings stored)."
  @spec blocked_release_titles(integer()) :: [String.t()]
  def blocked_release_titles(target_id) do
    Repo.all(
      from b in BookBlockedRelease,
        where: b.book_target_id == ^target_id,
        select: b.release_title
    )
  end

  @doc """
  `blocked_release_titles/1`, batched over `target_ids` in one query — the
  `BookDetailLive` blocklists loader's shape, mirroring `target_sizes/0`'s one-query-not-N+1
  pattern. A `target_id` with no blocked releases maps to `[]`, including when `target_ids` is
  `[]` or names no known target.
  """
  @spec blocked_release_titles_by_target_ids([integer()]) :: %{integer() => [String.t()]}
  def blocked_release_titles_by_target_ids(target_ids) do
    grouped =
      Repo.all(
        from b in BookBlockedRelease,
          where: b.book_target_id in ^target_ids,
          select: {b.book_target_id, b.release_title}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(target_ids, &{&1, Map.get(grouped, &1, [])})
  end

  @doc """
  Best-effort log of a duplicate grab attempt `Cinder.Books.Grabs.create/5`'s unique-index
  fence refused. Log-and-swallow on its own write failure — mirrors `maybe_block_release/3`
  above; a diagnostic row is never a reason to fail the refusal it is recording. Broadcasts
  `{:book_ops_log_entry, entry}` on `Cinder.Books.subscribe_targets/0`'s topic on success.
  """
  @spec log_duplicate_grab_refused(integer(), String.t()) :: :ok
  def log_duplicate_grab_refused(book_target_id, detail) do
    put_ops_log(%{
      book_target_id: book_target_id,
      category: "duplicate_grab_refused",
      detail: detail
    })
  end

  @doc """
  Best-effort log of a title or contributor-set change `Cinder.Books.Refresher` observed
  across one refresh. No `book_target_id`: see `Cinder.Books.BookOpsLog`'s doc for why.
  Log-and-swallow on its own write failure, same contract as `log_duplicate_grab_refused/2`.
  """
  @spec log_metadata_drift(String.t()) :: :ok
  def log_metadata_drift(detail), do: put_ops_log(%{category: "metadata_drift", detail: detail})

  @doc """
  Best-effort log that an Audiobookshelf scan request failed (`Cinder.Download.BookPoller`'s
  `scan_pending/1`), written only on the healthy-or-startup-to-failing transition, mirroring
  `log_scan_recovered/0`'s own transition-only contract. A first draft of this logged every
  occurrence, reasoning that an operator wants an exact failure count — but this call site's
  poller tick is `@default_interval 5_000` (5s), so a continuously unreachable Audiobookshelf for
  the full two-week dogfood window would write 14 * 86_400 / 5 = 241_920 rows, not a "count" any
  operator can read. One row marking when the outage started, paired with `log_scan_recovered/0`'s
  row marking when it ended, answers the operator's actual question ("is it down, and for how
  long") without unbounded growth. No `book_target_id`: a scan failure is a fact about the
  Audiobookshelf connection, not about any one pending target.
  """
  @spec log_scan_failure(String.t()) :: :ok
  def log_scan_failure(detail), do: put_ops_log(%{category: "scan_failure", detail: detail})

  @doc """
  Best-effort log that an Audiobookshelf scan succeeded after a prior failure, written only on
  the transition, never on a steady run of successful ticks, so a permanently healthy consumer
  never accumulates one row per tick over a dogfood window.
  """
  @spec log_scan_recovered() :: :ok
  def log_scan_recovered, do: put_ops_log(%{category: "scan_recovered", detail: "scan succeeded"})

  defp put_ops_log(attrs) do
    case %BookOpsLog{} |> BookOpsLog.changeset(attrs) |> Repo.insert() do
      {:ok, entry} ->
        broadcast({:book_ops_log_entry, entry})
        :ok

      {:error, changeset} ->
        Logger.warning(
          "book ops_log insert failed for #{inspect(attrs)}: #{inspect(changeset.errors)}"
        )

        :ok
    end
  catch
    kind, value ->
      Logger.warning("book ops_log insert raised: #{inspect({kind, value})}")
      :ok
  end

  @doc """
  Deletes every blocklist row of a held `target` (one that offers `:clear_blocklist`), or
  `{:error, :not_held}`. No status write, no broadcast — mirrors
  `Catalog.clear_stalled_blocklist/1`'s "no side effect" contract.
  """
  @spec clear_blocklist(BookTarget.t()) :: :ok | {:error, :not_held}
  def clear_blocklist(%BookTarget{id: id} = target) do
    if offers?(target, :clear_blocklist) do
      Repo.delete_all(from b in BookBlockedRelease, where: b.book_target_id == ^id)
      :ok
    else
      {:error, :not_held}
    end
  end

  @doc """
  Returns a `:held` target to `:monitored` for a human to pick a different release.

  Deliberately does NOT clear the blocklist: the dead release staying blocklisted is what stops
  the very next search from re-offering it. `{:error, :stale_status}` for a target that is not
  held, as the caller read it or since.
  """
  @spec retry_target(BookTarget.t()) :: {:ok, BookTarget.t()} | {:error, term()}
  def retry_target(%BookTarget{} = target) do
    if offers?(target, :retry),
      do: transition_target(target, %{status: :monitored}, expect: :held),
      else: {:error, :stale_status}
  end

  @doc """
  Pauses a `:monitored` target to `:unmonitored`.

  Not a plain guarded transition: a grab never changes `book_targets.status`, so an unguarded
  transition could pause a target mid-download. If the download then completed,
  `Files.record_import/3`'s `arm_target/1` guard would match neither `:monitored` nor
  `:available`, rolling the import back — and `BookPoller.do_import_one/2`'s `:stale_status`
  clause just deletes the grab and returns `:ok`, silently losing an already-downloaded file.

  The status transition and a `book_grabs` non-existence check run inside one transaction,
  refusing with `{:error, :grab_in_progress}` if a grab for the target exists — closing the race
  rather than narrowing it — and with `{:error, :stale_status}` when the target is not
  `:monitored`, as the caller read it or since.
  """
  @spec pause_target(BookTarget.t()) ::
          {:ok, BookTarget.t()} | {:error, :grab_in_progress | :stale_status}
  def pause_target(%BookTarget{id: id} = target) do
    GuardedWrite.transaction(fn ->
      grab_in_progress? = grab_in_progress?(id)

      cond do
        Attention.offers?(target, grab_in_progress?, :pause) -> pause(target)
        Attention.offers?(target, false, :pause) -> Repo.rollback(:grab_in_progress)
        true -> Repo.rollback(:stale_status)
      end
    end)
  end

  defp pause(target) do
    case transition_target(target, %{status: :unmonitored}, expect: :monitored) do
      {:ok, paused} -> paused
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  Resumes an `:unmonitored` target to `:monitored`. `profile_id` is untouched — it was set at
  approval and pausing never clears it, so resume needs no profile re-selection.
  """
  @spec resume_target(BookTarget.t()) :: {:ok, BookTarget.t()} | {:error, term()}
  def resume_target(%BookTarget{} = target) do
    if offers?(target, :resume),
      do: transition_target(target, %{status: :monitored}, expect: :unmonitored),
      else: {:error, :stale_status}
  end

  # The operator actions above refuse a target that does not offer them (`Books.Attention`), then
  # claim its status with a compare-and-swap.
  defp offers?(%BookTarget{id: id} = target, action),
    do: Attention.offers?(target, grab_in_progress?(id), action)

  defp grab_in_progress?(target_id),
    do: Repo.exists?(from g in BookGrab, where: g.book_target_id == ^target_id)

  # `Kernel.inspect/1`, never `Kernel.to_string/1`: a reason may be a tuple
  # (`{:unexpected_destination_type, :directory}`), and `String.Chars` is undefined for tuples —
  # `Kernel.to_string/1` raised inside the hold, `Cinder.Download.BookPoller.isolate/2` swallowed
  # it, and the grab neither held nor cleared.
  #
  # Remote strings get sanitized rather than inspected. A download client's own error text and a
  # blocked filename are attacker-influenced and unbounded, and `hold_reason` is both persisted
  # and read by a household member: `Kernel.inspect/1` would show them quoted and full-length,
  # while `HTTPPolicy.sanitize_log/1` strips CRLF and truncates — the same treatment every other
  # remote string in the pollers already gets.
  defp hold_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp hold_reason(reason) when is_binary(reason), do: HTTPPolicy.sanitize_log(reason)

  defp hold_reason({code, detail}) when is_atom(code) and is_binary(detail),
    do: "#{code}: #{HTTPPolicy.sanitize_log(detail)}"

  defp hold_reason(reason), do: inspect(reason)

  @doc """
  The approval choke-point: ensures `work` has a `media_kind` target, attaches `profile`, and
  arms it — in one guarded write, so one broadcast.

  Only `:unmonitored` advances to `:monitored`. `:available` must not be downgraded, so a second
  requester approving an already-satisfied work takes the profile and leaves the status alone.

  A `:held` target is refused outright with `{:error, :target_held}`. Holding is the contract's
  operator-visible identity/disk/import conflict and is operator-cleared, so silently approving
  onto one would flip the request to approved and tell the requester Cinder is looking for a
  copy while nothing ever searches. The admin has to clear the hold first.

  Inside a `Cinder.GuardedWrite.transaction/2` (the approval), the write publishes when that
  transaction commits.

  The kind check is here rather than in `BookTarget.transition_changeset/2` because that
  changeset has no `%Profile{}` to inspect. `book_targets_profile_integrity_update` is the DB
  fence behind it, refused as `{:error, :invalid_media_profile}` too.
  """
  def monitor_target(%Work{} = work, media_kind, %Profile{kind: kind} = profile)
      when kind == media_kind do
    with {:ok, target} <- ensure_target(work, media_kind) do
      arm(target, profile)
    end
  end

  def monitor_target(%Work{}, _media_kind, %Profile{}), do: {:error, :invalid_media_profile}

  defp arm(%BookTarget{status: :held}, _profile), do: {:error, :target_held}

  defp arm(%BookTarget{status: status} = target, profile) do
    next = if status == :unmonitored, do: :monitored, else: status
    transition_target(target, %{status: next, profile_id: profile.id}, expect: status)
  end

  @doc """
  Sets or clears an admin's language preference on a target, independent of the status pipeline
  — unlike `transition_target/3`/`arm/2`, this never touches `:status` and carries no `:expect`
  precondition, so it is safe to call regardless of where the target is in its lifecycle (armed,
  held, available — an admin may reasonably change their mind about language after the fact).
  `language` is `nil` for "no preference" or a code `BookTarget.language_changeset/2` recognizes
  (`Cinder.Acquisition.Parser.language_tags/0`); an unrecognized code — reachable only by a
  forged caller, since `/books/:id`'s own picker is built from that same table — refuses with
  `{:error, changeset}` rather than persisting it. Broadcasts `{:book_target_updated, target}`
  post-commit, matching every other write in this module.
  """
  @spec set_target_language(BookTarget.t(), String.t() | nil) ::
          {:ok, BookTarget.t()} | {:error, Ecto.Changeset.t()}
  def set_target_language(%BookTarget{} = target, language) do
    target
    |> BookTarget.language_changeset(%{preferred_language: language})
    |> Repo.update()
    |> case do
      {:ok, updated} ->
        broadcast({:book_target_updated, updated})
        {:ok, updated}

      {:error, _changeset} = error ->
        error
    end
  end

  @doc "Subscribes the caller to `{:book_target_updated, target}` broadcasts."
  def subscribe_targets, do: Phoenix.PubSub.subscribe(Cinder.PubSub, @targets_topic)

  @doc false
  def broadcast(message), do: Phoenix.PubSub.broadcast(Cinder.PubSub, @targets_topic, message)

  @doc """
  Works with at least one monitoring target, identifiers preloaded — the refresh set.
  """
  def list_works_for_refresh do
    Repo.all(
      from w in Work,
        join: t in assoc(w, :targets),
        distinct: true,
        order_by: [asc: w.id],
        preload: [:identifiers]
    )
  end

  @doc """
  Sets, changes, or clears `author`'s bulk-monitoring policy (the contract's "Automatic author
  monitoring" row). `:specific` deletes the stored row — "selected works," the default, meaning a
  work is monitored only because a request approved it. `:future`/`:all` upserts one row (unique
  on `author_id`).

  **No monitoring side effect.** Setting a policy alone creates zero targets, matching the
  contract's "not a permanent implicit request for every bibliography item" wording literally —
  see `preview_author_policy/2` and `apply_author_policy/4` for the read/confirm pair that
  actually backfills targets.

  Broadcasts `{:book_author_policy_updated, author_id}` post-write, like every other write in
  this module — a second admin tab on `/books/:id` (for this work or any other work sharing the
  credited author) picks up the new stored policy without a full remount.
  """
  @spec set_author_policy(Author.t(), :specific | :future | :all, Profile.t() | nil) ::
          {:ok, EbookAuthorPolicy.t() | nil} | {:error, Ecto.Changeset.t()}
  def set_author_policy(%Author{id: author_id}, :specific, _profile) do
    Repo.delete_all(from p in EbookAuthorPolicy, where: p.author_id == ^author_id)
    broadcast({:book_author_policy_updated, author_id})
    {:ok, nil}
  end

  def set_author_policy(%Author{id: author_id}, policy, %Profile{id: profile_id})
      when policy in [:future, :all] do
    attrs = %{author_id: author_id, policy: policy, profile_id: profile_id}

    result =
      case Repo.get_by(EbookAuthorPolicy, author_id: author_id) do
        nil -> %EbookAuthorPolicy{}
        existing -> existing
      end
      |> EbookAuthorPolicy.changeset(attrs)
      |> Repo.insert_or_update()

    case result do
      {:ok, _policy} = ok ->
        broadcast({:book_author_policy_updated, author_id})
        ok

      error ->
        error
    end
  end

  @doc "The stored policy for `author_id`, or `:specific` (no row) if none was ever set."
  @spec author_policy(integer()) :: :specific | :future | :all
  def author_policy(author_id) do
    case Repo.get_by(EbookAuthorPolicy, author_id: author_id) do
      nil -> :specific
      %EbookAuthorPolicy{policy: policy} -> policy
    end
  end

  @doc """
  `author_policy/1`, batched over `author_ids` in one query — the `BookDetailLive`
  author-policies loader's shape. An `author_id` with no stored row maps to `:specific`,
  including when `author_ids` is `[]` or names no known author.
  """
  @spec author_policies_by_author_ids([integer()]) :: %{integer() => :specific | :future | :all}
  def author_policies_by_author_ids(author_ids) do
    stored =
      Repo.all(
        from p in EbookAuthorPolicy,
          where: p.author_id in ^author_ids,
          select: {p.author_id, p.policy}
      )
      |> Map.new()

    Map.new(author_ids, &{&1, Map.get(stored, &1, :specific)})
  end

  @doc "The cap `preview_author_policy/2` applies — exposed so the UI need not duplicate it."
  @spec max_bibliography_candidates() :: pos_integer()
  def max_bibliography_candidates, do: @max_bibliography_candidates

  @doc """
  Read-only, but not network-free, and not unbounded: previews what confirming `policy` for
  `author` would monitor right now.

  Resolves the author's own namespaced provider identity, then calls the provider's
  `bibliography/1` (one HTTP request). **Two passes, cheap-local-filter first, network-bound
  cap second — order matters.** Capping straight off the raw bibliography, before checking what
  is already locally known, would inspect the *same* first `#{@max_bibliography_candidates}`
  candidates forever: `bibliography/1`'s order is provider-defined and stable call to call, so
  once those are all monitored, every later preview (and every later
  `Cinder.Books.BibliographyRefresher` tick, which reuses this function) would keep re-resolving
  them and never reach the rest. Filtering first — dropping any candidate whose local work
  already has a `:monitored`/`:available`/`:held` `:ebook` target, via one batched
  `work_ids_by_reference/1` lookup — means the capped window is always what is genuinely new, so
  it advances on its own from call to call with no separate cursor to maintain.

  Only the capped remainder is walked through `Identity.resolve/1` — a real HTTP request per
  candidate, which is why the cap exists at all: uncapped, a 200-work bibliography would issue up
  to 200 further provider requests from one call.

  Returns `{:ok, %{eligible: [Identity.resolution()], ambiguous_count: non_neg_integer(),
  remaining: non_neg_integer()}}`. `eligible` never includes a candidate `Identity.resolve/1`
  could not resolve to exactly one work — those are folded into `ambiguous_count` instead,
  matching the contract's "never guess." `remaining` is how many not-yet-monitored candidates the
  cap left unexamined this call — 0 unless the bibliography (after local filtering) exceeds
  #{@max_bibliography_candidates}.
  """
  @spec preview_author_policy(Author.t(), :future | :all) ::
          {:ok,
           %{
             eligible: [Identity.resolution()],
             ambiguous_count: non_neg_integer(),
             remaining: non_neg_integer()
           }}
          | {:error, :no_provider_identity | :providers_unavailable | term()}
  def preview_author_policy(%Author{} = author, policy) when policy in [:future, :all] do
    with {:ok, provider_module, foreign_id} <- author_provider_reference(author),
         {:ok, candidates} <- provider_module.bibliography(foreign_id) do
      {:ok, partition_bibliography(candidates, policy)}
    end
  end

  @doc """
  Confirms a previewed policy: arms exactly `eligible_candidates` and upserts the policy row.

  Takes the **exact** resolution list the caller already holds from a `preview_author_policy/2`
  call and never re-fetches the bibliography or re-resolves a candidate — this is what makes
  "adds exactly the previewed eligible targets" true rather than aspirational, and (reused
  unchanged by `Cinder.Books.BibliographyRefresher`) what keeps one sweep's network cost at the
  same one-bibliography-plus-#{@max_bibliography_candidates}-resolves bound as a single preview,
  not double it.

  Per candidate: `import_resolution/1` (idempotent) folds the already-resolved work into the
  catalog, then arms its `:ebook` target — never `:audiobook`, see the roadmap's "what stays
  out." **Re-verifies eligibility at write time, not just at preview time**: preview and confirm
  are not atomic with each other, so the gap between them is a real window for the target to have
  been claimed by something else — a direct per-work approval, a different admin's confirm of the
  same author, or a prior `Cinder.Books.BibliographyRefresher` tick. A target still `:unmonitored`
  is armed (the guarded `:unmonitored -> :monitored` transition, not the approval choke-point's
  own `arm/2`, which is `:monitored`/`:available`-write-back-compatible on purpose for the
  re-approval case and would otherwise silently overwrite a profile someone else deliberately
  set); anything else is skipped — no write, not counted — rather than clobbered. One candidate's
  failure or skip does not abort the batch. Returns `{:ok, created_count}`; `created_count` is
  `length(eligible_candidates)` only when nothing raced.
  """
  @spec apply_author_policy(Author.t(), :future | :all, Profile.t(), [Identity.resolution()]) ::
          {:ok, non_neg_integer()}
  def apply_author_policy(%Author{} = author, policy, %Profile{} = profile, eligible_candidates)
      when policy in [:future, :all] do
    created_count =
      Enum.count(eligible_candidates, &match?({:ok, _target}, import_and_monitor(&1, profile)))

    {:ok, _policy_row} = set_author_policy(author, policy, profile)
    {:ok, created_count}
  end

  @doc """
  The unattended-sweep counterpart to `apply_author_policy/4`, used only by
  `Cinder.Books.BibliographyRefresher`. Deliberately a SEPARATE choke-point rather than a shared
  one: `apply_author_policy/4` is the explicit admin-confirm COMMAND (it always upserts the
  policy row, which is exactly right when an admin just clicked Confirm) — a background tick has
  no command to issue, only an already-confirmed policy to renew, and must never resurrect or
  overwrite one the admin has since changed.

  `preview_author_policy/2` and this batch's own `Identity.resolve/1` calls can take real wall
  time, and so can the batch's own per-candidate imports; the admin may change the policy, change
  its profile, or revert to `:specific` (deleting the row) at any point during either (#512), or
  even mid-write for one specific candidate (#563: a check-then-write race, not just a
  batch-scoped one). Every candidate's policy re-check and its own import + target-arming write
  now run inside ONE `:immediate`-mode transaction (`import_and_monitor_if_current/5`) — SQLite
  takes the write lock at `BEGIN`, before the policy `SELECT` even runs, so a concurrent policy
  change (also `:immediate` by `config/config.exs`'s `default_transaction_mode`) either commits
  first and is seen by our check, or blocks until our transaction finishes; there is no window
  between the check and the write it guards for a change to land unseen. The first candidate
  whose fresh check no longer matches the `policy`/`profile` this batch was computed against —
  and every one after it — is skipped, not written; an author with no stored policy at all when
  the batch starts also creates nothing. The operator's current policy/profile always stands
  untouched: this never re-upserts it, on any path.
  """
  @spec apply_bibliography_refresh(Author.t(), :future | :all, Profile.t(), [
          Identity.resolution()
        ]) :: {:ok, non_neg_integer()}
  def apply_bibliography_refresh(
        %Author{id: author_id},
        policy,
        %Profile{id: profile_id} = profile,
        eligible_candidates
      )
      when policy in [:future, :all] do
    created_count =
      Enum.count(eligible_candidates, fn candidate ->
        match?(
          {:ok, _target},
          import_and_monitor_if_current(candidate, profile, author_id, policy, profile_id)
        )
      end)

    {:ok, created_count}
  end

  defp current_policy_matches?(author_id, policy, profile_id) do
    match?(
      %EbookAuthorPolicy{policy: ^policy, profile_id: ^profile_id},
      Repo.get_by(EbookAuthorPolicy, author_id: author_id)
    )
  end

  # The policy re-check and this candidate's entire write (work import + target arming) as ONE
  # atomic unit (#563) — see `apply_bibliography_refresh/4`'s doc for why `:immediate` mode is
  # what actually closes the race, not merely wrapping in a transaction. Calls `import_work_in_tx/2`
  # directly rather than the public `import_resolution/1`, which opens its OWN `:immediate`
  # transaction — nesting it here would nest a second `Repo.transaction`/rollback boundary inside
  # this one, the same reason `Cinder.Books.Adoption.adopt_work/3` calls it directly too. The
  # target's broadcast follows the commit (`Cinder.GuardedWrite.transaction/2`).
  # `isolate`-style exception handling, same as `import_and_monitor/2`: one candidate's exception
  # must not abort the batch.
  defp import_and_monitor_if_current(
         %{work: work, provider: provider},
         profile,
         author_id,
         policy,
         profile_id
       ) do
    GuardedWrite.transaction(
      fn ->
        if current_policy_matches?(author_id, policy, profile_id),
          do: import_and_arm_in_tx(work, provider, profile),
          else: Repo.rollback(:policy_changed)
      end,
      mode: :immediate
    )
  rescue
    e ->
      Logger.warning(
        "author policy candidate failed: #{Exception.format(:error, e, __STACKTRACE__)}"
      )

      {:error, :exception}
  catch
    kind, value ->
      Logger.warning(
        "author policy candidate failed: #{Exception.format(kind, value, __STACKTRACE__)}"
      )

      {:error, :exception}
  end

  # The write half, inside import_and_monitor_if_current/5's own transaction: import the work,
  # then arm its target under the checked-current policy/profile. A rejected target write rolls
  # back the whole candidate (policy stands untouched either way — this never re-upserts it).
  defp import_and_arm_in_tx(work, provider, profile) do
    imported = import_work_in_tx(work, to_string(provider))

    case arm_new_policy_target(imported, profile) do
      {:ok, target} -> target
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp author_provider_reference(%Author{id: id}) do
    Identifier
    |> where([i], i.author_id == ^id and i.kind == "author")
    |> Repo.all()
    |> List.first()
    |> author_reference_module()
  end

  defp author_reference_module(nil), do: {:error, :no_provider_identity}

  defp author_reference_module(%Identifier{provider: provider, foreign_id: foreign_id}) do
    case provider_module_named(provider) do
      nil -> {:error, :no_provider_identity}
      module -> {:ok, module, foreign_id}
    end
  end

  defp provider_module_named(provider) when is_binary(provider),
    do: Enum.find(Metadata.providers(), &(to_string(&1.provider()) == provider))

  defp partition_bibliography(candidates, policy) do
    new_candidates =
      candidates
      |> drop_locally_monitored()
      |> prioritize_unresolved(policy)

    remaining = max(length(new_candidates) - @max_bibliography_candidates, 0)
    capped = Enum.take(new_candidates, @max_bibliography_candidates)
    {eligible, ambiguous_count} = resolve_eligible(capped, policy)

    %{eligible: eligible, ambiguous_count: ambiguous_count, remaining: remaining}
  end

  # The cheap, local, no-network pass — run BEFORE the cap. See `preview_author_policy/2`'s doc.
  defp drop_locally_monitored(candidates) do
    refs = Enum.map(candidates, &{&1.provider, &1.foreign_id})
    work_ids = work_ids_by_reference(refs)
    statuses = work_ids |> Map.values() |> Enum.uniq() |> target_statuses()

    Enum.reject(candidates, fn candidate ->
      case Map.get(work_ids, {to_string(candidate.provider), candidate.foreign_id}) do
        nil -> false
        work_id -> Map.get(statuses, {work_id, :ebook}) in [:monitored, :available, :held]
      end
    end)
  end

  # A cheap, local, no-network REORDER, run BEFORE the cap and specific to :future — it never
  # discards a candidate, only moves one whose OWN bibliography-listing `first_published_year`
  # (from the SAME bulk `Metadata.bibliography/1` call, at no extra network cost) is a definite
  # past year to the END of the list. `Enum.sort_by/2` is stable, so within each group
  # (definite-past vs. everything else) the provider's own relative order is unchanged.
  #
  # Without this, a long run of already-published leading works (the common case: a prolific
  # author's back catalog sorts ahead of their next unreleased book in most providers' own
  # bibliography order) permanently occupies every pass's cap: a candidate `accept_if_wanted/2`
  # rejects is never monitored, so it never drops out of `drop_locally_monitored/1`'s own filter
  # either, and the SAME first #{@max_bibliography_candidates} keep getting re-resolved and
  # re-rejected on every preview or refresher tick — future-author monitoring never reaches the
  # work actually worth watching for (#511).
  #
  # Deliberately a reorder, not an outright reject: `Metadata.bibliography/1`'s own year is a
  # coarser, SEPARATELY-fetched snapshot than the network-resolved `first_published_on`
  # `accept_if_wanted/2` actually checks — the behaviour gives no guarantee the two stay
  # consistent (Open Library, notably, obtains them via different requests), so discarding on the
  # summary alone could permanently hide a work whose corrected, authoritative date turns out to
  # be in the future. Every candidate within the capped window still reaches
  # `Identity.resolve/1`; deprioritizing only means a stale/wrong summary at worst delays that
  # candidate's OWN resolve to a later slot in this pass (or a later pass, once the bibliography
  # exceeds the cap) — moving the genuinely promising candidates to the FRONT is what reaches an
  # upcoming work, not removing anyone from consideration. A year that is unknown or the current
  # one is treated the same as "not a definite past year" and keeps its original position.
  defp prioritize_unresolved(candidates, :future) do
    current_year = Date.utc_today().year
    Enum.sort_by(candidates, &known_past_year?(&1.first_published_year, current_year))
  end

  defp prioritize_unresolved(candidates, :all), do: candidates

  defp known_past_year?(year, current_year) when is_integer(year), do: year < current_year
  defp known_past_year?(_year, _current_year), do: false

  # The capped, network-bound pass: one `Identity.resolve/1` call per remaining candidate, at
  # most `@max_bibliography_candidates` of them. A candidate the provider fails to re-serve, or
  # that resolves ambiguously, is counted but never listed as eligible.
  defp resolve_eligible(candidates, policy) do
    {eligible, ambiguous_count} =
      Enum.reduce(candidates, {[], 0}, fn candidate, {eligible, ambiguous} ->
        case resolve_bibliography_candidate(candidate, policy) do
          {:ok, resolution} -> {[resolution | eligible], ambiguous}
          :rejected -> {eligible, ambiguous}
          :ambiguous -> {eligible, ambiguous + 1}
        end
      end)

    {Enum.reverse(eligible), ambiguous_count}
  end

  defp resolve_bibliography_candidate(candidate, policy) do
    reference = Identity.reference_for(candidate.provider, candidate.foreign_id)

    case Identity.resolve(reference) do
      {:ok, resolution} -> accept_if_wanted(resolution, policy)
      {:unresolved, _reason} -> :ambiguous
      {:error, _reason} -> :ambiguous
    end
  end

  # Readarr's own "Future Books" semantics: a work whose publication date is unknown or not yet
  # past — the only reading consistent with "future works" as a *narrower* policy than "all
  # works." `:all` excludes nothing here.
  defp accept_if_wanted(%{work: %{first_published_on: date}} = resolution, :future) do
    if is_nil(date) or Date.compare(date, Date.utc_today()) != :lt,
      do: {:ok, resolution},
      else: :rejected
  end

  defp accept_if_wanted(resolution, :all), do: {:ok, resolution}

  # `isolate`-style: one candidate's exception does not abort the batch. Books has no
  # `PollerSkeleton` of its own to lean on here — `apply_author_policy/4` runs from a LiveView
  # `start_async`, not a poller tick.
  defp import_and_monitor(resolution, profile) do
    with {:ok, work} <- import_resolution(resolution) do
      arm_new_policy_target(work, profile)
    end
  rescue
    e ->
      Logger.warning(
        "author policy candidate failed: #{Exception.format(:error, e, __STACKTRACE__)}"
      )

      {:error, :exception}
  catch
    kind, value ->
      Logger.warning(
        "author policy candidate failed: #{Exception.format(kind, value, __STACKTRACE__)}"
      )

      {:error, :exception}
  end

  # Arms a bulk-policy candidate only while its target is still exclusively unclaimed —
  # `:unmonitored`, meaning nothing has monitored it since `preview_author_policy/2` computed
  # `eligible`. Deliberately does NOT reuse `monitor_target/3`'s `arm/2`: that function is
  # `:monitored`/`:available`-write-back-compatible on purpose, for the *approval* choke-point's
  # "a second requester approving an already-satisfied work takes the profile" case — reusing it
  # here would let a stale bulk-policy confirm silently overwrite the profile a direct approval,
  # a different admin's confirm, or a prior `Cinder.Books.BibliographyRefresher` tick already set
  # in the gap between preview and confirm (preview and confirm are not atomic with each other).
  # `transition_target/3`'s guard is the actual race-closer, not just a defensive read: it is an
  # atomic `UPDATE ... WHERE status = 'unmonitored'`, so a concurrent claim landing between
  # `ensure_target/2`'s read and this write loses the guard (`{:error, :stale_status}`) instead of
  # being silently clobbered.
  defp arm_new_policy_target(%Work{} = work, %Profile{kind: :ebook} = profile) do
    with {:ok, target} <- ensure_target(work, :ebook) do
      case target do
        %BookTarget{status: :unmonitored} ->
          transition_target(target, %{status: :monitored, profile_id: profile.id},
            expect: :unmonitored
          )

        %BookTarget{} ->
          {:error, :already_claimed}
      end
    end
  end

  defp arm_new_policy_target(%Work{}, %Profile{}), do: {:error, :invalid_media_profile}

  @doc """
  Folds a `Cinder.Books.Identity` resolution into the catalog in one transaction: the work and its
  provider identifier, each identified contributor as an author plus an ordered credit, the digital
  editions with their own identifiers and normalized ISBN/ASIN, and the series memberships.

  Idempotent. Everything is keyed off `book_identifiers`, so re-importing the same work — from the
  same provider, from the other one, or with a different ISBN in the payload — updates in place
  rather than duplicating.

  **Only fields the provider actually returned are written.** A payload missing `overview` leaves
  an existing overview alone instead of nilling it, which is what makes a partial or degraded
  provider response safe to import.

  Credits and series memberships follow the same rule at list granularity: a **non-empty** list
  replaces the stored rows wholesale, so they are exactly what the last successful import said
  rather than an accreted union of every provider that ever ran — while an **empty** list is read
  as "the provider said nothing" and leaves the stored rows alone. `OpenLibrary.get_work/1`
  reports `series: []` unconditionally and drops contributors whenever Open Library omits
  `author_key`, so without that reading a routine refresh would erase both.

  The cost is that an empty list and "genuinely none" are currently the same thing, so nothing can
  clear a credit or membership once stored. No caller needs to yet. When one does, the fix is for
  an adapter to distinguish the two — `series: nil` for "this provider does not report series"
  against `series: []` for "this work has none" — rather than to bring the wholesale wipe back.

  A contributor the provider named but did not identify is dropped, not invented, and the work is
  flagged `contributors_incomplete`.
  """
  def import_resolution(%{work: work, provider: provider}) do
    Repo.transaction(fn -> import_work_in_tx(work, to_string(provider)) end, mode: :immediate)
  end

  @doc false
  # The non-transactional fold `import_resolution/1` wraps above. Exposed so
  # `Cinder.Books.Adoption.adopt_work/3` (B6c) can fold a resolved work into the catalog inside
  # its OWN transaction — calling `import_resolution/1` itself there would nest a second
  # `Repo.transaction`/rollback boundary inside the first. `import_resolution/1`'s own doc
  # applies unchanged; this is the same body, not a different one.
  def import_work_in_tx(work, provider) do
    {contributors, dropped?} = identified_contributors(work.contributors)

    attrs =
      %{
        title: work.title,
        first_published_on: work.first_published_on,
        overview: work.overview,
        contributors_incomplete: work.contributors_incomplete or dropped?
      }
      |> drop_nils()
      |> Map.put(:identifier, %{provider: provider, kind: "work", foreign_id: work.foreign_id})

    record = upsert_in_tx(Work, :work_id, %Work{}, attrs, &Work.changeset/2)

    put_credits(record, contributors, provider)
    put_series(record, work.series, provider)
    Enum.each(work.editions, &put_edition(record, &1, provider))

    record
  end

  @doc false
  # Durably stamps a namespaced provider identifier onto an already-imported Cinder work, inside
  # the caller's own transaction. `Cinder.Books.Adoption.adopt_work/3` (B6c) uses this to record
  # `book_identifiers{provider: "readarr", kind: "work", foreign_id: <bookshelf foreign id>}` —
  # the fact `Cinder.Library.MigrationAdoption.Readarr.plan/2`'s local-cache pass reads on the
  # next preview. `on_conflict: :nothing` mirrors `put_normalized_identifier/4`'s own idempotent
  # insert: a retried/replayed adopt of the same work is a no-op here, never a duplicate-key
  # error.
  def stamp_identifier_in_tx(%Work{id: id}, provider, foreign_id) do
    insert_identifier(
      %Identifier{work_id: id},
      %{provider: provider, kind: "work", foreign_id: foreign_id},
      on_conflict: :nothing,
      conflict_target: [:provider, :kind, :foreign_id]
    )
  end

  # A contributor with no provider id cannot be identified across refreshes, and the contract
  # forbids inventing one. Drop it and let `contributors_incomplete` carry the signal.
  # `dropped?` is measured before deduplicating: Open Library's parallel author arrays repeat a
  # key for works with duplicated author entries, and a repeat is not a missing contributor.
  # Comparing against the post-dedup length would flag those works for operator review over
  # nothing.
  defp identified_contributors(contributors) do
    identified = Enum.filter(contributors, &present?(&1.foreign_id))

    {Enum.uniq_by(identified, &{&1.foreign_id, &1.role}),
     length(identified) != length(contributors)}
  end

  # An empty list is "the provider said nothing", not "the provider said none" — the same rule
  # `drop_nils/1` applies to scalars. Open Library omits `author_key` for works with no linked
  # author record, and author merges change that over time, so replacing wholesale would let one
  # such response wipe every stored credit.
  defp put_credits(_work, [], _provider), do: :ok

  defp put_credits(work, contributors, provider) do
    Repo.delete_all(from c in Credit, where: c.work_id == ^work.id)

    contributors
    |> Enum.with_index()
    |> Enum.each(fn {contributor, position} ->
      author =
        upsert_in_tx(
          Author,
          :author_id,
          %Author{},
          %{
            name: contributor.name,
            identifier: %{
              provider: provider,
              kind: "author",
              foreign_id: contributor.foreign_id
            }
          },
          &Author.changeset/2
        )

      work
      |> put_credit(%{author_id: author.id, role: contributor.role, position: position})
      |> or_rollback()
    end)
  end

  # Same rule as `put_credits/3`, and it matters more here: `OpenLibrary.get_work/1` always
  # reports `series: []` because the search document carries none, so without this every refresh
  # of an OL-identified work would clear memberships another provider had established.
  defp put_series(_work, [], _provider), do: :ok

  defp put_series(work, series, provider) do
    Repo.delete_all(from m in SeriesMembership, where: m.work_id == ^work.id)

    series
    |> Enum.uniq_by(& &1.name)
    |> Enum.each(fn entry ->
      work
      |> put_series_membership(%{name: entry.name, position: entry.position, provider: provider})
      |> or_rollback()
    end)
  end

  defp put_edition(work, edition, provider) do
    attrs =
      %{
        media_kind: edition.media_kind,
        title: edition.title,
        language: edition.language,
        format: edition.format,
        publisher: edition.publisher,
        release_date: edition.release_date,
        abridged: edition.abridged
      }
      |> drop_nils()
      |> Map.merge(%{
        work_id: work.id,
        identifier: %{provider: provider, kind: "edition", foreign_id: edition.foreign_id}
      })

    record =
      upsert_in_tx(
        Edition,
        :edition_id,
        %Edition{work_id: work.id},
        attrs,
        &Edition.changeset/2
      )

    put_normalized_identifier(record, "isbn", "isbn13", edition.isbn13)
    put_normalized_identifier(record, "asin", "asin", edition.asin)
  end

  # ISBN/ASIN are stored normalized, so "978-1-4000-3341-6" and "9781400033416" are one identifier
  # rather than two rows nothing can join on.
  #
  # on_conflict: :nothing — an ISBN already recorded against a different edition keeps pointing
  # where it is. Re-pointing a normalized identifier is an identity change, and the contract wants
  # those backed by evidence, not by whichever provider ran last.
  defp put_normalized_identifier(edition, provider, kind, value) do
    case normalize_identifier(value) do
      nil ->
        :ok

      normalized ->
        insert_identifier(
          %Identifier{edition_id: edition.id},
          %{provider: provider, kind: kind, foreign_id: normalized},
          on_conflict: :nothing,
          conflict_target: [:provider, :kind, :foreign_id]
        )
    end
  end

  defp normalize_identifier(value) when is_binary(value) do
    case value |> String.upcase() |> String.replace(~r/[^0-9A-Z]/, "") do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_identifier(_value), do: nil

  defp or_rollback({:ok, record}), do: record
  defp or_rollback({:error, changeset}), do: Repo.rollback(changeset)

  defp drop_nils(attrs), do: Map.reject(attrs, fn {_key, value} -> is_nil(value) end)

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # Take the write lock before lookup so concurrent upserts cannot share a stale snapshot.
  defp upsert_by_identifier(schema, subject_key, initial, attrs, changeset_fun) do
    Repo.transaction(
      fn -> upsert_in_tx(schema, subject_key, initial, attrs, changeset_fun) end,
      mode: :immediate
    )
  end

  # The body of `upsert_by_identifier/5` without its transaction, so `import_resolution/1` can
  # fold a whole work — author, work, editions, identifiers — into one.
  defp upsert_in_tx(schema, subject_key, initial, attrs, changeset_fun) do
    attrs = Map.new(attrs)
    identifier_attrs = attrs |> Map.fetch!(:identifier) |> Map.new()

    case Repo.get_by(
           Identifier,
           provider: Map.fetch!(identifier_attrs, :provider),
           kind: Map.fetch!(identifier_attrs, :kind),
           foreign_id: Map.fetch!(identifier_attrs, :foreign_id)
         ) do
      nil -> insert_subject(initial, attrs, identifier_attrs, changeset_fun)
      identifier -> update_subject(schema, subject_key, identifier, attrs, changeset_fun)
    end
  end

  defp insert_subject(initial, attrs, identifier_attrs, changeset_fun) do
    with {:ok, subject} <- initial |> changeset_fun.(attrs) |> Repo.insert(),
         {:ok, _identifier} <- put_identifier(subject, identifier_attrs) do
      subject
    else
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp update_subject(
         Edition,
         :edition_id,
         %{edition_id: id},
         %{work_id: work_id} = attrs,
         changeset_fun
       )
       when not is_nil(id) do
    case Repo.get!(Edition, id) do
      %Edition{work_id: ^work_id} = edition ->
        edition |> changeset_fun.(attrs) |> update_or_rollback()

      %Edition{} ->
        Repo.rollback(:identifier_subject_mismatch)
    end
  end

  defp update_subject(schema, subject_key, identifier, attrs, changeset_fun) do
    case Map.fetch!(identifier, subject_key) do
      nil -> Repo.rollback(:identifier_subject_mismatch)
      id -> schema |> Repo.get!(id) |> changeset_fun.(attrs) |> update_or_rollback()
    end
  end

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, subject} -> subject
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp insert_identifier(identifier, attrs, opts \\ []) do
    identifier
    |> Identifier.changeset(Map.new(attrs))
    |> Repo.insert(opts)
  end

  defp insert_credit(%Credit{} = credit, attrs) do
    attrs = Map.new(attrs)

    %Credit{credit | author_id: Map.get(attrs, :author_id)}
    |> Credit.changeset(attrs)
    |> Repo.insert()
  end
end
