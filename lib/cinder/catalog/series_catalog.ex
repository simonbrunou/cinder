defmodule Cinder.Catalog.SeriesCatalog do
  @moduledoc """
  Series rows: TMDB-backed creation (`add_series/2`, find-or-create for a requested season),
  the season/episode tree and its monitoring toggles, and season availability. Creation fetches
  and writes the series' TMDB identity (aliases, absolute and scene episode coordinates) through
  `Cinder.Catalog.SeriesIdentitySync`. What the TV sweep searches for is
  `Cinder.Catalog.EpisodeSearch`. Changes are announced through `Cinder.Catalog.Events`.
  """
  import Ecto.Query

  alias Cinder.Catalog.{
    Episode,
    Episodes,
    Events,
    Identity,
    MediaProfiles,
    Season,
    Series,
    SeriesIdentitySync
  }

  alias Cinder.{Repo, Settings}

  @doc "Returns the one series owning every supplied episode ID."
  def get_single_series_for_episode_ids(episode_ids) when is_list(episode_ids) do
    requested_ids = Enum.sort(episode_ids)

    rows =
      Repo.all(
        from e in Episode,
          join: season in Season,
          on: season.id == e.season_id,
          where: e.id in ^episode_ids,
          select: {e.id, season.series_id}
      )

    case {Enum.sort(Enum.map(rows, &elem(&1, 0))), Enum.uniq(Enum.map(rows, &elem(&1, 1)))} do
      {^requested_ids, [series_id]} -> {:ok, Repo.get!(Series, series_id)}
      _invalid -> {:error, :episode_series_mismatch}
    end
  end

  def get_single_series_for_episode_ids(_episode_ids), do: {:error, :episode_series_mismatch}

  @doc "Episodes with an imported file, season+series+scene-coordinates preloaded (subtitle-fetch candidates)."
  def list_episodes_with_file do
    Repo.all(
      from e in Episode,
        where: not is_nil(e.file_path) or fragment("json_array_length(?) > 0", e.part_file_paths),
        preload: [:episode_coordinates, season: :series]
    )
  end

  @doc """
  The same list narrowed to one series — what a standard-TV import matches its *unclaimed* videos
  against, to tell a season pack's already-held episodes from genuinely unknown extras (#251).
  Scoping to the series matters: `match_arm/2` compares season and episode numbers only, so an
  unscoped list would let one show's "S01E05" claim another's.
  """
  def list_episodes_with_file(series_id) do
    Repo.all(
      from e in Episode,
        join: s in assoc(e, :season),
        where: s.series_id == ^series_id and not is_nil(e.file_path),
        preload: [:episode_coordinates, season: :series]
    )
  end

  @doc """
  The episodes whose file, or one of whose parts, is the library file `path`, in season and episode
  order, preloaded as `list_episodes_with_file/0` does. A file can hold several episodes.
  """
  def list_episodes_at_path(path) do
    Repo.all(
      from e in Episode,
        join: season in assoc(e, :season),
        where:
          e.file_path == ^path or
            fragment(
              "(? != '[]' AND EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?))",
              e.part_file_paths,
              e.part_file_paths,
              ^path
            ),
        order_by: [season.season_number, e.episode_number],
        preload: [:episode_coordinates, season: :series]
    )
  end

  @doc "Episode IDs and titles in every season of a series, including episodes without files."
  def episode_titles(series_id) do
    Repo.all(
      from e in Episode,
        join: season in assoc(e, :season),
        where: season.series_id == ^series_id,
        select: map(e, [:id, :title, :localizations])
    )
  end

  @doc "Fetches a series by TMDB id, or `nil`."
  def get_series_by_tmdb_id(tmdb_id), do: Repo.get_by(Series, tmdb_id: tmdb_id)

  @doc "Lists series, newest first."
  def list_series, do: Repo.all(from s in Series, order_by: [desc: s.id])

  @doc "Number of series in the catalog."
  def count_series, do: Repo.aggregate(Series, :count)

  @doc """
  Bytes on disk per series (`%{series_id => bytes}`), for the `/library` size sort and readout.
  Series with nothing imported are absent from the map, not zero.

  Deduplicates by the complete primary-plus-parts path bundle. `Cinder.Library.stage_episodes/3`
  gives one multi-episode source **one** destination that every covered episode references, and
  `Grabs.finish_grab/3` writes the full imported size to each of those rows — so a bare
  `sum(imported_size)` double-counts a double-episode file. A part-only bundle left by a partial
  unlink still counts until its final path is removed.

  Two known inexactnesses, recorded rather than fixed:

    * `Cinder.Library.stage_anime_all/4` groups by `{source, season_number}` rather than by source
      alone, so one physical file spanning two seasons gets two destinations and is counted twice.
    * Episode rows written before the `imported_size` column existed carry a `file_path` with no
      size and are excluded, so an old series can read smaller than a new one. The predicate stays
      — without it the group-by emits NULL groups.
  """
  def series_library_sizes do
    per_file =
      from e in Episode,
        join: s in Season,
        on: s.id == e.season_id,
        where:
          not is_nil(e.imported_size) and
            (not is_nil(e.file_path) or fragment("json_array_length(?) > 0", e.part_file_paths)),
        group_by: [s.series_id, e.file_path, e.part_file_paths],
        select: %{series_id: s.series_id, bytes: max(e.imported_size)}

    from(f in subquery(per_file), group_by: f.series_id, select: {f.series_id, sum(f.bytes)})
    |> Repo.all()
    |> Map.new()
  end

  ## TV series (M4a) — admin-only direct add; movie loop untouched.
  #
  # No PubSub topic yet: nothing subscribes until the M4b series-detail LiveView.
  # The whole tree inserts in one Repo.insert (= one transaction = one writer, so
  # WAL + busy_timeout stays correct).

  @doc """
  Adds a TV series and its season/episode tree, fetched from TMDB, flagging episodes
  `monitored` per `monitor_strategy` (`:all` / `:future` / `:none`; default `:future`).

  Find-or-create by `tmdb_id`: an already-added series is returned as-is; re-sync is
  `Cinder.Catalog.MetadataRefresh.refresh_series/1` (the periodic Refresher). Returns
  `{:ok, series}` (associations unloaded — preload `[seasons: :episodes]` to read the tree),
  `{:error, :invalid_monitor_strategy}` for an unknown strategy, or `{:error, reason}` if a
  TMDB fetch fails.
  """
  def add_series(tmdb_id, opts \\ []) do
    strategy = Keyword.get(opts, :monitor_strategy, :future)

    # Validate at the boundary: the strategy drives monitored?/3 (a function-clause match)
    # *before* the Ecto.Enum changeset would catch it, so an unknown atom would otherwise
    # crash rather than return a clean error.
    preferred = Keyword.get(opts, :preferred_language, "original")
    media_profile = Keyword.get(opts, :media_profile, :auto)
    profile_id = Keyword.get(opts, :profile_id)
    before_write = Keyword.get(opts, :before_write, fn -> :ok end)

    if strategy in Series.monitor_strategies() and is_function(before_write, 0) do
      case get_series_by_tmdb_id(tmdb_id) do
        %Series{} = series ->
          {:ok, series}

        nil ->
          create_series(
            tmdb_id,
            strategy,
            preferred,
            media_profile,
            profile_id,
            before_write
          )
      end
    else
      {:error, :invalid_monitor_strategy}
    end
  end

  @doc """
  Request-approval entry for TV: find-or-create the series tree (from TMDB, nothing monitored
  on first create) and monitor **only** `season_number` (cascading to its episodes), leaving other
  seasons untouched. Sets `series.monitored: true`. Idempotent and additive across seasons.

  Fetches all provider data before opening its transaction, then broadcasts once after commit.
  Returns `{:ok, %Series{}}`, or `{:error, reason}` if the TMDB fetch fails or the season is absent.
  """
  def find_or_create_series_at_requested(
        tmdb_id,
        season_number,
        preferred \\ "original",
        media_profile \\ :auto
      )

  def find_or_create_series_at_requested(tmdb_id, season_number, preferred, media_profile)
      when media_profile in [:auto, :standard, :anime] do
    with {:ok, prepared} <- prepare_requested_series(tmdb_id, preferred, media_profile),
         {:ok, updated} <-
           persist_requested_series_in_transaction(
             prepared,
             season_number,
             preferred,
             media_profile
           ) do
      Events.series_updated(updated.id)
      {:ok, updated}
    end
  end

  def find_or_create_series_at_requested(_tmdb_id, _season_number, _preferred, _media_profile),
    do: {:error, :invalid_media_profile}

  @doc "Fetches every TMDB payload needed to persist a requested series, without writing."
  def prepare_requested_series(tmdb_id, preferred, media_profile)
      when media_profile in [:auto, :standard, :anime] do
    case get_series_by_tmdb_id(tmdb_id) do
      %Series{} -> {:ok, {:existing, tmdb_id}}
      nil -> prepare_series(tmdb_id, :none, preferred, media_profile)
    end
  end

  def prepare_requested_series(_tmdb_id, _preferred, _media_profile),
    do: {:error, :invalid_media_profile}

  # DB-only half of request approval: the caller owns the transaction and post-commit broadcast.
  @doc false
  def persist_requested_series(prepared, season_number, preferred, media_profile)
      when media_profile in [:auto, :standard, :anime] do
    with {:ok, series} <- ensure_prepared_series(prepared),
         {:ok, series} <- apply_requested_media(series, media_profile, preferred),
         %Season{} = season <- season_in(series, season_number),
         {:ok, _season} <- write_season_monitored(season, true),
         :ok <- arm_library_check(season),
         {:ok, updated} <- mark_series_monitored(series) do
      {:ok, updated}
    else
      nil -> {:error, :season_not_found}
      {:error, _} = error -> error
    end
  end

  def persist_requested_series(_prepared, _season_number, _preferred, _media_profile),
    do: {:error, :invalid_media_profile}

  defp persist_requested_series_in_transaction(prepared, season_number, preferred, media_profile) do
    Repo.transaction(fn ->
      case persist_requested_series(prepared, season_number, preferred, media_profile) do
        {:ok, series} -> series
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp ensure_prepared_series({:existing, tmdb_id}) do
    case get_series_by_tmdb_id(tmdb_id) do
      %Series{} = series -> {:ok, series}
      nil -> {:error, :stale_series}
    end
  end

  defp ensure_prepared_series({:new, tmdb_id, attrs, fetched}) do
    case get_series_by_tmdb_id(tmdb_id) do
      %Series{} = series ->
        {:ok, series}

      nil ->
        with {:ok, series} <- write_new_series(attrs, fetched) do
          {:ok, get_series_by_tmdb_id(tmdb_id) || series}
        end
    end
  end

  defp apply_requested_media(series, media_profile, preferred) do
    pre_request_profile = series.media_profile

    with {:ok, series} <- fill_requested_language(series, preferred, pre_request_profile) do
      confirm_requested_profile(series, media_profile)
    end
  end

  defp fill_requested_language(
         %Series{preferred_language: "original"} = series,
         preferred,
         pre_request_profile
       )
       when preferred not in [nil, "original"] and pre_request_profile != :anime,
       do: MediaProfiles.set_series_language_in_transaction(series, preferred)

  defp fill_requested_language(series, _preferred, _pre_request_profile), do: {:ok, series}

  defp confirm_requested_profile(%Series{media_profile: :auto} = series, profile)
       when profile in [:standard, :anime],
       do: series |> Series.profile_changeset(%{media_profile: profile}) |> Repo.update()

  defp confirm_requested_profile(series, _profile), do: {:ok, series}

  defp season_in(series, season_number) do
    Repo.get_by(Season, series_id: series.id, season_number: season_number)
  end

  defp mark_series_monitored(series) do
    series |> Ecto.Changeset.change(monitored: true) |> Repo.update()
  end

  defp create_series(tmdb_id, strategy, preferred, media_profile, profile_id, before_write) do
    with {:ok, {:new, ^tmdb_id, attrs, fetched}} <-
           prepare_series(tmdb_id, strategy, preferred, media_profile, profile_id) do
      insert_series(tmdb_id, attrs, fetched, before_write)
    end
  end

  defp prepare_series(tmdb_id, strategy, preferred, media_profile, profile_id \\ nil) do
    with {:ok, info} <- tmdb().get_series(tmdb_id),
         # A brand-new series has no scene_numbering_group_id yet (create_changeset doesn't
         # cast it), so there's no scene group to pre-fetch here.
         {:ok, fetched} <- SeriesIdentitySync.fetch(tmdb_id, info.seasons, nil) do
      attrs =
        info
        |> series_attrs(fetched.seasons, strategy, preferred, media_profile)
        |> Map.put(:profile_id, profile_id)

      {:ok, {:new, tmdb_id, attrs, fetched}}
    end
  end

  defp insert_series(tmdb_id, attrs, fetched, before_write) do
    result =
      Repo.transaction(
        fn ->
          with :ok <- before_write.(),
               {:ok, series} <- write_new_series(attrs, fetched) do
            series
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, series} ->
        # Return the re-read row (not the cast_assoc result) so every add path —
        # found-existing, freshly-inserted, race-loss — returns a series with its
        # associations unloaded. Callers preload [seasons: :episodes] to read the tree.
        # Fall back to the inserted struct if the re-read somehow misses, so the
        # contract stays {:ok, %Series{}} and never {:ok, nil}.
        {:ok, get_series_by_tmdb_id(tmdb_id) || series}

      {:error, reason} ->
        # A unique_constraint(:tmdb_id) race rolls the whole tree back (no partial
        # rows), so the winner now exists — return it. Any other changeset error
        # finds no winner and propagates unchanged.
        case get_series_by_tmdb_id(tmdb_id) do
          %Series{} = series -> {:ok, series}
          nil -> {:error, reason}
        end
    end
  end

  defp write_new_series(attrs, fetched) do
    with {:ok, series} <- attrs |> Series.create_changeset() |> Repo.insert(),
         :ok <- SeriesIdentitySync.sync(series, fetched) do
      {:ok, series}
    end
  end

  defp series_attrs(info, seasons, strategy, preferred, media_profile) do
    today = Settings.household_date()

    %{
      tmdb_id: info.tmdb_id,
      tvdb_id: info.tvdb_id,
      title: info.title,
      year: info.year,
      poster_path: info.poster_path,
      original_language: info[:original_language],
      preferred_language: preferred,
      overview: Map.get(info, :overview),
      localizations: Map.get(info, :localizations, %{}),
      genres: Map.get(info, :genres),
      vote_average: Map.get(info, :vote_average),
      first_air_date: Map.get(info, :first_air_date),
      media_profile: media_profile,
      monitored: strategy != :none,
      monitor_strategy: strategy,
      seasons:
        for season <- seasons do
          %{
            season_number: season.season_number,
            monitored: strategy != :none,
            episodes:
              for ep <- season.episodes do
                provider_episode_attrs(ep, season.season_number, strategy, today)
              end
          }
        end
    }
  end

  defp provider_episode_attrs(ep, season_number, strategy, today) do
    {classification, label} = Identity.classify_tmdb_episode(season_number, ep.title)

    ep
    |> Map.put(:classification, classification)
    |> Map.put(:classification_source, "tmdb")
    |> Map.put(:classification_label, label)
    |> Map.put(
      :monitored,
      classification == :regular and monitored?(strategy, ep.air_date, today)
    )
  end

  # Strategy applies to regular episodes. Provider-classified specials start unmonitored and
  # require an explicit operator toggle. `:future` treats undated/TBA regular episodes as
  # monitored and counts "today" as eligible.
  defp monitored?(:all, _air_date, _today), do: true
  defp monitored?(:none, _air_date, _today), do: false
  defp monitored?(:future, nil, _today), do: true
  defp monitored?(:future, air_date, today), do: Date.compare(air_date, today) != :lt

  @doc """
  Loads a series with its seasons (ordered by `season_number`) and each season's episodes
  (ordered by `episode_number`), or `nil` for a missing id.
  """
  def get_series_with_tree(id) do
    case Repo.get(Series, id) do
      nil ->
        nil

      series ->
        seasons_q = from(s in Season, order_by: s.season_number)

        memberships_q =
          from(m in Cinder.Catalog.EpisodeCoordinateMembership,
            order_by: m.position,
            preload: [:episode_coordinate]
          )

        eps_q =
          from(e in Episode,
            order_by: e.episode_number,
            preload: [coordinate_memberships: ^memberships_q]
          )

        Repo.preload(series, seasons: {seasons_q, [episodes: eps_q]})
    end
  end

  @doc """
  Sets one episode's `monitored` flag and broadcasts `{:series_updated, series_id}`. Monitoring
  it sets its series' `monitored` flag too, in the same transaction. Unmonitoring it clears that
  flag under "None" once nothing in the series is monitored (`unmark_unmonitored_series/1`), and
  unmonitoring the series' last monitored episode lifts its anime hold
  (`lift_unmonitored_anime_hold/1`).
  """
  def set_episode_monitored(%Episode{} = episode, monitored?) do
    result =
      Repo.transaction(fn ->
        case episode |> Ecto.Changeset.change(monitored: monitored?) |> Repo.update() do
          {:ok, updated} ->
            series_id = Episodes.series_id(updated)
            monitor_series(series_id, monitored?)
            {updated, series_id}

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    with {:ok, {episode, series_id}} <- result do
      Events.series_updated(series_id)
      unless monitored?, do: lift_unmonitored_anime_hold(series_id)
      {:ok, episode}
    end
  end

  # The series header and the library read `series.monitored`; the TV sweep reads each episode's
  # flag. Monitoring an episode or a season of a series set to "None" puts its aired episodes back
  # in the sweep's wanted set, so the series reads monitored too, as a request approval marks it
  # (`mark_series_monitored/1`).
  # Unmonitoring clears the flag only under `:none`, once no season and no episode of the series is
  # monitored: a monitored season still monitors the regular episodes TMDB adds to it, and under
  # `:all` or `:future` the series still monitors the seasons TMDB adds later. Direct writes, so a
  # stale caller struct cannot skip them.
  defp monitor_series(nil, _monitored?), do: :ok

  defp monitor_series(series_id, true = _monitored?) do
    Repo.update_all(from(s in Series, where: s.id == ^series_id and not s.monitored),
      set: [monitored: true, updated_at: DateTime.utc_now(:second)]
    )

    :ok
  end

  defp monitor_series(series_id, false = _monitored?), do: unmark_unmonitored_series(series_id)

  @doc """
  Clears `series.monitored` on a series set to "None" once no season and no episode of it is
  monitored, so its header and library badge stop reading "Monitored". Call it inside the
  transaction of a write that unmonitors episodes or seasons. A series under "All episodes" or
  "Future episodes" keeps its flag. Returns `:ok`.
  """
  def unmark_unmonitored_series(nil), do: :ok

  def unmark_unmonitored_series(series_id) do
    monitored_season =
      from season in Season,
        where: season.series_id == ^series_id and season.monitored,
        select: 1

    monitored_episode =
      from e in Episode,
        join: season in Season,
        on: season.id == e.season_id,
        where: season.series_id == ^series_id and e.monitored,
        select: 1

    Repo.update_all(
      from(s in Series,
        where:
          s.id == ^series_id and s.monitored and s.monitor_strategy == :none and
            not exists(subquery(monitored_season)) and not exists(subquery(monitored_episode))
      ),
      set: [monitored: false, updated_at: DateTime.utc_now(:second)]
    )

    :ok
  end

  @doc """
  Lifts a series' anime hold once it monitors no episode, as the `:none` strategy does: no sweep
  visits such a series to decide the hold again. Call after the commit of a write that unmonitors
  episodes, since the lift announces itself. Returns `:ok`.
  """
  def lift_unmonitored_anime_hold(series_id) do
    held =
      Repo.one(from s in Series, where: s.id == ^series_id and not is_nil(s.anime_hold_reason))

    monitors_any? =
      Repo.exists?(
        from e in Episode,
          join: s in Season,
          on: e.season_id == s.id,
          where: s.series_id == ^series_id and e.monitored == true
      )

    if held && not monitors_any?, do: MediaProfiles.set_anime_hold(held, nil)
    :ok
  end

  @doc """
  Sets a season's `monitored` flag and cascades it to every episode in one transaction, then
  broadcasts `{:series_updated, series_id}`. Monitoring it sets its series' `monitored` flag too,
  in the same transaction. Unmonitoring it clears that flag under "None" once nothing in the
  series is monitored (`unmark_unmonitored_series/1`), and unmonitoring the series' last monitored
  episode lifts its anime hold (`lift_unmonitored_anime_hold/1`).
  """
  def set_season_monitored(%Season{} = season, monitored?) do
    result =
      Repo.transaction(fn ->
        case write_season_monitored(season, monitored?) do
          {:ok, updated} ->
            monitor_series(updated.series_id, monitored?)
            updated

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    with {:ok, season} <- result do
      Events.series_updated(season.series_id)
      unless monitored?, do: lift_unmonitored_anime_hold(season.series_id)
      {:ok, season}
    end
  end

  # A request approval arms the season's library check (#720): the TV sweep first adopts the
  # season's files already under the TV roots (`Cinder.Library.SeasonAdoption`), so it does not
  # download them again. A direct write, like the monitor flags: the approval's struct may be
  # stale, and `Ecto.Changeset.change/2` would skip a value equal to it.
  defp arm_library_check(%Season{id: id}) do
    Repo.update_all(from(s in Season, where: s.id == ^id),
      set: [library_check_armed_at: DateTime.utc_now(:second)]
    )

    :ok
  end

  @doc """
  Clears the library check `season` was armed with (#720). A compare-and-swap on the arming time
  the caller read, so an approval that armed the season again meanwhile keeps its own check.
  Returns `:ok` either way.
  """
  def clear_library_check(%Season{library_check_armed_at: nil}), do: :ok

  def clear_library_check(%Season{id: id, library_check_armed_at: armed_at}) do
    Repo.update_all(
      from(s in Season, where: s.id == ^id and s.library_check_armed_at == ^armed_at),
      set: [library_check_armed_at: nil]
    )

    :ok
  end

  defp write_season_monitored(season, monitored?) do
    with {:ok, updated} <-
           season |> Ecto.Changeset.change(monitored: monitored?) |> Repo.update() do
      Repo.update_all(from(e in Episode, where: e.season_id == ^season.id),
        set: [monitored: monitored?, updated_at: DateTime.utc_now(:second)]
      )

      {:ok, updated}
    end
  end

  @doc """
  Re-applies a whole `monitor_strategy` (`:all` / `:future` / `:none`) across an already-added
  series' season/episode tree, using the same `monitored?/3` rule `add_series` uses at create
  time — so a title can be adopted with `:none` (catalogue + link on-disk files, grab nothing)
  and later handed to Cinder with `:future`.

  Updates the series, every season, and every episode in one transaction, then broadcasts
  `{:series_updated, id}`. This is a **full reset** to the create-time rule (like a fresh
  `add_series/2` with this strategy), not a merge: specials (non-`:regular` episodes) are set
  unmonitored regardless of strategy, and any manual per-episode toggle is overwritten. That reset
  is what makes `:none` actually stop the series — the leaf `episode.monitored` flag is what the TV
  sweep reads (season/series `monitored` doesn't gate it). Returns `{:ok, series}`,
  `{:error, :invalid_monitor_strategy}` for an unknown strategy, or `{:error, changeset}` on a
  write failure.
  """
  def set_series_monitor_strategy(%Series{} = series, strategy) do
    if strategy in Series.monitor_strategies() do
      reapply_monitor_strategy(series, strategy)
    else
      {:error, :invalid_monitor_strategy}
    end
  end

  # `:none` also lifts an anime hold: no sweep visits a series monitoring nothing to re-evaluate it,
  # so it would otherwise need attention forever. Forced, so a caller's struct read before the
  # sweep set the hold still clears it. Another strategy can monitor nothing too (`:future` on an
  # ended series), so the lift check runs after its commit.
  defp reapply_monitor_strategy(series, strategy) do
    tree_monitored = strategy != :none

    changeset =
      Ecto.Changeset.change(series, monitored: tree_monitored, monitor_strategy: strategy)

    changeset =
      if tree_monitored,
        do: changeset,
        else: Ecto.Changeset.force_change(changeset, :anime_hold_reason, nil)

    result =
      Repo.transaction(fn ->
        case Repo.update(changeset) do
          {:ok, series} ->
            reapply_tree_monitoring(series, strategy, tree_monitored)
            series

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    with {:ok, series} <- result do
      Events.series_updated(series.id)
      if tree_monitored, do: lift_unmonitored_anime_hold(series.id)
      {:ok, series}
    end
  end

  defp reapply_tree_monitoring(series, strategy, tree_monitored) do
    today = Settings.household_date()
    season_ids = Repo.all(from(s in Season, where: s.series_id == ^series.id, select: s.id))

    Repo.update_all(from(s in Season, where: s.id in ^season_ids),
      set: [monitored: tree_monitored, updated_at: DateTime.utc_now(:second)]
    )

    # Episode monitored depends on per-row classification + air_date, so partition the ids by the
    # shared monitored?/3 rule and bulk-write each group (≤2 update_alls) rather than re-encoding
    # that rule in SQL — one source of truth with create_series.
    from(e in Episode,
      where: e.season_id in ^season_ids,
      select: {e.id, e.classification, e.air_date}
    )
    |> Repo.all()
    |> Enum.group_by(
      fn {_id, classification, air_date} ->
        classification == :regular and monitored?(strategy, air_date, today)
      end,
      fn {id, _classification, _air_date} -> id end
    )
    |> Enum.each(fn {monitored?, ids} ->
      Repo.update_all(from(e in Episode, where: e.id in ^ids),
        set: [monitored: monitored?, updated_at: DateTime.utc_now(:second)]
      )
    end)
  end

  @doc """
  `{series tmdb_id, season_number}` pairs whose content has fully landed: at least one
  episode file, and no aired episode still missing one — monitored or not, because a
  `:future`-strategy season with only its newest episode imported must NOT read Available
  (that would hide the Request affordance for a season that's 90% absent). Drives the
  requester-facing season badges — availability outranks a stale request status
  (mirroring the movie `title_state` precedence), otherwise a fully imported season
  reads "Approved"/"Denied" forever. Pass a `tmdb_id`, or a list of them, to scope the read.
  """
  def available_season_keys(tmdb_id \\ nil) do
    Settings.household_date()
    |> available_seasons_query()
    |> scope_to_series(tmdb_id)
    |> select([_e, s, sr], {sr.tmdb_id, s.season_number})
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  The seasons that hold an aired one of `episode_ids` and are available now, by
  `available_season_keys/1`'s rule, as `%{tmdb_id:, title:, season_number:, poster_path:}` maps.
  "Aired" and "available" read one household date. `Cinder.Catalog.Grabs` announces these
  seasons after an import commits `episode_ids`. It reports each season as it stands now, not
  whether these episodes are what made it available. Runs no query for `[]`.
  """
  def available_seasons_among([]), do: []

  def available_seasons_among(episode_ids) when is_list(episode_ids) do
    today = Settings.household_date()

    aired_season_ids =
      from e in Episode,
        where: e.id in ^episode_ids and not is_nil(e.air_date) and e.air_date <= ^today,
        select: e.season_id,
        distinct: true

    from([_episode, season, series] in available_seasons_query(today),
      where: season.id in subquery(aired_season_ids),
      select: %{
        tmdb_id: series.tmdb_id,
        title: series.title,
        season_number: season.season_number,
        poster_path: series.poster_path
      }
    )
    |> Repo.all()
  end

  defp available_seasons_query(today) do
    from e in Episode,
      join: s in assoc(e, :season),
      join: sr in assoc(s, :series),
      where: s.season_number > 0,
      group_by: [s.id, s.season_number, sr.id, sr.tmdb_id, sr.title, sr.poster_path],
      having:
        filter(count(e.id), not is_nil(e.file_path)) > 0 and
          filter(
            count(e.id),
            is_nil(e.file_path) and not is_nil(e.air_date) and e.air_date <= ^today
          ) == 0
  end

  @doc """
  Per-season progress keyed by `{series tmdb_id, season_number}`: how many episodes have a file
  (`available`), the season's total episode count, and whether any episode is mid-download (an
  active `grab_id`). Drives the requester-facing "X of Y episodes" indicator on `/my-requests`
  while a season is still filling in — the partial-progress complement to the terminal
  `available_season_keys/0`, which only reports fully-landed seasons. Season 0 (specials) is
  excluded, matching `available_season_keys/1`. Pass a `tmdb_id`, or a list of them, to scope
  the read.
  """
  def season_progress_keys(tmdb_id \\ nil) do
    query =
      from(e in Episode,
        join: s in assoc(e, :season),
        join: sr in assoc(s, :series),
        where: s.season_number > 0
      )
      |> scope_to_series(tmdb_id)

    from([e, s, sr] in query,
      group_by: [sr.tmdb_id, s.season_number],
      select: {
        sr.tmdb_id,
        s.season_number,
        count(e.id),
        filter(count(e.id), not is_nil(e.file_path)),
        filter(count(e.id), not is_nil(e.grab_id))
      }
    )
    |> Repo.all()
    |> Map.new(fn {tmdb_id, season_number, total, available, downloading} ->
      {{tmdb_id, season_number},
       %{total: total, available: available, downloading: downloading > 0}}
    end)
  end

  # `nil` reads every series. A list lets `Cinder.Requests.Target` batch one read across the
  # series a page's requests name.
  defp scope_to_series(query, nil), do: query

  defp scope_to_series(query, tmdb_ids) when is_list(tmdb_ids),
    do: where(query, [_e, _s, sr], sr.tmdb_id in ^tmdb_ids)

  defp scope_to_series(query, tmdb_id), do: where(query, [_e, _s, sr], sr.tmdb_id == ^tmdb_id)

  @doc "Count of all episodes in one season of `series_id`."
  def count_episodes(series_id, season_number) do
    Repo.aggregate(
      from(e in Episode,
        join: s in assoc(e, :season),
        where: s.series_id == ^series_id and s.season_number == ^season_number
      ),
      :count
    )
  end

  # Resolve the impl at runtime — see `Cinder.Catalog.Discovery`'s copy for why not compile_env!.
  defp tmdb, do: Application.fetch_env!(:cinder, :tmdb)
end
