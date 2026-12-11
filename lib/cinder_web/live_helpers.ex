defmodule CinderWeb.LiveHelpers do
  @moduledoc """
  Small, view-agnostic helpers shared by the LiveViews, and by the Discord and email notifiers
  for `book_hold_reason/1`. Pure functions only — no markup (that lives in
  `CinderWeb.CoreComponents`).
  """
  use Gettext, backend: CinderWeb.Gettext

  import CinderWeb.CoreComponents, only: [language_label: 1]

  alias Cinder.{Catalog, Settings}
  alias Cinder.Download.ContentPolicy

  @doc """
  Render-time localized title for a movie/series/episode (or any map/struct carrying
  `title` + `localizations`). LiveView assigns hold the canonical struct always —
  locale only ever applies here, at render time.
  """
  def media_title(media, locale), do: Catalog.localized_title(media, locale)

  @doc "Render-time localized overview, same rule as `media_title/2`."
  def media_overview(media, locale), do: Catalog.localized_overview(media, locale)

  @doc """
  Case- and accent-folded sort key, so "Amélie" lands next to "Amelie" instead of after
  "Zorro". Codepoint order, not locale collation — "Eclair" still sorts before "Éclair"
  rather than interleaving, which is fine at household scale. Total, like
  `Cinder.Acquisition.nfd/1`: `characters_to_nfd_binary/1` returns `{:error, _, _}` on
  malformed UTF-8, and a raise here would happen inside `render/1` and take the whole
  page down. Shared by `LibraryLive` (sort) and `ActivityLive` (held-series ordering).
  """
  def fold_title(title) do
    case :unicode.characters_to_nfd_binary(title) do
      binary when is_binary(binary) -> String.downcase(binary)
      _ -> String.downcase(title)
    end
  end

  @doc """
  Finds an item in `collection` whose `id` stringifies to `id` (a client-supplied,
  string `phx-value`). The string compare is forged-id-safe: a non-numeric value
  resolves to `nil` rather than reaching `String.to_integer/1` or `Repo.get`.
  """
  def find_by_id(collection, id), do: Enum.find(collection, &(to_string(&1.id) == id))

  @doc """
  Replaces `item` in `list` if an entry with the same `id` exists, else prepends it.
  Used to keep a live list in sync with `{:*_updated}` / `{:*_created}` broadcasts.
  """
  def upsert_by_id(list, item) do
    if Enum.any?(list, &(&1.id == item.id)),
      do: Enum.map(list, &if(&1.id == item.id, do: item, else: &1)),
      else: [item | list]
  end

  @doc """
  Reduces request rows (newest-first) to a `key => status` map, keeping the first
  (newest) status seen per key. `key_fun` picks the key (e.g. `&Cinder.Requests.Target.key/1`,
  never a raw `target_id`, whose meaning differs per target type).
  """
  def latest_status_by(items, key_fun) do
    Enum.reduce(items, %{}, fn r, acc -> Map.put_new(acc, key_fun.(r), r.status) end)
  end

  @doc """
  Folds a book's request status and its `book_targets` status into one badge state. Single source
  of truth for every book-badge surface: Discover's cards, the book detail page, and the library
  page read the same two inputs, and deriving them separately is how the two drift into
  disagreeing about one work. This answers "what is this work's status for this viewer right
  now" — a live, current-state question — which is why the target always outranks the request,
  `:denied` included: a household is single-shared, so a book a *different* request made
  `:available` is genuinely available to everyone, and telling a denied requester otherwise would
  hide a book they can already open and (on Discover's book detail page) wrongly re-offer a
  request button for it.

  `CinderWeb.MyRequestsLive` is a DIFFERENT question — "what happened to each of MY own past
  requests" — and answers it with its own local `:denied` short-circuit in `book_badge/2` rather
  than here, precisely so that history-of-my-requests view can diverge from this one without
  every other current-status surface inheriting it.

  The target outranks the request once it exists — an approved request whose target has since gone
  `:available` is available, not merely approved. `:monitored` outranks a *pending* request for the
  same reason: a second household member requesting a work someone else already had approved is
  waiting on nothing, and telling them "Pending" invites them to chase an admin who has no action
  left to take.

  `:held` outranks the request for the same reason `:available` does, and B4b is when it started
  to matter: the acquisition pipeline now parks a target `:held` with a `hold_reason` on a dead
  download, a refused payload, or a rejected submission. Falling through to the request status
  left every one of those reading "Approved" forever — the household member is told Cinder is
  fetching their book while nothing is, which is the same invisible-failure the pipeline's own
  hold exists to prevent.

  A linked target with no request backing it (`nil`) and still `:unmonitored` renders explicitly
  rather than falling to `:none` (no badge at all): nothing produces this combination today — both
  production callers of `monitor_target/3` monitor the target inside the same transaction that
  approves its request — but B5's planned pause/resume control will set an *existing*, still-linked
  target back to `:unmonitored`, and a blank badge on every book-badge surface at once is worse
  than a plain "Unmonitored" label.
  """
  @spec book_badge_state(atom() | nil, atom() | nil) :: atom()
  def book_badge_state(_request, :available), do: :available
  def book_badge_state(_request, :held), do: :held
  def book_badge_state(_request, :monitored), do: :approved
  def book_badge_state(:pending, _target), do: :pending
  def book_badge_state(:approved, _target), do: :approved
  def book_badge_state(:denied, _target), do: :denied
  def book_badge_state(nil, :unmonitored), do: :unmonitored
  def book_badge_state(_request, _target), do: :none

  @doc """
  Whether a failed `Requests.create_request/2` changeset is the benign duplicate-pending
  case (the `requests_pending_unique` index; Ecto tags it `constraint: :unique`). Any
  other changeset failure is a real error, not a reassuring "already requested" toast.
  """
  def duplicate_request?(%Ecto.Changeset{} = changeset) do
    Enum.any?(changeset.errors, fn {_field, {_msg, opts}} -> opts[:constraint] == :unique end)
  end

  @doc ~S"""
  The render-time localized display title for a request row: "Title: Season N" for a
  season request, the localized title otherwise. A request row carries its own
  `localizations` copy, so this goes through `Catalog.localized_title/2` like any
  other media.
  """
  def request_title(%{target_type: "season"} = r, locale),
    do:
      gettext("%{title}: Season %{number}",
        title: Catalog.localized_title(r, locale),
        number: r.season_number
      )

  # Same argument as the season clause: a book request's own :title column holds only the work
  # title, and one work can carry an independent eBook and audiobook request, so rendering it
  # bare makes the two rows identical in the queue an admin approves from.
  def request_title(%{target_type: "book", media_kind: :ebook} = r, locale),
    do: gettext("%{title} (eBook)", title: Catalog.localized_title(r, locale))

  def request_title(%{target_type: "book", media_kind: :audiobook} = r, locale),
    do: gettext("%{title} (audiobook)", title: Catalog.localized_title(r, locale))

  def request_title(r, locale), do: Catalog.localized_title(r, locale)

  @doc """
  A plain-English line under an in-flight/parked movie card: what phase it's in (with the
  search attempt count) or why it's stuck and what to do. Complements the badge, which
  names the state. `/activity` falls back to it when a movie has no `failure_reason`.
  `/my-requests` renders it through `pipeline_hint/2`, which keeps its text except for a parked
  movie that a viewer who is not an admin requested.
  """
  def pipeline_hint(%{status: :searching, search_attempts: n}),
    do: gettext("Searching indexers (attempt %{n})", n: n + 1)

  # `Cinder.Download` hands two picks to `MovieLifecycle.no_match/2`: `:no_language_match`, a
  # strict audio language pick that left no release, and `:no_match`, a search that left none for
  # any other reason. The movie row keeps no record of which (#2139), so the hint names the audio
  # language rule beside size and quality.
  def pipeline_hint(%{status: :no_match}),
    do:
      gettext(
        "No release matched your size, quality or audio language rules yet. Open it to retry or adjust."
      )

  # Several causes park a movie at `:search_failed`, among them failed indexer searches and
  # download-client submission failures. The movie row keeps no record of the cause (#1721), so
  # the hint names both the indexers and the download client.
  def pipeline_hint(%{status: :search_failed}),
    do:
      gettext(
        "Cinder couldn't search the indexers or hand a release to the download client. Open it to retry."
      )

  def pipeline_hint(%{status: :import_failed}),
    do: gettext("The download finished but couldn't be imported. Open it to retry.")

  def pipeline_hint(_movie), do: nil

  @doc """
  `pipeline_hint/1` for a viewer of the given role on `/my-requests`. An admin gets it as it is.
  Any other role cannot open `/movies/:id` (#1752), so for a parked movie it keeps the first
  sentence and says an admin can retry it in place of the sentence that says to open it.
  """
  def pipeline_hint(movie, :admin), do: pipeline_hint(movie)

  def pipeline_hint(%{status: :no_match}, _role),
    do:
      gettext(
        "No release matched your size, quality or audio language rules yet. An admin can retry it."
      )

  def pipeline_hint(%{status: :search_failed}, _role),
    do:
      gettext(
        "Cinder couldn't search the indexers or hand a release to the download client. An admin can retry it."
      )

  def pipeline_hint(%{status: :import_failed}, _role),
    do: gettext("The download finished but couldn't be imported. An admin can retry it.")

  def pipeline_hint(movie, _role), do: pipeline_hint(movie)

  @doc """
  Plain-English hold reason: which safety check failed, plus the offending file names or
  episode ids — reused straight off the persisted `mapping_issue` (no separate display
  model). Grab-specific, so only `/activity` (the only surface rendering individual TV
  grabs) calls this today.
  """
  def mapping_reason(%{"reason" => "unresolved_file", "relative_paths" => paths}),
    do: gettext("Couldn't match to an episode: %{paths}", paths: path_list(paths))

  def mapping_reason(%{"reason" => "outside_authoritative_set", "relative_paths" => paths}),
    do: gettext("Matched an episode outside this release: %{paths}", paths: path_list(paths))

  def mapping_reason(%{"reason" => "duplicate_episode_assignment", "relative_paths" => paths}),
    do: gettext("More than one file matched the same episode: %{paths}", paths: path_list(paths))

  def mapping_reason(%{
        "reason" => "missing_episode_assignment",
        "candidate_episode_ids" => episode_ids
      }),
      do: gettext("No file found for episode id(s): %{ids}", ids: id_list(episode_ids))

  def mapping_reason(%{
        "reason" => "reserved_set_divergence",
        "candidate_episode_ids" => episode_ids
      }),
      do:
        gettext(
          "The library's episodes no longer match what this grab reserved; affected episode id(s): %{ids}",
          ids: id_list(episode_ids)
        )

  def mapping_reason(_issue), do: gettext("This release needs manual attention.")

  defp path_list(paths) when is_list(paths) and paths != [], do: Enum.join(paths, ", ")
  defp path_list(_paths), do: gettext("unknown file")

  defp id_list(ids) when is_list(ids) and ids != [], do: Enum.join(ids, ", ")
  defp id_list(_ids), do: gettext("unknown")

  @doc """
  Plain-English search-time hold reason (`anime_hold_reason`, the AnimePreferences.resolve
  error) naming the fix — cleared as soon as the operator makes that fix, or by a sweep once
  preferences resolve.
  Shared by `/activity` (movies + held series) and `/my-requests` (a requester's own held
  movie rows).
  """
  def anime_hold_reason("original_language_required"),
    do:
      gettext(
        "Dual audio needs this title's original language, which is unknown: on its detail page, choose an Audio pick other than \"%{dual}\", or fix the title's original-language metadata.",
        dual: language_label("dual")
      )

  def anime_hold_reason("subtitle_language_required"),
    do:
      gettext(
        "Requiring embedded subtitles needs subtitle languages: configure them in Settings."
      )

  def anime_hold_reason(_reason),
    do: gettext("The Anime release preferences can't be satisfied for this title.")

  @doc """
  A held book target's stored `hold_reason` in words. `Cinder.Books.hold_target/5` stores a
  reason code (`download_not_found`) or a code and a detail (`download_error: Paused on
  duplicate`). A known code reads as its sentence, followed by the detail when there is one. A
  `blocked_content` detail that `Cinder.Download.ContentPolicy.blocked_file/1` reads instead names
  the blocked file inside one sentence, with no detail after it. The
  known codes are the producers' lists (`Cinder.Download.Watch.failure_codes/0`,
  `Cinder.Download.BookPoller.permanent_import_errors/0` and `retried_import_errors/0`,
  `Cinder.Download.permanent_submission_errors/0`), the watch's `stalled` and
  `blocked_content`, the indexer failures `indexer_changed` and `indexer_auth_failed`
  (`Cinder.Download.GrabFailure`), and `grab_retries_exhausted` and `bad_download_file`, in the
  form `hold_target/5` stores: an atom's name, or the inspected
  `{:unexpected_destination_type, type}` refusal. Anything else (a row from before #733 reading
  `download_failed`, a bare client message, another inspected term) is shown as stored, and `nil`
  reads as an empty string.

  Shared by `/books/:id`, the "Held books" rows on `/activity`, and the Discord and email
  notifications for a held book. The generic webhook keeps the stored code, which automations
  match on.
  """
  @spec book_hold_reason(String.t() | nil) :: String.t()
  def book_hold_reason(nil), do: ""

  def book_hold_reason(reason) when is_binary(reason) do
    [code | detail] = String.split(reason, ": ", parts: 2)

    case {hold_sentence(code), detail} do
      {nil, _detail} -> reason
      {sentence, []} -> sentence
      {sentence, [detail]} when code == "blocked_content" -> blocked_content(sentence, detail)
      {sentence, [detail]} -> with_detail(sentence, String.trim(detail))
    end
  end

  # The content check's detail names the blocked file in Cinder's own English
  # (`Cinder.Download.ContentPolicy.check/2`), so the file goes into one translated sentence
  # instead of an English `Details:` tail (#913). A detail in another shape keeps the tail.
  defp blocked_content(sentence, detail) do
    case ContentPolicy.blocked_file(detail) do
      {:ok, ""} ->
        sentence

      {:ok, file} ->
        gettext("The download holds a blocked file (%{file}) and no book.", file: file)

      :error ->
        with_detail(sentence, String.trim(detail))
    end
  end

  # The import journal's codes share one sentence. A tuple reason is stored inspected
  # (`Cinder.Books.hold_target/5`), so the refusal is matched in that form.
  @import_stage_codes ~w(import_stage_busy import_stage_destination_changed
                         import_stage_journal_missing import_stage_file_changed
                         import_stage_backup_changed import_stage_restore_changed
                         import_stage_quarantined stale_import_stage)

  @unexpected_destination_types for type <- [:directory, :symlink, :device, :other],
                                    do: inspect({:unexpected_destination_type, type})

  defp with_detail(sentence, ""), do: sentence

  defp with_detail(sentence, detail),
    do: gettext("%{reason} Details: %{detail}", reason: sentence, detail: detail)

  # `Cinder.Download.Watch.failure_codes/0`
  defp hold_sentence("download_not_found"),
    do: gettext("The download client no longer has this download.")

  defp hold_sentence("no_content_path"),
    do: gettext("The download finished, but the download client did not say where its files are.")

  defp hold_sentence("download_error"),
    do: gettext("The download client reported that the download failed.")

  # The download watch's other two verdicts that hold a book.
  defp hold_sentence("stalled"), do: gettext("The download stopped making progress.")

  defp hold_sentence("blocked_content"),
    do: gettext("The download holds a blocked file, such as a program, and no book.")

  # `Cinder.Download.BookPoller.permanent_import_errors/0`
  defp hold_sentence("no_book_file"),
    do: gettext("The download has no book file Cinder can import.")

  defp hold_sentence("ambiguous_book_files"),
    do: gettext("The download has several book files, and Cinder can't tell which one to import.")

  defp hold_sentence("unsupported_archive"),
    do:
      gettext(
        "The download holds an archive Cinder can't extract: its format isn't supported on this install, its volume set is incomplete, it is nested or one of several, or other files sit beside it."
      )

  defp hold_sentence("unsafe_source"),
    do:
      gettext(
        "Cinder won't read a file in the download: it is outside the download folders, a link, not a regular file, or in a format the import does not accept."
      )

  defp hold_sentence("book_file_exists"),
    do: gettext("Another book already has a file at this book's library path.")

  defp hold_sentence("archive_entry_limit"),
    do: gettext("The archive holds more files than Cinder's limit.")

  defp hold_sentence("archive_size_limit"),
    do: gettext("The archive unpacks to more than Cinder's size limit.")

  defp hold_sentence("archive_entry_unsafe"),
    do:
      gettext("The archive holds a link, a special file, or a file whose path points outside it.")

  defp hold_sentence("archive_corrupt"),
    do: gettext("The archive is damaged and can't be extracted.")

  defp hold_sentence("archive_timeout"), do: gettext("Extracting the archive took too long.")

  defp hold_sentence("mixed_book_filenames"),
    do:
      gettext(
        "The audiobook's files have different names, so they may belong to different books."
      )

  defp hold_sentence("mixed_book_tags"),
    do:
      gettext(
        "The audiobook's files are tagged with different albums, so they may belong to different books."
      )

  defp hold_sentence("track_order_unknown"),
    do: gettext("Cinder can't tell the order of the audiobook's files.")

  defp hold_sentence("track_order_contradictory"),
    do: gettext("The audiobook's track numbers contradict each other.")

  defp hold_sentence("container_mismatch"),
    do: gettext("The audiobook's files are not all in the same format.")

  defp hold_sentence("too_many_tracks"),
    do: gettext("The audiobook has more files than Cinder's limit.")

  # `Cinder.Download.permanent_submission_errors/0`
  defp hold_sentence("unsupported_download_url"),
    do: gettext("The download client can't use this release's download link.")

  defp hold_sentence("bad_torrent"), do: gettext("This release's torrent file can't be read.")

  defp hold_sentence("invalid_intent_release"),
    do: gettext("Cinder can no longer read the download link it saved for this release.")

  defp hold_sentence("add_rejected"), do: gettext("The download client refused this release.")

  # `Cinder.Download.GrabFailure`'s two indexer failures, then the codes #1658 holds a book under
  # when its indexer keeps failing to send the file or sends one of the wrong kind.
  defp hold_sentence("indexer_changed"),
    do:
      gettext(
        "The indexer this release came from was changed or deleted after the search. Search again."
      )

  defp hold_sentence("indexer_auth_failed"),
    do:
      gettext(
        "The indexer rejected Cinder's credentials for this download. Update them in Settings, then search again."
      )

  defp hold_sentence("grab_retries_exhausted"),
    do: gettext("The indexer kept failing to send this download. Search again.")

  defp hold_sentence("bad_download_file"),
    do: gettext("The indexer sent a file that is neither an NZB nor a torrent.")

  # `Cinder.Download.BookPoller.retried_import_errors/0`
  defp hold_sentence("format_mismatch"),
    do:
      gettext(
        "A file in the download is not in the format its name claims, or Cinder can't read its first bytes."
      )

  defp hold_sentence(code) when code in ["unsafe_destination", "unsafe_delete"],
    do:
      gettext(
        "Cinder won't change files at this book's library path: it is outside the library folder, it or a folder on the way is a link, or Cinder can't check it."
      )

  defp hold_sentence("library_not_configured"),
    do: gettext("No library folder is set for this kind of book. Set one in Settings.")

  defp hold_sentence("download_roots_not_configured"),
    do:
      gettext(
        "No download folders are set, so Cinder can't read the download. Set them in Settings."
      )

  defp hold_sentence("traversal_limit"),
    do: gettext("The download's folders nest too deep or hold too many files for Cinder to read.")

  defp hold_sentence(code) when code in @import_stage_codes,
    do:
      gettext(
        "The file at this book's library path changed, or another import was using that path, while Cinder was importing it."
      )

  defp hold_sentence(code) when code in @unexpected_destination_types,
    do:
      gettext("Something other than a file, such as a folder, sits at this book's library path.")

  defp hold_sentence("enoent"),
    do:
      gettext(
        "A file or folder the import needs is missing, such as the download at the path the download client reported."
      )

  defp hold_sentence(code) when code in ["eacces", "eperm"],
    do:
      gettext(
        "Cinder isn't allowed to read or change a file or folder the import uses, in the download or in the library. Check their permissions."
      )

  defp hold_sentence("enospc"), do: gettext("A disk the import writes to is full.")
  defp hold_sentence("erofs"), do: gettext("A disk the import writes to is read-only.")

  defp hold_sentence("eio"),
    do: gettext("A disk reported a read or write error during the import.")

  defp hold_sentence(_reason), do: nil

  @doc """
  Locale-aware short date ("Jun 3" / fr "3 juin"). Both the format string and the
  month names go through gettext, so a translated locale controls word order too —
  `Calendar.strftime`'s built-in month names are English-only.
  """
  def format_date(date), do: localized_strftime(date, gettext("%b %-d"), "%b %-d")

  @doc ~S|Locale-aware date with year ("Jun 3, 2026" / fr "3 juin 2026").|
  def format_date_year(date), do: localized_strftime(date, gettext("%b %-d, %Y"), "%b %-d, %Y")

  @doc ~S|A file size for display ("8.4 GB" / "720 MB"). `nil`/non-positive → `nil` (caller hides the label). ponytail: GB/MB only, one decimal — plenty for a household file-size chip.|
  def humanize_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  def humanize_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  def humanize_bytes(bytes) when is_integer(bytes) and bytes > 0, do: "#{bytes} B"
  def humanize_bytes(_), do: nil

  @doc """
  A localized "time ago" fragment for a past timestamp ("just now" / "3 minutes ago" /
  "2 days ago"). Accepts a `NaiveDateTime` (Ecto `timestamps()` are UTC-naive) or a `DateTime`;
  `now` is injectable for deterministic tests. Coarse minute/hour/day buckets — plenty for a
  "requested N ago" line at household scale. `ngettext` gives each locale its own plural rule,
  and a future timestamp (clock skew) clamps to "just now" rather than reading "-1 minutes ago".
  """
  def relative_time(datetime, now \\ DateTime.utc_now())

  def relative_time(%NaiveDateTime{} = naive, now),
    do: naive |> DateTime.from_naive!("Etc/UTC") |> relative_time(now)

  def relative_time(%DateTime{} = datetime, now) do
    seconds = max(DateTime.diff(now, datetime, :second), 0)

    cond do
      seconds < 60 ->
        gettext("just now")

      seconds < 3_600 ->
        minutes = div(seconds, 60)
        ngettext("%{count} minute ago", "%{count} minutes ago", minutes)

      seconds < 86_400 ->
        hours = div(seconds, 3_600)
        ngettext("%{count} hour ago", "%{count} hours ago", hours)

      true ->
        days = div(seconds, 86_400)
        ngettext("%{count} day ago", "%{count} days ago", days)
    end
  end

  @doc """
  An instant as the household's clock shows it: `datetime` (a `DateTime` in any zone) shifted to
  `Cinder.Settings.household_timezone/0` and written as hours and minutes ("14:35"). When that
  instant falls on another day than `now` in the same zone, the date comes first, from
  `format_date/1` ("Jun 5, 14:35" / fr "5 juin à 14:35"); the date carries no year. `now`
  defaults to the current time and is injectable for tests, like `relative_time/2`'s. The zone is
  UTC when the setting names none that `DateTime.shift_zone/2` can use: `household_timezone/0`
  returns only such a zone.
  """
  @spec format_household_time(DateTime.t(), DateTime.t()) :: String.t()
  def format_household_time(%DateTime{} = datetime, now \\ DateTime.utc_now()) do
    case household_time_parts(datetime, now) do
      {nil, time} -> time
      {date, time} -> gettext("%{date}, %{time}", date: date, time: time)
    end
  end

  @doc """
  The two parts `format_household_time/2` joins, for a sentence that needs its own words around
  a date: `{nil, "14:35"}` when the instant falls on `now`'s household day, else
  `{"Jun 5", "14:35"}`, the date from `format_date/1`.
  """
  @spec household_time_parts(DateTime.t(), DateTime.t()) :: {String.t() | nil, String.t()}
  def household_time_parts(%DateTime{} = datetime, now \\ DateTime.utc_now()) do
    zone = Settings.household_timezone()
    local = DateTime.shift_zone!(datetime, zone)
    time = Calendar.strftime(local, "%H:%M")

    if DateTime.to_date(local) == DateTime.to_date(DateTime.shift_zone!(now, zone)),
      do: {nil, time},
      else: {format_date(DateTime.to_date(local)), time}
  end

  @doc ~S|A one-decimal rating string ("8.4") for a TMDB vote average (an Ecto :float). Non-floats fall through to to_string/1 as a defensive fallback.|
  def rating(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 1)
  def rating(v), do: to_string(v)

  # The translated format is translator-controlled data executed as strftime syntax;
  # a bad .po directive must degrade to the English msgid format, not crash-loop
  # every view render for that locale. (The test suite pins known locales' catalogs,
  # but a runtime guard is what actually protects a live instance.)
  defp localized_strftime(date, format, fallback) do
    Calendar.strftime(date, format, abbreviated_month_names: &abbreviated_month_name/1)
  rescue
    _ -> Calendar.strftime(date, fallback, abbreviated_month_names: &abbreviated_month_name/1)
  end

  defp abbreviated_month_name(n) do
    Enum.at(
      [
        gettext("Jan"),
        gettext("Feb"),
        gettext("Mar"),
        gettext("Apr"),
        gettext("May"),
        gettext("Jun"),
        gettext("Jul"),
        gettext("Aug"),
        gettext("Sep"),
        gettext("Oct"),
        gettext("Nov"),
        gettext("Dec")
      ],
      n - 1
    )
  end

  @doc "Plain-English standard-TV residual hold reason."
  def grab_file_hold_reason(count) do
    ngettext(
      "%{count} unmatched video was kept in the download source for review.",
      "%{count} unmatched videos were kept in the download source for review.",
      count
    )
  end

  @doc """
  True when a settings-form payload is shaped the way a real submit is.

  `Cinder.Settings.save_form/1` reaches into the payload's **values** all over: `String.trim/1` in
  `invalid_band_values/1`, `invalid_anime_values/1` and `plan_config/3`, `String.split/2` in
  `invalid_import_roots/1`. Each raises on a non-binary, past the point where the `handle_event`
  clause has matched and so past the module's catch-all. Treat the list as illustrative, not
  exhaustive — the point is that no value reaching `save_form/1` may be anything but a string. The settings and setup forms are flat, submit-only and carry no
  multi-value input, so every legitimate value is a string.

  Note this says nothing about *which* keys are present: an all-binary payload that merely omits a
  toggle still reads as unchecked to `plan/1`. This is only about not crashing.
  """
  def settings_params?(params) when is_map(params),
    do: Enum.all?(params, fn {_key, value} -> is_binary(value) end)

  def settings_params?(_params), do: false

  @doc "Confirmation caveat for discarding every unresolved file of one download."
  def discard_all_caveat(count) do
    ngettext(
      "Discard %{count} unmatched video? It is not kept and cannot be recovered here.",
      "Discard all %{count} unmatched videos? They are not kept and cannot be recovered here.",
      count
    )
  end
end
