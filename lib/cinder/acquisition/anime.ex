defmodule Cinder.Acquisition.Anime do
  @moduledoc "Bounded anime-aware query planning and release aggregation."

  alias Cinder.Acquisition

  alias Cinder.Acquisition.{
    AnimeParser,
    AnimeParseReuse,
    AnimePreferences,
    Release,
    ReleaseJudge,
    Scorer
  }

  alias Cinder.Acquisition.IndexerSource.Report
  alias Cinder.Catalog.{AnimeResolver, Episode, EpisodeNumbering, TitleAlias}
  alias Cinder.Download.Intent

  @anime_category 5070
  @max_aliases 7
  @max_seasons 4
  @max_queries 24
  @queryable_schemes ~w(standard absolute scene)
  @max_title_codepoints 200
  @max_coordinate_codepoints 32

  @precedence_rank %{manual: 0, curated: 1, inferred: 2}
  @kind_rank %{scene: 0, licensed: 1, romaji: 2, native: 3, alternative: 4}

  @doc """
  Runs the anime movie queries through `indexer` and returns `{:ok, releases, incomplete?}`,
  `incomplete?` true when the search is incomplete (`Report.incomplete?/1`), or the error
  `Report.combine/1` picks when no query answered.
  """
  def search_movie(indexer, imdb_id, context, _opts),
    do: indexer |> movie_search(imdb_id, with_titles(context)) |> with_incomplete_flag()

  @doc """
  Runs the anime episode queries for `wanted_ids` through `indexer`, in `search_movie/4`'s
  shape.
  """
  def search_episodes(indexer, context, wanted_ids, _opts),
    do: indexer |> episode_search(with_titles(context), wanted_ids) |> with_incomplete_flag()

  defp with_incomplete_flag({:ok, releases, report}),
    do: {:ok, releases, Report.incomplete?(report)}

  defp with_incomplete_flag({:error, _reason} = error), do: error

  defp movie_search(indexer, imdb_id, context) do
    free_text_queries =
      Enum.map(search_titles(context), fn title ->
        query = "#{title} #{context.year}"

        {:free_text, fn -> indexer.search_movie_query(query, categories: [@anime_category]) end}
      end)

    # No IMDb id (issue #195): the free-text queries carry the search alone, and every result then
    # faces the free-text guard (title plus exact year).
    id_queries =
      if imdb_id, do: [{:id_scoped, fn -> indexer.search(imdb_id) end}], else: []

    run_queries(id_queries ++ free_text_queries, context)
  end

  defp episode_search(_indexer, _context, []), do: {:ok, [], Report.new()}

  defp episode_search(indexer, context, wanted_ids) do
    context
    |> episode_queries(indexer, wanted_ids)
    |> Enum.take(@max_queries)
    |> run_queries(context)
  end

  @doc """
  Runs the anime movie queries (`search_movie/4`) and judges every result
  (`Cinder.Acquisition.ReleaseJudge`, guard `{:anime_movie, context}`). The sweep picks from it
  (`Cinder.Acquisition.best_anime_movie/3`) and the manual-search panel lists it.

  Returns `{:ok, judged, incomplete?}`, the judged record carrying the queries' merged report
  and `incomplete?` its `Report.incomplete?/1`, or the error `Report.combine/1` picks when no
  query answered.
  """
  def judge_movie(indexer, imdb_id, context, opts) do
    context = with_titles(context)

    with {:ok, releases, report} <- movie_search(indexer, imdb_id, context),
         do: judged(releases, {:anime_movie, context}, opts, report)
  end

  defp judged(releases, guard, opts, report) do
    judged = %{ReleaseJudge.judge(releases, guard, opts) | report: report}
    {:ok, judged, Report.incomplete?(report)}
  end

  @doc """
  Runs the anime episode queries (`search_episodes/4`) and judges every result
  (`Cinder.Acquisition.ReleaseJudge`, guard `{:anime_episodes, context, wanted_ids}`). The sweep
  picks from it (`best_episodes/4`) and the manual-search panel lists it.

  Returns `judge_movie/4`'s shape.
  """
  def judge_episodes(indexer, context, wanted_ids, opts) do
    context = with_titles(context)

    with {:ok, releases, report} <- episode_search(indexer, context, wanted_ids),
         do: judged(releases, {:anime_episodes, context, wanted_ids}, opts, report)
  end

  @doc """
  The releases the anime sweep grabs for `wanted_ids`: `judge_episodes/4`'s pick
  (`Cinder.Acquisition.ReleaseJudge.pick/1`). When the search is incomplete
  (`Cinder.Acquisition.IndexerSource.Report.incomplete?/1`) and the pick doesn't cover
  `opts[:required_episode_ids]` (default `wanted_ids`), `{:error, :incomplete_search}`: the
  release it needed may be behind the failure.
  """
  def best_episodes(indexer, context, wanted_ids, opts \\ []),
    do: best_episodes(indexer, context, wanted_ids, opts, fn _release -> true end)

  @doc """
  The releases the anime upgrade sweep (`Cinder.Catalog.UpgradeHunter`) grabs for `wanted_ids`:
  `best_episodes/4`, with one upgrade-only step between the judge and its pick. Of the releases
  the judge keeps, only those `upgrade?` accepts reach the stable-id cover and its preferred-group
  wait (`cover_episodes/3`), so a release that improves no episode can't take an episode from one
  that does.
  """
  def best_episode_upgrades(indexer, context, wanted_ids, upgrade?, opts \\ [])
      when is_function(upgrade?, 1),
      do: best_episodes(indexer, context, wanted_ids, opts, upgrade?)

  defp best_episodes(indexer, context, wanted_ids, opts, keep?) do
    with {:ok, judged, incomplete?} <- judge_episodes(indexer, context, wanted_ids, opts) do
      result = ReleaseJudge.pick(%{judged | kept: Enum.filter(judged.kept, keep?)})
      required_ids = Keyword.get(opts, :required_episode_ids, wanted_ids)

      if incomplete? and not complete_result?(result, required_ids),
        do: {:error, :incomplete_search},
        else: result
    end
  end

  @doc """
  The stable-ID cover the anime sweep runs over the release judge's `kept`: the releases
  `episode_verdict/2` accepts cover
  `wanted_ids` (`Cinder.Acquisition.Scorer.select_for_ids/3`), each assignment frozen with its
  mapping snapshot and the policy it was taken under. Under preferred groups, wanted ids only a
  release still in its group wait could cover are waited for (`waiting`) rather than covered by
  another group's release.

  Returns `{:ok, %{assignments: assignments, waiting: waiting}}`,
  `{:waiting_for_preferred_group, waiting}` or `:no_match`.
  """
  def cover_episodes(kept, wanted_ids, opts) do
    entries = Enum.flat_map(kept, &timed_entry(&1, episode_status(&1, opts)))

    if waits_for_preferred_group?(opts),
      do: select_with_waiting(entries, wanted_ids, opts),
      else:
        select_immediately(
          for(%{status: :eligible} = entry <- entries, do: entry.release),
          wanted_ids,
          opts
        )
  end

  @doc """
  Why the sweep would skip one anime episode release the release judge kept (its stable ids all
  wanted): the anime policy (`Cinder.Acquisition.AnimePreferences.verdict/2`), then the
  household's quality rules for the release alone, banded by its stable ids as the cover bands it
  (`Cinder.Acquisition.Scorer.verdict_for_ids/2`), then the group wait. `cover_episodes/3` covers
  only with releases this calls `:ok`, or waits for one it calls `:awaiting_preferred_group`.
  """
  def episode_verdict(release, opts), do: status_verdict(episode_status(release, opts))

  defp episode_status(release, opts) do
    policy = Keyword.get(opts, :anime_policy)

    with :ok <- policy_verdict(release, policy),
         :ok <- Scorer.verdict_for_ids(release, opts),
         do: group_wait(release, policy, opts)
  end

  @doc """
  The anime movie the sweep takes from `releases` (the release judge's `kept`): the best-ranked
  one `movie_verdict/2` accepts, frozen with the policy it was taken under. With none, the
  earliest end of a group wait (`{:waiting_for_preferred_group, %{retry_at: retry_at}}`), or
  `:no_match`.
  """
  def select_movie(releases, opts \\ []) do
    statuses = releases |> movie_candidates() |> Enum.map(&{&1, movie_status(&1, opts)})
    eligible = for {release, :eligible} <- statuses, do: release

    case Scorer.select(eligible, opts) do
      {:ok, release} -> {:ok, mark_policy(release, opts)}
      :no_match -> movie_waiting_result(for {_release, {:delayed, at}} <- statuses, do: at)
    end
  end

  @doc """
  Why the sweep would skip one anime movie release, the release judge's verdict on a row it kept:
  the anime policy (`Cinder.Acquisition.AnimePreferences.verdict/2`), then the household's quality
  rules (`Cinder.Acquisition.Scorer.verdict/2`), then the group wait. `select_movie/2` takes only
  a release this calls `:ok`.
  """
  def movie_verdict(release, opts), do: status_verdict(movie_status(release, opts))

  defp status_verdict(:eligible), do: :ok
  defp status_verdict({:delayed, _retry_at}), do: {:rejected, :awaiting_preferred_group}
  defp status_verdict(:undated), do: {:rejected, :publication_time_required}
  defp status_verdict({:rejected, _reason} = rejected), do: rejected

  defp movie_status(release, opts) do
    policy = Keyword.get(opts, :anime_policy)

    with :ok <- policy_verdict(release, policy),
         :ok <- Scorer.verdict(release, opts),
         do: group_wait(release, policy, opts)
  end

  defp policy_verdict(_release, nil), do: :ok
  defp policy_verdict(release, policy), do: AnimePreferences.verdict(release, policy)

  defp group_wait(_release, nil, _opts), do: :eligible

  defp group_wait(release, policy, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    AnimePreferences.group_wait(release, policy, now)
  end

  @doc "Reads each movie release's group from its name when the indexer gave none."
  def movie_candidates(releases), do: Enum.map(releases, &fill_movie_group/1)

  @doc """
  Parses each release (coordinates, role, group) and, when it resolves to wanted stable episode
  ids, freezes its mapping snapshot. A release that resolves to nothing, to an id outside
  `wanted_ids`, or to a mapping whose snapshot can't be frozen keeps `resolved_episode_ids` and
  `mapping_snapshot` nil.

  The release judge reads every anime episode release through this, for the sweep and the
  manual-search panel alike, and a manual grab re-checks its release through it.
  """
  def episode_candidates(releases, context, wanted_ids) do
    titles = titles(context)
    season_one = season_one_episodes(context)

    Enum.map(releases, fn release ->
      parsed = parse_anime_release(release, context, titles, season_one)

      case resolve_release(parsed, context, wanted_ids, titles) do
        [resolved] -> freeze_mapping(parsed, resolved, context, titles)
        [] -> parsed
      end
    end)
  end

  # The episode numbers of the context's season 1, sorted, each once.
  defp season_one_episodes(context) do
    numbers =
      for %{season_number: 1, episode_number: number} <- Map.get(context, :episodes, []),
          is_integer(number),
          uniq: true,
          do: number

    Enum.sort(numbers)
  end

  defp freeze_mapping(parsed, resolved, context, titles) do
    snapshot = mapping_snapshot(resolved, resolved.resolved_episode_ids, context, titles)

    if is_map(snapshot) and
         Intent.valid_mapping_snapshot?(snapshot, :episode, resolved.resolved_episode_ids),
       do: %{resolved | mapping_snapshot: snapshot},
       else: parsed
  end

  def build_mapping_snapshot(%Release{} = release, reserved_ids, context),
    do: mapping_snapshot(release, reserved_ids, context, titles(context))

  defp mapping_snapshot(release, reserved_ids, context, titles) do
    case titles.parser_titles do
      [] ->
        nil

      parser_titles ->
        do_build_mapping_snapshot(release, reserved_ids, context, parser_titles, titles)
    end
  end

  defp do_build_mapping_snapshot(
         release,
         reserved_ids,
         context,
         [parser_title | parser_aliases],
         titles
       ) do
    reserved = MapSet.new(reserved_ids)

    mappings =
      context.mappings
      |> Enum.filter(fn mapping ->
        not MapSet.disjoint?(MapSet.new(mapping.episode_ids), reserved) and
          snapshot_mapping_safe?(mapping, titles)
      end)
      |> Enum.map(&snapshot_mapping(&1, titles))

    parser_context =
      %{
        "title" => parser_title,
        "aliases" => parser_aliases,
        "blocked_titles" => titles.blocked_titles,
        "allow_unscoped_standard" => allow_unscoped_standard?(release, context),
        "year" => context.year
      }
      |> put_scene_titles(parser_scene_titles(context, reserved_ids, titles), titles)

    %{
      "version" => 3,
      "parser_context" => parser_context,
      "reserved_episode_ids" => reserved_ids,
      "release" => %{
        "title" => release.title,
        "coordinates" => Enum.map(release.coordinates || [], &snapshot_coordinate(&1, titles)),
        "group" => release.group,
        "category_ids" => release.category_ids || [],
        "indexer_id" => release.indexer_id,
        "published_at" => iso8601(release.published_at)
      },
      "mappings" => mappings,
      "selected_resolution" => %{
        "episode_ids" => reserved_ids,
        "values" => Enum.map(release.resolution_evidence || [], &snapshot_resolution(&1, titles))
      }
    }
  end

  defp parse_anime_release(release, context, titles, season_one) do
    parser_context = %{
      kind: :series,
      titles: titles.parser_titles,
      blocked_titles: titles.blocked_titles,
      allow_unscoped_standard: allow_unscoped_standard?(release, context),
      year: context.year,
      scene_titles: titles.scene_titles,
      # A release title gets the `S01 01-26` reading Nyaa.si's inserted `S01` needs (#1951), and
      # the bare `S01` reading over season 1's episode numbers (#1952). The mapping snapshot
      # leaves both keys out, so the import preflight never reads them.
      read_season_one_range: true,
      season_one_episodes: season_one
    }

    # A parity compare parses an episode release's title and context once, however many times it
    # replays the search (#1974).
    parsed = AnimeParseReuse.parse(release.title, parser_context)

    %{
      release
      | coordinates: parsed.coordinates,
        role: parsed.role,
        group: release.group || parsed.group,
        resolved_episode_ids: nil,
        resolution_evidence: nil,
        mapping_snapshot: nil
    }
  end

  # The search's titles and the lists it derives from them, built once per search and carried in
  # the context (#1968). Each release used to derive them again, normalizing every known alias
  # several times over, and a parity compare replays the search over its recorded rows many times
  # per try. The searches and judges put them in the context (`with_titles/1`), so the judge's
  # calls back into this module (`episode_candidates/3`, `names_series?/2`, `names_movie?/2`) read
  # them. They hold the title, aliases, scene titles and mappings they were built from, and
  # `titles/1` and `guard/1` build new ones for a context whose own differ.
  #
  # - `normalized`: each of those strings normalized (`TitleAlias.normalize/1`), read through
  #   `normalized/2`.
  # - `parser_aliases`: the aliases the parser and the free-text queries read.
  # - `parser_titles`: the title and those aliases, as the parser and its snapshot take them.
  # - `blocked_titles`: the parser's negative evidence.
  # - `scene_candidates`: the scene titles of `parser_aliases`, which `parser_scene_titles/3`
  #   checks against a snapshot's reserved episodes.
  # - `scene_titles`: the first `@max_aliases` of `scene_candidates`, as the parse reads them.
  # - `guard`: the guard's titles (`known_title_match?/2`).
  @titles_key :anime_titles

  defp with_titles(context) do
    titles = titles(context)

    if Map.get(context, @titles_key) === titles,
      do: context,
      else: Map.put(context, @titles_key, titles)
  end

  defp titles(context) do
    inputs = title_inputs(context)

    case Map.get(context, @titles_key) do
      %{inputs: ^inputs} = titles -> titles
      _missing_or_stale -> build_titles(context, inputs)
    end
  end

  defp title_inputs(context) do
    {context.title, context.aliases, Map.get(context, :scene_titles, []),
     Map.get(context, :mappings, [])}
  end

  defp build_titles(context, inputs) do
    normalized = normalized_strings(context)
    titles = %{inputs: inputs, normalized: normalized}
    norm = &normalized(titles, &1)

    known_aliases = known_alias_titles(context, norm)

    retained_aliases =
      known_aliases
      |> Enum.filter(&within_codepoint_limit?(&1, @max_title_codepoints))
      |> Enum.take(@max_aliases)

    omitted_aliases =
      context
      |> omitted_parser_alias_titles(retained_aliases, known_aliases, norm)
      |> Enum.map(norm)

    blocked? = &title_blocked_by_omitted_alias?(norm.(&1), omitted_aliases)
    parser_aliases = Enum.reject(retained_aliases, blocked?)
    scene_candidates = scene_candidates(context, parser_aliases, norm)

    Map.merge(titles, %{
      parser_aliases: parser_aliases,
      parser_titles: parser_snapshot_titles(context, parser_aliases, norm),
      blocked_titles: parser_blocked_titles(context, retained_aliases, blocked?, norm),
      scene_candidates: scene_candidates,
      scene_titles: Enum.take(scene_candidates, @max_aliases),
      guard: guard_titles(context, norm)
    })
  end

  # Every string of the context the search normalizes: its title, each alias, each scene title and
  # each mapping's scope title.
  defp normalized_strings(context) do
    scene_titles =
      for scene_title <- Map.get(context, :scene_titles, []),
          do: scene_title_field(scene_title, :title)

    scope_titles =
      for mapping <- Map.get(context, :mappings, []), do: Map.get(mapping, :scope_title)

    alias_titles = Enum.map(context.aliases, &Map.get(&1, :title))

    [context.title | alias_titles ++ scene_titles ++ scope_titles]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Map.new(&{&1, normalize_title(&1)})
  end

  # `TitleAlias.normalize/1` of `value`, read from `titles` when it is one of the context's strings.
  defp normalized(titles, value),
    do: Map.get_lazy(titles.normalized, value, fn -> normalize_title(value) end)

  defp parser_snapshot_titles(context, aliases, norm) do
    [context.title | aliases]
    |> Enum.filter(&within_codepoint_limit?(&1, @max_title_codepoints))
    |> Enum.uniq_by(norm)
  end

  defp allow_unscoped_standard?(release, context) do
    within_codepoint_limit?(context.title, @max_title_codepoints) and
      :id_scoped in (release.query_origins || [])
  end

  # Negative prefix evidence must include every persisted nonblank alias. The parser/search length
  # limit bounds positive use only; dropping an over-limit longer alias from the safety set would
  # let its retained prefix consume a numeric title continuation.
  defp known_alias_titles(context, norm) do
    canonical_normalized = norm.(context.title)

    context.aliases
    |> Enum.filter(&known_alias?/1)
    |> Enum.sort_by(&alias_sort_key(&1, norm))
    |> Enum.uniq_by(&norm.(&1.title))
    |> Enum.reject(&(norm.(&1.title) == canonical_normalized))
    |> Enum.map(& &1.title)
  end

  defp omitted_parser_alias_titles(context, retained_aliases, known_aliases, norm) do
    retained =
      context
      |> parser_snapshot_titles(retained_aliases, norm)
      |> MapSet.new(norm)

    Enum.reject([context.title | known_aliases], &MapSet.member?(retained, norm.(&1)))
  end

  # The scene titles of the parser's aliases that `parser_scene_titles/3` may keep, before its
  # scope check and its count bound.
  defp scene_candidates(context, parser_aliases, norm) do
    scene_titles_by_normalized_title =
      context
      |> Map.get(:scene_titles, [])
      |> Map.new(fn scene_title ->
        title = Map.get(scene_title, :title) || Map.get(scene_title, "title")
        {norm.(title), scene_title}
      end)

    if within_codepoint_limit?(context.title, @max_title_codepoints) do
      parser_aliases
      |> Enum.map(&Map.get(scene_titles_by_normalized_title, norm.(&1)))
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(fn scene_title ->
        normalized = scene_title |> scene_title_field(:title) |> norm.()
        within_codepoint_limit?(normalized, @max_title_codepoints)
      end)
    else
      []
    end
  end

  defp parser_scene_titles(context, reserved_ids, titles) do
    titles.scene_candidates
    |> Enum.filter(&scene_title_applies?(&1, context, reserved_ids, titles))
    |> Enum.take(@max_aliases)
  end

  # The parser snapshot is intentionally bounded. Neither the canonical title nor a retained alias
  # may outlive a longer known alias omitted from positive parsing by either the count or codepoint
  # bound. Persist every rejected retained title as negative evidence so frozen replay cannot infer
  # through the exact title the live parser removed.
  defp parser_blocked_titles(context, retained_aliases, blocked?, norm) do
    [context.title | retained_aliases]
    |> Enum.filter(&(blocked?.(&1) and within_codepoint_limit?(&1, @max_title_codepoints)))
    |> Enum.uniq_by(norm)
  end

  defp title_blocked_by_omitted_alias?(normalized_title, normalized_omitted_aliases),
    do: Enum.any?(normalized_omitted_aliases, &longer_title_extension?(normalized_title, &1))

  defp longer_title_extension?(shorter, longer) do
    if String.length(longer) > String.length(shorter) and String.starts_with?(longer, shorter) do
      {_prefix, remainder} = String.split_at(longer, String.length(shorter))
      Regex.match?(~r/^[\s._\-–—(]/u, remainder)
    else
      false
    end
  end

  defp scene_title_applies?(scene_title, context, reserved_ids, titles) do
    scope = %{
      title: scene_title_field(scene_title, :title),
      season: scene_title_field(scene_title, :season),
      source: scene_title_field(scene_title, :source),
      namespace: scene_title_field(scene_title, :namespace)
    }

    reserved = MapSet.new(reserved_ids)
    Enum.any?(context.mappings, &scene_mapping_applies?(&1, scope, reserved, titles))
  end

  defp scene_title_field(scene_title, key),
    do: Map.get(scene_title, key) || Map.get(scene_title, Atom.to_string(key))

  defp scene_mapping_applies?(mapping, scope, reserved, titles) do
    identity = mapping.identity

    identity.source == scope.source and identity.scheme == "scene" and
      identity.namespace == scope.namespace and
      scene_value_in_season?(identity.canonical_value, scope.season) and
      matching_scope_title?(Map.get(mapping, :scope_title), scope.title, titles) and
      not MapSet.disjoint?(MapSet.new(mapping.episode_ids), reserved)
  end

  defp matching_scope_title?(mapping_title, title, titles)
       when is_binary(mapping_title) and is_binary(title),
       do: normalized(titles, mapping_title) == normalized(titles, title)

  defp matching_scope_title?(_mapping_title, _title, _titles), do: false

  defp scene_value_in_season?(value, season) when is_binary(value) and is_integer(season) do
    case Regex.run(~r/^S(\d{2,3})E\d{2,4}$/u, value, capture: :all_but_first) do
      [value_season] -> String.to_integer(value_season) == season
      _invalid -> false
    end
  end

  defp scene_value_in_season?(_value, _season), do: false

  defp put_scene_titles(parser_context, [], _titles), do: parser_context

  defp put_scene_titles(parser_context, scene_titles, titles) do
    serialized =
      Enum.map(scene_titles, fn scene_title ->
        %{
          "title" =>
            normalized(titles, Map.get(scene_title, :title) || Map.get(scene_title, "title")),
          "season" => Map.get(scene_title, :season) || Map.get(scene_title, "season"),
          "source" => Map.get(scene_title, :source) || Map.get(scene_title, "source"),
          "namespace" => Map.get(scene_title, :namespace) || Map.get(scene_title, "namespace")
        }
      end)

    Map.put(parser_context, "scene_titles", serialized)
  end

  defp fill_movie_group(%Release{group: nil} = release) do
    parsed = AnimeParser.parse(release.title, %{kind: :movie})
    %{release | group: parsed.group}
  end

  defp fill_movie_group(release), do: release

  defp resolve_release(%Release{coordinates: coordinates} = release, context, wanted_ids, titles)
       when coordinates != [] do
    values =
      for coordinate <- coordinates, value <- coordinate.values do
        %{
          scheme: coordinate.scheme,
          canonical_value: value,
          source: Map.get(coordinate, :source),
          namespace: Map.get(coordinate, :namespace),
          scope_title: Map.get(coordinate, :scope_title)
        }
      end

    case resolve_values(values, context.mappings, [], titles) do
      {:ok, evidence} ->
        episode_ids = evidence |> Enum.flat_map(& &1.episode_ids) |> Enum.uniq()

        if MapSet.subset?(MapSet.new(episode_ids), MapSet.new(wanted_ids)) do
          [
            %{
              release
              | resolved_episode_ids: episode_ids,
                resolution_evidence: evidence
            }
          ]
        else
          []
        end

      :error ->
        []
    end
  end

  defp resolve_release(_release, _context, _wanted_ids, _titles), do: []

  defp resolve_values([], _mappings, evidence, _titles), do: {:ok, Enum.reverse(evidence)}

  defp resolve_values([coordinate | rest], mappings, evidence, titles) do
    case resolve_coordinate(coordinate, mappings, titles) do
      {:ok, episode_ids, resolver_evidence} ->
        value_evidence =
          %{
            scheme: coordinate.scheme,
            canonical_value: coordinate.canonical_value,
            episode_ids: episode_ids,
            precedence: resolver_evidence.precedence,
            mapping_identities: Enum.map(resolver_evidence.matches, & &1.coordinate)
          }
          |> put_coordinate_scope(coordinate)

        resolve_values(rest, mappings, [value_evidence | evidence], titles)

      _unresolved ->
        :error
    end
  end

  defp resolve_coordinate(
         %{source: source, namespace: namespace, scope_title: scope_title} = coordinate,
         mappings,
         titles
       )
       when is_binary(source) and is_binary(namespace) and is_binary(scope_title) do
    matching =
      Enum.filter(mappings, fn mapping ->
        identity = mapping.identity

        identity.source == source and identity.scheme == coordinate.scheme and
          identity.namespace == namespace and
          identity.canonical_value == coordinate.canonical_value and
          matching_scope_title?(Map.get(mapping, :scope_title), scope_title, titles)
      end)

    AnimeResolver.resolve_mappings(matching)
  end

  defp resolve_coordinate(%{source: source, namespace: namespace}, _mappings, _titles)
       when is_binary(source) or is_binary(namespace),
       do: :error

  # An unscoped coordinate reads through the search's one numbering, bridge included. A scoped one
  # (above) matches its own provider namespace exactly, with no bridge.
  defp resolve_coordinate(coordinate, mappings, _titles) do
    EpisodeNumbering.resolve(:anime, coordinate.scheme, coordinate.canonical_value, mappings)
  end

  defp put_coordinate_scope(value, %{
         source: source,
         namespace: namespace,
         scope_title: scope_title
       })
       when is_binary(source) and is_binary(namespace) and is_binary(scope_title) do
    Map.merge(value, %{source: source, namespace: namespace, scope_title: scope_title})
  end

  defp put_coordinate_scope(value, _coordinate), do: value

  defp select_immediately(candidates, wanted_ids, opts),
    do: candidates |> assignments(wanted_ids, opts) |> selection_result(nil)

  # The group wait (`AnimePreferences.group_wait/3`) only shapes selection when the policy names
  # preferred groups; without one, every candidate is taken on its merits at once.
  defp waits_for_preferred_group?(opts),
    do: match?(%{preferred_groups: [_ | _]}, Keyword.get(opts, :anime_policy))

  defp movie_waiting_result([]), do: :no_match

  defp movie_waiting_result(retry_ats),
    do: {:waiting_for_preferred_group, %{retry_at: Enum.min(retry_ats, DateTime)}}

  defp select_with_waiting(entries, wanted_ids, opts) do
    outcomes =
      entries
      |> coverage_components()
      |> Enum.map(&select_component(&1, wanted_ids, opts))

    assignments = Enum.flat_map(outcomes, & &1.assignments)
    waiting_outcomes = Enum.filter(outcomes, & &1.waiting)

    waiting =
      case waiting_outcomes do
        [] ->
          nil

        waiting_outcomes ->
          waiting_ids =
            Enum.reduce(waiting_outcomes, MapSet.new(), &MapSet.union(&1.ids, &2))

          %{
            episode_ids: Enum.filter(wanted_ids, &MapSet.member?(waiting_ids, &1)),
            retry_at: waiting_outcomes |> Enum.map(& &1.retry_at) |> Enum.min(DateTime)
          }
      end

    selection_result(assignments, waiting)
  end

  # A release the cover may take now, or one in its group wait. Anything else (rejected, or
  # undated under preferred groups) takes no part in the cover.
  defp timed_entry(release, status) do
    ids = MapSet.new(release.resolved_episode_ids || [])

    case status do
      :eligible ->
        [%{release: release, ids: ids, status: :eligible, retry_at: nil}]

      {:delayed, retry_at} ->
        [%{release: release, ids: ids, status: :delayed, retry_at: retry_at}]

      _skipped ->
        []
    end
  end

  defp coverage_components(entries), do: build_components(entries, [])

  defp build_components([], components), do: Enum.reverse(components)

  defp build_components([entry | rest], components) do
    {component, remaining} = grow_component([entry], entry.ids, rest)

    build_components(remaining, [
      %{entries: component, ids: component_ids(component)} | components
    ])
  end

  defp grow_component(component, ids, remaining) do
    {overlapping, separate} =
      Enum.split_with(remaining, &(not MapSet.disjoint?(&1.ids, ids)))

    case overlapping do
      [] ->
        {component, separate}

      overlapping ->
        expanded_ids = Enum.reduce(overlapping, ids, &MapSet.union(&1.ids, &2))
        grow_component(component ++ overlapping, expanded_ids, separate)
    end
  end

  defp component_ids(entries),
    do: Enum.reduce(entries, MapSet.new(), &MapSet.union(&1.ids, &2))

  defp select_component(component, wanted_ids, opts) do
    eligible = for %{status: :eligible, release: release} <- component.entries, do: release
    delayed = Enum.filter(component.entries, &(&1.status == :delayed))
    component_wanted = Enum.filter(wanted_ids, &MapSet.member?(component.ids, &1))
    selected_assignments = assignments(eligible, component_wanted, opts)
    covered = selected_assignments |> Enum.flat_map(& &1.episode_ids) |> MapSet.new()

    if MapSet.equal?(covered, component.ids) do
      %{assignments: selected_assignments, waiting: false}
    else
      uncovered = MapSet.difference(component.ids, covered)
      relevant_delayed = Enum.filter(delayed, &(not MapSet.disjoint?(&1.ids, uncovered)))

      case relevant_delayed do
        [] ->
          %{assignments: selected_assignments, waiting: false}

        relevant_delayed ->
          %{
            assignments: selected_assignments,
            waiting: true,
            ids: uncovered,
            retry_at: relevant_delayed |> Enum.map(& &1.retry_at) |> Enum.min(DateTime)
          }
      end
    end
  end

  # Every candidate carries the mapping snapshot the release judge froze for its whole resolved id
  # list, and `Scorer.select_for_ids/3` only ever assigns a release that whole list, so the
  # snapshot is the assignment's.
  defp assignments([], _wanted_ids, _opts), do: []

  defp assignments(candidates, wanted_ids, opts) do
    case Scorer.select_for_ids(candidates, wanted_ids, opts) do
      {:ok, selections} ->
        Enum.map(selections, fn {release, episode_ids} ->
          %{
            release: mark_policy(release, opts),
            episode_ids: episode_ids,
            mapping_snapshot: release.mapping_snapshot
          }
        end)

      :no_match ->
        []
    end
  end

  defp mark_policy(%Release{} = release, opts) do
    case Keyword.get(opts, :anime_policy) do
      nil -> release
      policy -> %{release | release_policy_snapshot: AnimePreferences.snapshot(policy, release)}
    end
  end

  defp selection_result([], nil), do: :no_match
  defp selection_result([], waiting), do: {:waiting_for_preferred_group, waiting}

  defp selection_result(assignments, waiting),
    do: {:ok, %{assignments: assignments, waiting: waiting}}

  defp complete_result?(result, wanted_ids) do
    covered = result_episode_ids(result)
    MapSet.subset?(MapSet.new(wanted_ids), covered)
  end

  defp result_episode_ids({:ok, %{assignments: assignments, waiting: waiting}}) do
    assignment_ids = Enum.flat_map(assignments, & &1.episode_ids)
    MapSet.new(assignment_ids ++ waiting_ids(waiting))
  end

  defp result_episode_ids({:waiting_for_preferred_group, waiting}),
    do: MapSet.new(waiting.episode_ids)

  defp result_episode_ids(_result), do: MapSet.new()

  defp waiting_ids(nil), do: []
  defp waiting_ids(waiting), do: waiting.episode_ids

  defp snapshot_mapping(mapping, titles) do
    %{
      "identity" => snapshot_identity(mapping.identity),
      "precedence" => Atom.to_string(mapping.precedence),
      "episode_ids" => mapping.episode_ids,
      "evidence" => json_safe(mapping.evidence)
    }
    |> put_snapshot_scope_title(Map.get(mapping, :scope_title), titles)
  end

  defp snapshot_mapping_safe?(mapping, titles) do
    case Map.get(mapping, :scope_title) do
      nil ->
        true

      title when is_binary(title) ->
        normalized_title = normalized(titles, title)

        mapping.identity.scheme == "scene" and
          within_codepoint_limit?(normalized_title, @max_title_codepoints)

      _invalid ->
        false
    end
  end

  defp snapshot_coordinate(coordinate, titles) do
    %{"scheme" => coordinate.scheme, "values" => coordinate.values}
    |> put_snapshot_scope(coordinate, titles)
  end

  defp snapshot_resolution(resolution, titles) do
    %{
      "scheme" => resolution.scheme,
      "canonical_value" => resolution.canonical_value,
      "episode_ids" => resolution.episode_ids,
      "precedence" => Atom.to_string(resolution.precedence),
      "mapping_identities" => Enum.map(resolution.mapping_identities, &snapshot_identity/1)
    }
    |> put_snapshot_scope(resolution, titles)
  end

  defp put_snapshot_scope(
         snapshot,
         %{source: source, namespace: namespace, scope_title: scope_title},
         titles
       )
       when is_binary(source) and is_binary(namespace) and is_binary(scope_title) do
    Map.merge(snapshot, %{
      "source" => source,
      "namespace" => namespace,
      "scope_title" => normalized(titles, scope_title)
    })
  end

  defp put_snapshot_scope(snapshot, _value, _titles), do: snapshot

  defp put_snapshot_scope_title(snapshot, title, titles) when is_binary(title) and title != "",
    do: Map.put(snapshot, "scope_title", normalized(titles, title))

  defp put_snapshot_scope_title(snapshot, _title, _titles), do: snapshot

  defp snapshot_identity(identity) do
    %{
      "source" => identity.source,
      "scheme" => identity.scheme,
      "namespace" => identity.namespace,
      "canonical_value" => identity.canonical_value
    }
  end

  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp iso8601(_datetime), do: nil

  defp json_safe(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {to_string(key), json_safe(item)} end)
  end

  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)
  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(value), do: value

  defp episode_queries(context, indexer, wanted_ids) do
    seasons = wanted_seasons(context, wanted_ids)
    alt_seasons = scene_seasons(context, wanted_ids) -- seasons

    id_queries =
      Enum.map(seasons ++ alt_seasons, fn season ->
        origin = if is_nil(context.tvdb_id), do: :free_text, else: :id_scoped

        {origin, fn -> indexer.search_tv(context.tvdb_id, context.title, season) end}
      end)

    title_queries =
      Enum.map(search_titles(context), fn title ->
        {:free_text, fn -> indexer.search_tv_query(title, categories: [@anime_category]) end}
      end)

    id_queries ++ title_queries ++ coordinate_queries(context, indexer, wanted_ids, seasons)
  end

  # A6: the distinct season numbers a persisted scene coordinate (A6 alternate-season
  # numbering) claims for a still-wanted episode — e.g. Frieren's TMDB season 1 covers a
  # TVDB-shaped season 2 for episodes 29-38. Added to the id-scoped `search_tv` queries
  # (deduped against the TMDB-season list above) so a TVDB-indexed indexer's `{Season:2}`
  # token search actually gets issued; the free-text coordinate query itself needs no change
  # (`coordinate_queries/4` already iterates "scene" — it's `@queryable_schemes` — over the
  # TMDB season list, which already covers these same episodes).
  @doc "Returns the bounded scene-coordinate seasons covering the wanted episode IDs."
  def scene_seasons(context, wanted_ids) do
    wanted = MapSet.new(wanted_ids)
    bridged = EpisodeNumbering.bridged_schemes(:anime)

    context.mappings
    |> Enum.filter(fn mapping ->
      mapping.identity.scheme in bridged and
        not MapSet.disjoint?(MapSet.new(mapping.episode_ids), wanted)
    end)
    |> Enum.map(&Episode.season_from_code(&1.identity.canonical_value))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_seasons)
  end

  defp coordinate_queries(context, indexer, wanted_ids, seasons) do
    if within_codepoint_limit?(context.title, @max_title_codepoints) do
      for season <- seasons,
          scheme <- @queryable_schemes,
          coordinate = earliest_coordinate(context, wanted_ids, season, scheme),
          not is_nil(coordinate) do
        query = "#{context.title} #{coordinate}"

        {:free_text, fn -> indexer.search_tv_query(query, categories: [@anime_category]) end}
      end
    else
      []
    end
  end

  # The code of the season's earliest wanted episode under `scheme`. A native code that a saved
  # season offset retired (`EpisodeNumbering.queryable_code?/2`) names no episode (#987), so the
  # "standard" slot skips it, judged against every mapping of the series (#1257).
  defp earliest_coordinate(context, wanted_ids, season_number, scheme) do
    episode_positions =
      context.episodes
      |> Enum.filter(&(&1.id in wanted_ids and &1.season_number == season_number))
      |> Map.new(&{&1.id, &1.episode_number})

    context.mappings
    |> Enum.filter(fn mapping ->
      mapping.identity.scheme == scheme and
        within_codepoint_limit?(
          mapping.identity.canonical_value,
          @max_coordinate_codepoints
        ) and
        Enum.any?(mapping.episode_ids, &Map.has_key?(episode_positions, &1)) and
        EpisodeNumbering.queryable_code?(mapping, context.mappings)
    end)
    |> Enum.min_by(
      fn mapping ->
        first_episode =
          mapping.episode_ids
          |> Enum.filter(&Map.has_key?(episode_positions, &1))
          |> Enum.map(&Map.fetch!(episode_positions, &1))
          |> Enum.min()

        identity = mapping.identity

        {first_episode, identity.canonical_value, identity.source, identity.namespace}
      end,
      fn -> nil end
    )
    |> case do
      nil -> nil
      mapping -> mapping.identity.canonical_value
    end
  end

  defp wanted_seasons(context, wanted_ids) do
    context.episodes
    |> Enum.filter(&(&1.id in wanted_ids))
    |> Enum.map(& &1.season_number)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_seasons)
  end

  defp search_titles(context) do
    [context.title | titles(context).parser_aliases]
    |> Enum.filter(&within_codepoint_limit?(&1, @max_title_codepoints))
  end

  defp known_alias?(%{title: title}),
    do: is_binary(title) and String.trim(title) != ""

  defp known_alias?(_alias), do: false

  defp alias_sort_key(alias_record, norm) do
    {
      Map.get(@precedence_rank, Map.get(alias_record, :precedence), map_size(@precedence_rank)),
      Map.get(@kind_rank, Map.get(alias_record, :kind), map_size(@kind_rank)),
      Map.get(alias_record, :normalized_title) || norm.(alias_record.title),
      alias_record.title
    }
  end

  defp within_codepoint_limit?(value, limit) when is_binary(value),
    do: length(String.codepoints(value)) <= limit

  defp within_codepoint_limit?(_value, _limit), do: false

  # Every query's answer combined (`Report.combine/1`): the answering queries' releases with the
  # merged report, or the error it picks when none answered. Nothing left to ask (no IMDb id and
  # every title over the codepoint limit) gives an empty pool, not an error: a raise here only gets
  # logged by the poller's isolate, so it would re-run every tick with nothing parked.
  defp run_queries(queries, context) do
    with {:ok, batches, report} <- queries |> Enum.map(&run_query/1) |> Report.combine() do
      releases =
        batches
        |> List.flatten()
        |> deduplicate(Map.get(context, :tvdb_id))
        |> apply_title_guard(context)

      {:ok, releases, report}
    end
  end

  defp run_query({origin, query}) do
    with {:ok, results, report} <- Report.from_result(query.()),
         do: {:ok, Enum.flat_map(results, &build_release(&1, origin)), report}
  end

  defp build_release(%{title: title} = result, origin) when is_binary(title) do
    release = Release.new(result)
    [%{release | query_origins: Map.get(result, :query_origins) || [origin]}]
  end

  defp build_release(_result, _origin), do: []

  # One result per link and indexer (`Release.per_indexer_rows/3`). Each indexer's result is the
  # link's release merged over every copy, whichever indexer sent it: `merge_release/2` over the
  # copies in input order, then the TVDB id `reported_tvdb_id/2` decides over every copy. A link
  # is a protocol and a download URL, or a protocol, normalized title and size for a copy with no
  # URL (`link_key/1`).
  defp deduplicate(releases, series_tvdb_id) do
    merged_by_link =
      releases
      |> Enum.group_by(&link_key/1)
      |> Map.new(fn {key, [first | later] = copies} ->
        merged = Enum.reduce(later, first, &merge_release(&2, &1))
        {key, %{merged | tvdb_id: reported_tvdb_id(copies, series_tvdb_id)}}
      end)

    Release.per_indexer_rows(releases, &link_key/1, merged_by_link)
  end

  defp link_key(%Release{download_url: url, protocol: protocol})
       when is_binary(url) and url != "",
       do: {protocol, url}

  defp link_key(%Release{} = release) do
    {release.protocol, normalize_title(release.title), release.size}
  end

  # The link origin is provenance, which `deduplicate/2` takes from each indexer's own first copy.
  defp merge_release(first, later) do
    %{
      first
      | size: first.size || later.size,
        category_ids: union(first.category_ids, later.category_ids),
        published_at: first.published_at || later.published_at,
        query_origins: union(first.query_origins, later.query_origins)
    }
  end

  # The reported TVDB id is identity proof for an episode result, id-scoped (#699) or free-text
  # (#871), so it is decided once over every copy. A copy reporting no id adds nothing. Copies that
  # report different ids, one of them the series', prove nothing, and the name and its year decide;
  # copies naming only other series keep one of their ids, which drops the result when the series
  # has a TVDB id.
  defp reported_tvdb_id(copies, series_tvdb_id) do
    case copies |> Enum.map(& &1.tvdb_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> nil
      [tvdb_id] -> tvdb_id
      [first | _] = tvdb_ids -> if series_tvdb_id in tvdb_ids, do: nil, else: first
    end
  end

  defp union(first, second), do: Enum.uniq((first || []) ++ (second || []))

  # A single garbled indexer title must not raise and stall the whole free-text search pass
  # (#451): `known_title_match?/2` and `exact_movie_year?/2` below both run `/u`-flagged regexes
  # against the release title. Sanitize where every free-text release enters those checks
  # (`free_text_kept?/2`, and `names_series?/2` for an episode): `AnimeParser.sanitize/1` scrubs
  # to valid UTF-8 (a no-op on already-valid input), reusing the parser's scrub instead of a
  # third copy. The episode year check sanitizes on its own (`Cinder.Acquisition.tokens/1`).
  # Only the guard's local view is sanitized; `release.title` itself is never mutated, so it stays
  # intact for display, `mapping_snapshot`, and downstream parsing (which already sanitizes
  # independently via `AnimeParser.parse/2`).
  #
  # The search guards only its free-text results, which answer a title and may name anything. An
  # id-scoped result is the indexer's answer for the id, and the release judge's title guard
  # checks its name (`names_movie?/2`, and for an episode `names_series?/2` through
  # `Cinder.Acquisition.title_guard/2`), so the manual-search panel can still list one naming
  # another title for the operator to override. A free-text episode result also has to be the
  # series and not a same-titled other one, by its reported TVDB id or its year
  # (`Cinder.Acquisition.another_anime_series?/2`, #871). The series' own id does not excuse a
  # name that fails the title check. The guard stays here, not in the judge, so the panel never
  # lists the free-text results naming another series (#775).
  defp apply_title_guard(releases, context) do
    Enum.filter(releases, fn release ->
      :id_scoped in release.query_origins or free_text_kept?(release, context)
    end)
  end

  defp free_text_kept?(release, %{kind: :movie} = context),
    do: release.title |> AnimeParser.sanitize() |> free_text_match?(context)

  defp free_text_kept?(release, context) do
    names_series?(release, context) and not Acquisition.another_anime_series?(release, context)
  end

  @doc """
  The anime movie title guard for one release. A free-text result has to lead with the title or an
  alias and carry the exact year. An IMDb-scoped one is scope, not identity proof (#624, like #623
  for the standard path): an indexer can ignore the id and answer with keyword matches, so it still
  has to lead with the title or an alias (native and romaji titles live there), with no year
  requirement. `Cinder.Acquisition.title_guard/2` also keeps an IMDb-scoped one the standard guard
  keeps, and is this guard's one caller, for the release judge.
  """
  def names_movie?(%Release{} = release, context) do
    title = AnimeParser.sanitize(release.title)

    if :id_scoped in (release.query_origins || []),
      do: known_title_match?(title, context),
      else: free_text_match?(title, context)
  end

  @doc """
  Whether an anime episode release's name leads with the series title or an alias (native and
  romaji titles live there), read as the search's free-text guard reads it: the bracketed group
  stripped, then the title and a legal remainder (an episode coordinate, a year, a tag).
  It has two callers. The search's free-text guard needs it of every free-text result.
  `Cinder.Acquisition.title_guard/2`, for the release judge, needs it or the scene-name reading of
  an id-scoped episode result the indexer reports no TVDB id on (#699).
  """
  def names_series?(%Release{} = release, context),
    do: release.title |> AnimeParser.sanitize() |> known_title_match?(context)

  defp free_text_match?(release_title, %{kind: :movie} = context) do
    known_title_match?(release_title, context) and exact_movie_year?(release_title, context.year)
  end

  defp free_text_match?(release_title, context), do: known_title_match?(release_title, context)

  defp known_title_match?(release_title, context) do
    normalized_release = release_title |> strip_group() |> normalize_title()
    canonical_release = canonicalize_separators(normalized_release)

    context
    |> guard()
    |> Enum.any?(fn {normalized_title, canonical_title} ->
      if String.starts_with?(canonical_release, canonical_title) do
        remainder =
          binary_part(
            normalized_release,
            byte_size(normalized_title),
            byte_size(normalized_release) - byte_size(normalized_title)
          )

        legal_title_remainder?(remainder)
      else
        false
      end
    end)
  end

  # Scene releases are commonly dot/underscore-separated ("Puella.Magi.Madoka.Magica...") while
  # the known title from TMDB/TVDB is space-separated; canonicalize both (map each separator
  # character 1:1 to a space, never collapsing runs) before comparing, so the prefix match lines
  # up while the byte offset used to slice the *returned* remainder still points at the original,
  # un-canonicalized text (#450). `TitleAlias.normalize/1` itself is untouched — its ~15 other
  # call sites compare two already-clean stored titles and rely on its current, non-canonicalizing
  # semantics.
  defp canonicalize_separators(title), do: String.replace(title, ~r/[._-]/u, " ")

  # The guard's titles, longest first, each normalized and with its separators canonicalized: from
  # the context's search titles (`titles/1`) when it carries them, else built for this one call.
  defp guard(context) do
    inputs = title_inputs(context)

    case Map.get(context, @titles_key) do
      %{inputs: ^inputs, guard: guard} -> guard
      _missing_or_stale -> guard_titles(context, &normalize_title/1)
    end
  end

  defp guard_titles(context, norm) do
    [context.title | Enum.map(context.aliases, & &1.title)]
    |> Enum.filter(&within_codepoint_limit?(&1, @max_title_codepoints))
    |> Enum.uniq_by(norm)
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.map(fn title ->
      normalized_title = norm.(title)
      {normalized_title, canonicalize_separators(normalized_title)}
    end)
  end

  defp legal_title_remainder?(""), do: true

  # A bare absolute-number/range match is disqualified when the very next token (after any
  # separators) is a 4-digit release year (#468): canonicalize_separators/1 above lets a
  # dot/hyphen-glued release like "Title.4.2024.1080p..." reach this alternative at all (a
  # literal "." never matched the known title's literal " " before #450); once it does, "4"
  # reads as a numbered, separately-catalogued sequel/season folded into the title, immediately
  # followed by the RELEASE's own year field — not "Title" plus a legal absolute-episode
  # remainder. The negative lookahead only fires on that specific year-adjacency, so every
  # genuine fansub absolute form is untouched: "Title - 12 [1080p]", "Title - 03v2 [1080p]",
  # and "Title - 01-05 [1080p]" are never followed by a year token.
  defp legal_title_remainder?(remainder) do
    Regex.match?(
      ~r/^[\s._\-–—]+(?:\(?\d{4}\)?\b|S\d{1,3}(?:E\d+)?\b|E\d+\b|\d{1,6}(?:\s*-\s*\d{1,6})?(?:v\d+)?\b(?![\s._\-–—]*\(?(?:19|20)\d{2}\b)|\[|\(?(?:\d{3,4}p|WEB|BLURAY|BD|HDTV)\b)/iu,
      remainder
    )
  end

  defp exact_movie_year?(title, year) when is_integer(year) do
    years = Regex.scan(~r/(?<!\d)(?:19|20)\d{2}(?!\d)/u, title, capture: :first) |> List.flatten()
    Integer.to_string(year) in years
  end

  defp exact_movie_year?(_title, _year), do: false

  defp strip_group(title), do: Regex.replace(~r/^\s*\[[^\]\r\n]+\]\s*/u, title, "")

  defp normalize_title(title), do: TitleAlias.normalize(title)
end
