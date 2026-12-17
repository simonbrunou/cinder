defmodule Cinder.Library.AnimePreflight do
  @moduledoc "Pure, exhaustive anime file-to-episode preflight."

  alias Cinder.Acquisition.AnimeParser
  alias Cinder.Catalog.{AnimeResolver, EpisodeNumbering, TitleAlias}
  alias Cinder.Download.Intent
  alias Cinder.Library.SampleName

  @sample_max_bytes 100 * 1024 * 1024
  @sample_max_ratio 0.10

  def run(snapshot, inventory, episodes) when is_map(snapshot) do
    if Intent.valid_preflight_snapshot?(snapshot) do
      run_snapshot(snapshot, inventory, episodes)
    else
      invalid_snapshot_result(inventory)
    end
  end

  def run(_snapshot, inventory, _episodes), do: invalid_snapshot_result(inventory)

  defp run_snapshot(snapshot, inventory, episodes) do
    context = snapshot["parser_context"]

    parser_context = %{
      kind: :series,
      reserved_count: length(snapshot["reserved_episode_ids"]),
      titles: [context["title"] | context["aliases"]],
      blocked_titles: context["blocked_titles"] || [],
      allow_unscoped_standard:
        snapshot["version"] == 2 or context["allow_unscoped_standard"] == true,
      year: context["year"],
      scene_titles: context["scene_titles"] || []
    }

    inventory
    |> build_state({parser_context, snapshot["mappings"]})
    |> infer_lone_file(episodes, snapshot["reserved_episode_ids"])
    |> ignore_film_extras(parser_context.titles, snapshot["reserved_episode_ids"])
    |> validate(authoritative_ids(episodes), snapshot["reserved_episode_ids"])
    |> result()
  end

  defp invalid_snapshot_result(inventory) do
    files =
      Enum.map(inventory, fn file ->
        %{
          relative_path: file.relative_path,
          identity: file.identity,
          parsed: %{coordinates: [], group: nil, role: :unknown},
          episode_ids: [],
          source: :unresolved,
          ignored: false,
          evidence: %{resolution: :invalid_snapshot}
        }
      end)

    paths = Enum.map(files, & &1.relative_path) |> Enum.sort()
    result({:error, %{files: files}, issue("invalid_snapshot", paths, [])})
  end

  defp authoritative_ids(episodes), do: MapSet.new(Enum.map(episodes, & &1.id))

  defp build_state(inventory, parser) do
    largest_size = largest_video_size(inventory)
    %{files: Enum.map(inventory, &automatic_decision(&1, parser, largest_size))}
  end

  defp largest_video_size([]), do: 0
  defp largest_video_size(inventory), do: inventory |> Enum.map(& &1.identity.size) |> Enum.max()

  # Fully-determined single-file case: an obfuscated usenet post can't be parsed by filename, but
  # if there's exactly one non-ignored downloaded file and exactly one reserved episode, the
  # release coordinate already resolved to that episode at grab time — infer the assignment
  # instead of safe-stopping forever on an unparseable name. The reserved set is read from the
  # frozen snapshot, never the live `grab.episodes`, so a live episode count that only *looks*
  # like one (e.g. a series-tree deletion or renumber cleanup shrinking a multi-episode grab down
  # to a single surviving row) can't satisfy the premise a snapshot reserving more than one
  # episode never actually established — the two sets must agree exactly, or this holds like
  # anything else (issue #126). Multi-episode grabs and ambiguous resolutions are untouched.
  # `parsed: %{coordinates: []}` is required, not just the unmatched resolution: resolve/2 returns
  # %{resolution: :unmatched} both for a name that parsed no coordinates at all AND for a name
  # that parsed coordinates with no matching snapshot mapping — inference must fire only for the
  # former, else a lone file that names a DIFFERENT episode than the one reserved gets
  # force-assigned to it. `EpisodeSources.single_ep_fallback?/2` is the standard-TV sibling; this
  # is the stricter anime analogue — exactly one non-ignored file (no largest-wins across
  # several) and no tolerance beyond what's already excluded upstream (extras, ignorable
  # samples/previews), per anime's never-guess invariant.
  defp infer_lone_file(state, [%{id: episode_id}], [episode_id]) do
    case non_ignored_files(state) do
      [%{parsed: %{invalid_coordinate: true}}] ->
        state

      [%{parsed: %{blocked_coordinate: true}}] ->
        state

      [
        %{
          episode_ids: [],
          evidence: %{resolution: :unmatched},
          parsed: %{coordinates: []}
        } = file
      ] ->
        replace_inferred(state, file, episode_id)

      _ ->
        state
    end
  end

  defp infer_lone_file(state, _episodes, _reserved_episode_ids), do: state

  defp non_ignored_files(state), do: Enum.reject(state.files, & &1.ignored)

  defp replace_inferred(state, file, episode_id) do
    updated_files =
      Enum.map(state.files, fn
        %{relative_path: relative_path} = entry when relative_path == file.relative_path ->
          %{
            entry
            | episode_ids: [episode_id],
              source: :release_inference,
              evidence: %{resolution: :release_inference}
          }

        entry ->
          entry
      end)

    %{state | files: updated_files}
  end

  # A batch such as `[YakuboEncodes] Cowboy Bebop - 01 ~ 26 + Movie` holds a film of the series
  # beside its episodes (#2110). Once every episode the frozen snapshot reserved has a file, after
  # lone-file inference, a file is ignored as a film extra when all of these hold:
  #
  #   * it is not already ignored, maps to no episode, parses no coordinate and carries neither
  #     `invalid_coordinate` nor `blocked_coordinate`;
  #   * its base name holds the snapshot's title or one of its aliases;
  #   * a film word stands in its base name outside every title and alias it holds, or is the
  #     whole name of one of the folders of its relative path, such as `Movie/`.
  #
  # Names are compared lowercased, after NFKC, with each run of spaces, dots, underscores and
  # dashes read as one space. A title or film word counts only where no letter or digit touches
  # it, so `劇場版カウボーイビバップ`, written with no space, holds neither. Titles are removed
  # longest first, so an alias such as `Cowboy Bebop The Movie` takes its own `Movie` with it.
  # A folder named like the batch, such as `Cowboy Bebop 01~26 + Movie/`, is no film folder.
  # Every other file that is not ignored and maps to no episode still holds the grab.
  @film_words ~w(movie film gekijouban 劇場版)
  @film_word ~r/(?<![\p{L}\p{N}])(?:#{Enum.join(@film_words, "|")})(?![\p{L}\p{N}])/u

  defp ignore_film_extras(state, titles, reserved_episode_ids) do
    reserved = MapSet.new(reserved_episode_ids || [])

    if MapSet.subset?(reserved, assigned_ids(state.files)) do
      title_patterns = film_extra_title_patterns(titles)
      %{state | files: Enum.map(state.files, &maybe_ignore_film_extra(&1, title_patterns))}
    else
      state
    end
  end

  defp film_extra_title_patterns(titles) do
    titles
    |> Enum.map(&film_name_form/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.map(&~r/(?<![\p{L}\p{N}])#{Regex.escape(&1)}(?![\p{L}\p{N}])/u)
  end

  defp maybe_ignore_film_extra(file, title_patterns) do
    if film_extra?(file, title_patterns),
      do: %{file | ignored: true, evidence: %{resolution: :film_extra}},
      else: file
  end

  defp film_extra?(
         %{ignored: false, episode_ids: [], parsed: %{coordinates: []} = parsed} = file,
         title_patterns
       ) do
    Map.get(parsed, :invalid_coordinate) != true and
      Map.get(parsed, :blocked_coordinate) != true and
      film_name?(file.relative_path, title_patterns)
  end

  defp film_extra?(_file, _title_patterns), do: false

  defp film_name?(relative_path, title_patterns) do
    [base | folders] = relative_path |> AnimeParser.sanitize() |> Path.split() |> Enum.reverse()

    case strip_titles(base |> Path.rootname() |> film_name_form(), title_patterns) do
      {_rest, false} ->
        false

      {rest, true} ->
        Regex.match?(@film_word, rest) or
          Enum.any?(folders, &(film_name_form(&1) in @film_words))
    end
  end

  defp strip_titles(name, title_patterns) do
    Enum.reduce(title_patterns, {name, false}, fn pattern, {rest, found?} ->
      if Regex.match?(pattern, rest),
        do: {Regex.replace(pattern, rest, " "), true},
        else: {rest, found?}
    end)
  end

  defp film_name_form(name) do
    name
    |> TitleAlias.normalize()
    |> String.replace(~r/[\s._\-–—]+/u, " ")
    |> String.trim()
  end

  defp automatic_decision(entry, {context, mappings}, largest_size) do
    parsed = parse_file(Path.basename(entry.relative_path), context)

    if sample_ignorable?(entry, largest_size) do
      decision(entry, parsed, [], :automatic, true, %{resolution: :sample_ignored})
    else
      case resolve(parsed, mappings) do
        {:ok, episode_ids, evidence} ->
          decision(entry, parsed, episode_ids, :automatic, false, evidence)

        {:ignore, evidence} ->
          decision(entry, parsed, [], :automatic, true, evidence)

        {:unresolved, evidence} ->
          decision(entry, parsed, [], :automatic, false, evidence)
      end
    end
  end

  # Match the entire basename before retrying with the short arc name. Only a part
  # label that agrees with the episode and batch size can add numbers to the title.
  @arc_file ~r/
    \A\[[\p{L}_.-]+\]_(\p{L}+(?:_\p{L}+)*)_-_([0-9]{1,3})_-_
    (?:part_([0-9]{1,3})_of_([0-9]{1,3})|(?!part_)\p{L}+)
    (?:_(?!part_)\p{L}*)*
    (?:\[[0-9]{3,4}p[a-z_-]*\])?(?:\[[a-f0-9]{8}\])?\.[a-z]+[0-9]?\z
  /iux

  defp parse_file(name, context) do
    parsed = AnimeParser.parse(name, context)

    with %{coordinates: [], role: :unknown} <- parsed,
         false <- Map.get(parsed, :blocked_coordinate, false),
         [_ | _] <- context.scene_titles,
         true <- String.valid?(name),
         [title, number | parts] <- Regex.run(@arc_file, name, capture: :all_but_first),
         false <- Regex.match?(~r/\brecap\b/iu, String.replace(name, "_", " ")),
         true <- matching_parts?(parts, String.to_integer(number), context.reserved_count),
         arc = String.replace(title, "_", " "),
         scope = TitleAlias.normalize(arc),
         %{coordinates: [%{scheme: "scene", scope_title: ^scope, values: [_]}]} = retry <-
           AnimeParser.parse("#{arc} - #{number}", context) do
      %{retry | group: parsed.group}
    else
      _ -> parsed
    end
  end

  defp matching_parts?([], _, _), do: true

  defp matching_parts?([part, total], episode, count) do
    count > 1 and episode in 1..count and String.to_integer(part) == episode and
      String.to_integer(total) == count
  end

  # Both the token (`SampleName.token?/1`, #125) and the size guard must hold. A file that holds
  # the token but fails both size checks goes on to ordinary resolution like any other file: this
  # rule only ever removes a file from consideration, never adds one.
  defp sample_ignorable?(entry, largest_size) do
    size = entry.identity.size

    SampleName.token?(entry.relative_path) and
      (size <= @sample_max_bytes or size <= largest_size * @sample_max_ratio)
  end

  defp decision(entry, parsed, episode_ids, source, ignored, evidence) do
    %{
      relative_path: entry.relative_path,
      identity: entry.identity,
      parsed: parsed,
      episode_ids: episode_ids,
      source: source,
      ignored: ignored,
      evidence: evidence
    }
  end

  defp resolve(%{coordinates: []} = parsed, mappings) do
    case resolve_value(%{scheme: nil, canonical_value: nil}, parsed, mappings) do
      {:ignore, :extra, evidence} -> {:ignore, evidence}
      _unresolved -> {:unresolved, %{resolution: :unmatched}}
    end
  end

  defp resolve(parsed, mappings) do
    parsed.coordinates
    |> Enum.flat_map(fn coordinate ->
      Enum.map(coordinate.values, fn value ->
        %{
          scheme: coordinate.scheme,
          canonical_value: value,
          source: Map.get(coordinate, :source),
          namespace: Map.get(coordinate, :namespace),
          scope_title: Map.get(coordinate, :scope_title)
        }
      end)
    end)
    |> Enum.reduce_while({[], []}, fn coordinate, {ids, resolutions} ->
      case resolve_value(coordinate, parsed, mappings) do
        {:ok, episode_ids, resolver} ->
          resolution =
            %{
              scheme: coordinate.scheme,
              canonical_value: coordinate.canonical_value,
              episode_ids: episode_ids,
              resolver: resolver
            }
            |> put_coordinate_scope(coordinate)

          {:cont, {ids ++ episode_ids, resolutions ++ [resolution]}}

        {:ambiguous, candidates, resolver} ->
          resolution =
            %{
              scheme: coordinate.scheme,
              canonical_value: coordinate.canonical_value,
              candidates: candidates,
              resolver: resolver
            }
            |> put_coordinate_scope(coordinate)

          {:halt,
           {:unresolved, %{resolution: :ambiguous, resolutions: resolutions ++ [resolution]}}}

        _unresolved ->
          {:halt, {:unresolved, %{resolution: :unmatched}}}
      end
    end)
    |> case do
      {:unresolved, evidence} -> {:unresolved, evidence}
      {episode_ids, resolutions} -> {:ok, Enum.uniq(episode_ids), %{resolutions: resolutions}}
    end
  end

  defp resolve_value(coordinate, parsed, mappings) do
    matching = Enum.filter(mappings, &matches_value?(&1, coordinate))

    resolver_mappings =
      Enum.map(matching, fn mapping ->
        %{
          coordinate: atom_identity(mapping["identity"]),
          episode_ids: mapping["episode_ids"],
          precedence: String.to_existing_atom(mapping["precedence"]),
          evidence: mapping["evidence"]
        }
      end)

    AnimeResolver.resolve(Enum.map(resolver_mappings, & &1.coordinate), resolver_mappings,
      role: parsed.role,
      extra_evidence: parsed.role == :extra and %{parser: "anime_v1"}
    )
  end

  # A title-scoped coordinate carries the selected provider namespace and must match it exactly;
  # unlike ordinary SxxEyy parsing, it never uses the standard-to-scene bridge or precedence across
  # other namespaces. Unscoped coordinates retain the existing A6 bridge behavior, and the import
  # reads them as the grab froze them (`EpisodeNumbering.grab_schemes/2`): no shadowing and no
  # retirement, unlike the search (ADR 0002).
  defp matches_value?(mapping, %{
         scheme: scheme,
         canonical_value: value,
         source: source,
         namespace: namespace,
         scope_title: scope_title
       })
       when is_binary(source) and is_binary(namespace) and is_binary(scope_title) do
    identity = mapping["identity"]

    identity["source"] == source and identity["scheme"] == scheme and
      identity["namespace"] == namespace and identity["canonical_value"] == value and
      TitleAlias.normalize(mapping["scope_title"] || "") == scope_title
  end

  defp matches_value?(_mapping, %{source: source, namespace: namespace})
       when is_binary(source) or is_binary(namespace),
       do: false

  defp matches_value?(mapping, %{scheme: scheme, canonical_value: value}) do
    identity = mapping["identity"]
    schemes = EpisodeNumbering.grab_schemes(:anime, scheme)

    identity["scheme"] in schemes and identity["canonical_value"] == value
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

  defp atom_identity(identity) do
    %{
      source: identity["source"],
      scheme: identity["scheme"],
      namespace: identity["namespace"],
      canonical_value: identity["canonical_value"]
    }
  end

  # The frozen snapshot is the authority for what this grab reserved: if the live episode rows
  # have diverged from it mid-flight (series-tree deletion cascade, renumber cleanup), the whole
  # batch holds rather than importing the survivors — checking files only against the live set
  # would quietly accept a partial grab whenever the shrink left exactly the files that still
  # map (PR #137 review; generalizes issue #126 beyond the lone-file inference path).
  defp validate(state, authoritative, reserved_episode_ids) do
    reserved = MapSet.new(reserved_episode_ids || [])
    unresolved = Enum.filter(state.files, &(&1.episode_ids == [] and not &1.ignored))

    cond do
      not MapSet.equal?(reserved, authoritative) ->
        diverged =
          reserved
          |> MapSet.symmetric_difference(authoritative)
          |> MapSet.to_list()
          |> Enum.sort()

        {:error, state, issue("reserved_set_divergence", [], diverged)}

      unresolved != [] ->
        paths = Enum.map(unresolved, & &1.relative_path) |> Enum.sort()
        candidates = unresolved |> Enum.flat_map(&candidate_ids/1) |> Enum.uniq() |> Enum.sort()
        {:error, state, issue("unresolved_file", paths, candidates)}

      outside = outside_ids(state.files, authoritative) ->
        paths = paths_assigning(state.files, outside)
        {:error, state, issue("outside_authoritative_set", paths, outside)}

      duplicates = duplicate_ids(state.files) ->
        paths = paths_assigning(state.files, duplicates)
        {:error, state, issue("duplicate_episode_assignment", paths, duplicates)}

      missing = missing_ids(state.files, authoritative) ->
        {:error, state, issue("missing_episode_assignment", [], missing)}

      true ->
        {:ok, state}
    end
  end

  defp outside_ids(files, authoritative) do
    outside =
      files
      |> assigned_ids()
      |> MapSet.difference(authoritative)
      |> MapSet.to_list()
      |> Enum.sort()

    if outside == [], do: nil, else: outside
  end

  defp duplicate_ids(files) do
    duplicates =
      files
      |> Enum.reject(& &1.ignored)
      |> Enum.flat_map(fn file -> Enum.uniq(file.episode_ids) end)
      |> Enum.frequencies()
      |> Enum.filter(fn {_id, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    if duplicates == [], do: nil, else: duplicates
  end

  defp missing_ids(files, authoritative) do
    missing =
      authoritative
      |> MapSet.difference(assigned_ids(files))
      |> MapSet.to_list()
      |> Enum.sort()

    if missing == [], do: nil, else: missing
  end

  defp assigned_ids(files) do
    files
    |> Enum.reject(& &1.ignored)
    |> Enum.flat_map(& &1.episode_ids)
    |> MapSet.new()
  end

  defp paths_assigning(files, episode_ids) do
    ids = MapSet.new(episode_ids)

    files
    |> Enum.filter(fn file ->
      not MapSet.disjoint?(MapSet.new(file.episode_ids), ids)
    end)
    |> Enum.map(& &1.relative_path)
    |> Enum.sort()
  end

  defp candidate_ids(%{evidence: %{resolution: :ambiguous, resolutions: resolutions}}) do
    resolutions
    |> Enum.flat_map(&Map.get(&1, :candidates, []))
    |> List.flatten()
  end

  defp candidate_ids(_file), do: []

  defp issue(reason, paths, candidate_ids) do
    %{
      "version" => 1,
      "reason" => reason,
      "relative_paths" => paths,
      "candidate_episode_ids" => candidate_ids
    }
  end

  defp result({:ok, state}) do
    files = Enum.sort_by(state.files, & &1.relative_path)

    assignments =
      files
      |> Enum.reject(& &1.ignored)
      |> Enum.map(&Map.take(&1, [:relative_path, :episode_ids]))

    {:ok, %{decisions: decisions(files), assignments: assignments}}
  end

  defp result({:error, state, issue}) do
    files = Enum.sort_by(state.files, & &1.relative_path)
    {:needs_mapping, %{decisions: decisions(files), issue: issue}}
  end

  defp decisions(files) do
    %{
      "version" => 1,
      "files" => Enum.map(files, &json_decision/1)
    }
  end

  defp json_decision(file) do
    %{
      "relative_path" => file.relative_path,
      "size" => file.identity.size,
      "major_device" => file.identity.major_device,
      "inode" => file.identity.inode,
      "mtime" => file.identity.mtime,
      "parsed" => json_safe(file.parsed),
      "episode_ids" => file.episode_ids,
      "source" => Atom.to_string(file.source),
      "ignored" => file.ignored,
      "evidence" => json_safe(file.evidence)
    }
  end

  defp json_safe(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {to_string(key), json_safe(item)} end)
  end

  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)
  defp json_safe(nil), do: nil
  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(value), do: value
end
