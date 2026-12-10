defmodule Cinder.Acquisition.AnimeParser do
  @moduledoc """
  Parses anime release coordinates without changing the standard TV parser.

  Bare absolute coordinates are accepted only after a known Unicode title.
  Typed specials remain unresolved until Catalog supplies an explicit mapping.

  An alias in the context's `titles` that is no scene title counts as the series' own name
  (#1958). A bare number the parser accepts after it is an absolute episode of the series. In a
  context with `read_season_one_range: true`, a range the parser accepts after Nyaa.si's
  inserted `S01` is season 1's. So under the titles "Monogatari" and "Nisemonogatari", with no
  scene title, "[X] Nisemonogatari - 01 ~ 11" reads absolute 1 to 11 and
  "[X] Nisemonogatari S01 - 01 ~ 11" reads S01E01 to S01E11, though Nisemonogatari is a later
  arc. The context gives each alias as a bare string, so the parser cannot tell an arc name from
  a translated name of the whole series. In that context, "[X] Shingeki no Kyojin S01 - 01 ~ 25"
  reads S01E01 to S01E25 under the titles "Attack on Titan" and "Shingeki no Kyojin", and
  nothing under "Attack on Titan" alone. An arc alias gets its own numbering only as a scene title.
  `Cinder.Catalog.MediaProfiles` makes an alias a scene title when a subgroup of the series'
  scene numbering group carries the alias's name and that name points at one season. When the
  scene title is the matched title, a bare number the parser accepts after it is an episode of
  that season, and a range after its `S01` reads nothing.

  Two decisions cover a name with no episode number (#1952). In a context with
  `read_season_one_range: true`, `<title> S01` reads as every season 1 episode the context's
  `season_one_episodes` lists, for any series, within the limits the comment on
  `season_one_batch_coordinates/3` gives; `S02` or a later season token reads nothing. A name
  with no season token and no episode number, such as "[X] Cowboy Bebop (BD 1080p)", reads
  nothing, for a single-season series too: a movie, a soundtrack, an artbook and a whole-series
  batch can all have that name.
  """

  alias Cinder.Catalog.TitleAlias

  @max_range 100

  def parse(title, %{kind: :movie}) when is_binary(title) do
    title = sanitize(title)
    %{coordinates: [], role: :story, group: prefix_group(title)}
  end

  def parse(title, %{kind: :series} = context) when is_binary(title) do
    title = sanitize(title)
    folded = fold_ascii_digits(title)

    folded
    |> parse_series(context)
    |> mark_other_digit_coordinate(folded, context)
    |> Map.put(:group, prefix_group(title))
  end

  def parse(_title, _context), do: %{coordinates: [], role: :unknown, group: nil}

  defp parse_series(title, context) do
    if extra?(title) do
      result([], :extra, title)
    else
      parse_series_result(title, context, standard_coordinates_for_title(title, context))
    end
  end

  # The parser reads ASCII digits only: every digit class below is `[0-9]`, which
  # `String.to_integer/1` reads (#2090), except the optional number after `NCOP`, `NCED` or
  # `TRAILER` in `extra?/1`, which reads no number. A digit that NFKC folds to ASCII, such as a
  # full-width `０１` or a mathematical `𝟎𝟏`, is folded to it first, so it reads the same on
  # every path, the typed-special and unscoped paths that read the whole name included. Outside
  # `extra?/1`, any other decimal digit, such as Arabic-Indic `١٩٩٨`, reads as a letter would: in
  # a year's place it is no year.
  #
  # In a coordinate's place it makes the whole name unreadable: the name gives no coordinate and
  # carries `invalid_coordinate: true`, which keeps `Cinder.Library.AnimePreflight` from guessing
  # a lone file's episode. Two more parses find that place. Each reads each run of such digits as
  # ASCII `1`s, in the name and in the context's titles alike, except a run of exactly four
  # between separators, which the first reads as `1111` and the second as a year. A run sits in a
  # coordinate's place when the first reads another result than the name does, unless the second
  # reads the name's result with a coordinate, as when the four-digit run is a year before the
  # coordinate or in the tail after it, or a date's year there ("(٢٠٢٤-٠١-٠١)"). So
  # "[X] Show - 01 [1080p] ١٩٩٨" reads absolute 1, while "[X] Show - 01 [1080p] ٠٢",
  # "[X] Show - ١٢٣٤" and "[X] Show S01E١٩٩٨" give no coordinate. A four-digit run with no
  # coordinate beside it sits in no year's place, so "[X] Show (١٩٩٨) [1080p]" carries the flag
  # too, where "[X] Show (1998) [1080p]" carries none.
  defp fold_ascii_digits(title) do
    Regex.replace(~r/[^\x{0}-\x{7F}]/u, title, fn char ->
      folded = String.normalize(char, :nfkc)
      if folded =~ ~r/\A[0-9]+\z/, do: folded, else: char
    end)
  end

  @other_digit_run ~r/(?<![\p{L}\p{N}])((?:(?![0-9])\p{Nd}){4})(?![\p{L}\p{N}])|(?:(?![0-9])\p{Nd})+/u

  defp mark_other_digit_coordinate(parsed, title, context) do
    if Regex.match?(@other_digit_run, title) and other_digit_coordinate?(parsed, title, context),
      do: Map.merge(parsed, %{coordinates: [], role: :unknown, invalid_coordinate: true}),
      else: parsed
  end

  defp other_digit_coordinate?(parsed, title, context) do
    outcome = parse_outcome(parsed)

    outcome != parse_outcome(stand_in_parse(title, context, "1111")) and
      not (outcome.coordinates != [] and
             outcome == parse_outcome(stand_in_parse(title, context, stand_in_year(context))))
  end

  # A year `year?/3` accepts that is not the series' own, so `own_year?/2` reads past none.
  defp stand_in_year(%{year: 1900}), do: "1901"
  defp stand_in_year(_context), do: "1900"

  defp stand_in_parse(title, context, four) do
    parse_series(stand_in_digits(title, four), stand_in_context(context, four))
  end

  defp parse_outcome(parsed),
    do: Map.take(parsed, [:coordinates, :role, :invalid_coordinate, :blocked_coordinate])

  defp stand_in_digits(title, four) when is_binary(title) do
    Regex.replace(@other_digit_run, title, fn
      run, "" -> String.duplicate("1", String.length(run))
      _year_place, _four_run -> four
    end)
  end

  defp stand_in_digits(value, _four), do: value

  defp stand_in_context(context, four) do
    stand_in = &stand_in_digits(&1, four)

    context
    |> Map.update(:titles, [], &Enum.map(&1, stand_in))
    |> Map.update(:blocked_titles, [], &Enum.map(&1, stand_in))
    |> Map.update(:scene_titles, [], &stand_in_scene_titles(&1, stand_in))
  end

  defp stand_in_scene_titles(scene_titles, stand_in) when is_list(scene_titles) do
    Enum.map(scene_titles, fn
      %{} = entry ->
        entry
        |> map_update_existing(:title, stand_in)
        |> map_update_existing("title", stand_in)

      entry ->
        entry
    end)
  end

  defp stand_in_scene_titles(scene_titles, _stand_in), do: scene_titles

  defp map_update_existing(entry, key, fun) do
    if Map.has_key?(entry, key), do: Map.update!(entry, key, fun), else: entry
  end

  defp parse_series_result(title, context, standard_coordinates) do
    typed_coordinates = typed_special(title)

    cond do
      standard_coordinates == :blocked ->
        invalid_coordinate_result(title)

      standard_coordinates && blocked_title_outranks_positive?(title, context) ->
        invalid_coordinate_result(title)

      standard_coordinates ->
        result(standard_coordinates, :story, title)

      blocked_title_match?(title, context) ->
        invalid_coordinate_result(title)

      typed_coordinates ->
        typed_special_result(title, context, typed_coordinates)

      true ->
        title
        |> relative_result(context)
        |> mark_invalid_coordinate_syntax(title, context)
    end
  end

  defp invalid_coordinate_result(title) do
    result([], :unknown, title)
    |> Map.put(:blocked_coordinate, true)
    |> Map.put(:invalid_coordinate, true)
  end

  defp malformed_coordinate_result(title) do
    result([], :unknown, title)
    |> Map.put(:invalid_coordinate, true)
  end

  defp blocked_title_match?(title, context) do
    blocked_match = title_remainder(title, Map.get(context, :blocked_titles, []))
    positive_match = title_remainder(title, positive_titles(context))

    case {blocked_match, positive_match} do
      {nil, _positive} ->
        false

      {{_, blocked_title}, nil} ->
        String.length(blocked_title) > 0

      {{_, blocked_title}, {_, positive_title}} ->
        String.length(blocked_title) >= String.length(positive_title)
    end
  end

  defp blocked_title_outranks_positive?(title, context) do
    blocked_match = title_remainder(title, Map.get(context, :blocked_titles, []))
    positive_match = title_remainder(title, positive_titles(context))

    case {blocked_match, positive_match} do
      {nil, _positive} ->
        false

      {{_, blocked_title}, nil} ->
        String.length(blocked_title) > 0

      {{_, blocked_title}, {_, positive_title}} ->
        String.length(blocked_title) > String.length(positive_title)
    end
  end

  defp positive_titles(context) do
    scene_titles =
      context
      |> Map.get(:scene_titles, [])
      |> Enum.flat_map(fn entry ->
        case scene_title(entry) do
          {title, _scope} -> [title]
          nil -> []
        end
      end)

    Map.get(context, :titles, []) ++ scene_titles
  end

  defp mark_invalid_coordinate_syntax(%{coordinates: []} = parsed, title, context) do
    cleaned = coordinate_fallback_tail(title, context)

    if coordinate_like_syntax?(cleaned) or absolute_coordinate_tokens(cleaned) != [],
      do: Map.put(parsed, :invalid_coordinate, true),
      else: parsed
  end

  defp mark_invalid_coordinate_syntax(parsed, _title, _context), do: parsed

  defp coordinate_fallback_tail(title, context) do
    tail =
      case title_remainder(title, positive_titles(context)) do
        {remainder, _matched_title} -> remainder
        nil -> title
      end

    tail
    |> strip_cinder_suffix()
    |> strip_terminal_extension()
    |> remove_checksum_metadata()
    |> remove_numeric_metadata(context)
  end

  defp strip_terminal_extension(title) do
    Regex.replace(~r/\.[a-z0-9]{1,10}$/iu, title, "")
  end

  defp coordinate_like_syntax?(title) do
    Regex.match?(~r/(?:S[0-9]+E[0-9]+|(?:^|[^\p{L}\p{N}])E[0-9]+)/iu, title) or
      Regex.match?(
        ~r/(?:^|[^\p{L}\p{N}])[0-9]{1,4}\s*[\p{P}\p{S}]\s*(?:S[0-9]+E[0-9]+|E?[0-9]{1,4})(?:\s*[\p{P}\p{S}]\s*(?:E?[0-9]{1,4}))?/iu,
        title
      )
  end

  defp typed_special_result(title, context, coordinates) do
    if malformed_coordinate_before_typed_special?(title, context),
      do: malformed_coordinate_result(title),
      else: result(coordinates, :unknown, title)
  end

  defp malformed_coordinate_before_typed_special?(title, context) do
    case typed_special_prefix(title) do
      prefix when is_binary(prefix) ->
        case title_remainder(prefix, positive_titles(context)) do
          {remainder, _matched_title} ->
            malformed_coordinate_tail_fragment?(remainder, context)

          nil ->
            malformed_unknown_title_prefix?(prefix, context)
        end

      nil ->
        false
    end
  end

  defp malformed_unknown_title_prefix?(prefix, context) do
    tail_without_checksums = remove_checksum_metadata(prefix)
    cleaned = remove_numeric_metadata(tail_without_checksums, context)

    attached_standard_coordinate?(tail_without_checksums) or over_width_coordinate?(cleaned) or
      later_standard_coordinate?(cleaned) or length(absolute_coordinate_tokens(cleaned)) > 1
  end

  defp typed_special_prefix(title) do
    regex = ~r/\b(?:OVA|OAD|ONA)\s*[-._ ]?\s*[0-9]+\b|\bRECAP\b|\bEPISODE\s*0\b/iu

    case Regex.run(regex, title, return: :index) do
      [{start, _length} | _captures] -> binary_part(title, 0, start)
      nil -> nil
    end
  end

  # A scoped alias is evidence, not unconditional precedence. Compare it with the same longest
  # canonical/alias match used by ordinary absolute parsing so a prefix such as "Foo" cannot
  # consume the numeric continuation in the longer canonical title "Foo 2" as a scene range.
  defp relative_result(title, context) do
    blocked_titles = Map.get(context, :blocked_titles, [])

    scene_match =
      scene_title_remainder(
        title,
        reject_blocked_scene_titles(Map.get(context, :scene_titles, []), blocked_titles)
      )

    generic_match = title_remainder(title, reject_blocked_titles(context.titles, blocked_titles))

    cond do
      prefer_scene_match?(scene_match, generic_match) ->
        scene_result(scene_match, context, title)

      generic_match ->
        {remainder, _known_title} = generic_match
        absolute_result(remainder, context, title)

      true ->
        result([], :unknown, title)
    end
  end

  defp reject_blocked_titles(titles, blocked_titles) do
    blocked = MapSet.new(Enum.map(blocked_titles, &TitleAlias.normalize/1))
    Enum.reject(titles, &MapSet.member?(blocked, TitleAlias.normalize(&1)))
  end

  defp reject_blocked_scene_titles(scene_titles, blocked_titles) do
    blocked = MapSet.new(Enum.map(blocked_titles, &TitleAlias.normalize/1))

    Enum.reject(scene_titles, fn scene_title ->
      scene_title = scene_title_field(scene_title, :title)
      is_binary(scene_title) and MapSet.member?(blocked, TitleAlias.normalize(scene_title))
    end)
  end

  defp prefer_scene_match?(
         {_scene_remainder, _scope, scene_title},
         {_generic_remainder, generic_title}
       ),
       do: String.length(scene_title) >= String.length(generic_title)

  defp prefer_scene_match?({_remainder, _scope, _scene_title}, nil), do: true
  defp prefer_scene_match?(_scene_match, _generic_match), do: false

  defp result(coordinates, role, title) do
    %{coordinates: coordinates, role: role, group: prefix_group(title)}
  end

  defp absolute_result(remainder, context, title) do
    case absolute_coordinates(remainder, context) do
      nil -> result([], :unknown, title)
      coordinates -> result(coordinates, :story, title)
    end
  end

  # A bare coordinate remains series-absolute unless Catalog has correlated the matched title to
  # one exact subgroup in the selected scene-numbering order. The explicit scene scope keeps arc
  # releases such as "Koyomimonogatari - 05" safe while preserving the generic absolute rule.
  defp scene_result({remainder, scope, _known_title}, context, title) do
    case absolute_coordinates(remainder, context) do
      nil ->
        result([], :unknown, title)

      [%{values: values}] ->
        scene_values = Enum.map(values, &standard_value(Integer.to_string(scope.season), &1))

        coordinate =
          coordinate("scene", scene_values)
          |> Map.merge(%{
            source: scope.source,
            namespace: scope.namespace,
            scope_title: scope.normalized_title
          })

        result([coordinate], :story, title)
    end
  end

  # Standard coordinates are recognized only in the remainder of the longest known title. Searching
  # the whole release lets a malformed relative chain such as "Arc 01-02-S11E03" escape its
  # scoped title and get reinterpreted as an unrelated unscoped scene coordinate.
  defp standard_coordinates_for_title(title, context) do
    generic_match = title_remainder(title, Map.get(context, :titles, []))
    scene_match = scene_title_remainder(title, Map.get(context, :scene_titles, []))

    {remainder, matched_title, scene_title_won?} =
      cond do
        prefer_scene_match?(scene_match, generic_match) ->
          {elem(scene_match, 0), elem(scene_match, 2), true}

        generic_match ->
          {elem(generic_match, 0), elem(generic_match, 1), false}

        true ->
          {nil, nil, false}
      end

    direct_only? = not is_nil(matched_title) and blocked_title?(matched_title, context)

    coordinates =
      standard_coordinates_for_match(title, remainder, direct_only?, context) ||
        season_one_coordinates(remainder, scene_title_won?, context)

    if direct_only? and is_nil(coordinates) and standard_coordinates(remainder, context, false),
      do: :blocked,
      else: coordinates
  end

  defp standard_coordinates_for_match(title, remainder, direct_only?, context)
       when is_binary(remainder) do
    case standard_coordinates(remainder, context, direct_only?) do
      nil when not direct_only? -> maybe_unscoped_standard_coordinates(title, context)
      coordinates -> coordinates
    end
  end

  defp standard_coordinates_for_match(title, _remainder, _direct_only?, context) do
    maybe_unscoped_standard_coordinates(title, context)
  end

  defp maybe_unscoped_standard_coordinates(title, context) do
    if Map.get(context, :allow_unscoped_standard, false),
      do: unscoped_standard_coordinates(title, context)
  end

  defp season_one_coordinates(remainder, scene_title_won?, context) do
    season_one_range_coordinates(remainder, scene_title_won?, context) ||
      season_one_batch_coordinates(remainder, scene_title_won?, context)
  end

  # Nyaa.si's definition can insert ` S01 ` after the title of a batch name, so
  # "Show - 01 ~ 26" can arrive as "Show S01  - 01 ~ 26" (#1951). This fallback reads such a
  # range as season 1's standard episodes, as #1951's triage decided: "Show S01 - 01 ~ 26" and
  # "Show S01 01-26" give S01E01 to S01E26. It reads only a range right after the `S01`, or
  # after the year the next paragraph allows, that follows a title which is no scene title, with
  # bounds of one to three digits, ascending and at most 100 wide, and with no later coordinate,
  # season token or typed special after it ("+ S02", "Recap"). It reads no `S02` or later
  # range, which can continue season 1's numbering. Only a context with
  # `read_season_one_range: true` reads it: the search's release titles do, and the import
  # preflight's frozen context does not, since it can keep an alias whose scene scope it dropped.
  #
  # The range reads past the series' own year (`own_year?/2`, as before a bare absolute number,
  # #1138) and past no other year, between the title and `S01` written `(1998)`, `[1998]` or bare
  # `1998`, or between `S01` and the range written `(1998)` or `[1998]` only (#1959). Nyaa.si's
  # rewrite can turn "[X] Show (1998) - 01 ~ 26" into "[X] Show S01 (1998) - 01 ~ 26" and
  # "[X] Show 1998 - 01 ~ 26" into "[X] Show 1998 S01  - 01 ~ 26", and each name of a pair reads
  # episodes 1 to 26. It reads past one year only, since "Show (1998) (1998) - 01 ~ 26" reads
  # nothing. A series with no year reads past no year, and a bare year after `S01` sits where a
  # range bound goes ("S01 2019-2020"). The year and the bounds are ASCII digits, which
  # `String.to_integer/1` reads. Only separators and the year's brackets may sit between the
  # title and `S01`, so no word of an omitted longer alias does under a blocked title, as
  # `strip_year_before_standard/3` keeps before `S01E01`.
  defp season_one_range_coordinates(
         remainder,
         false = _scene_title_won?,
         %{read_season_one_range: true} = context
       )
       when is_binary(remainder) do
    case Regex.run(season_one_range_pattern(), remainder) do
      [matched, year_before, year_after, first, last] ->
        if season_one_range_years?(year_before, year_after, context) and
             not malformed_coordinate_tail?(remainder, matched, context) and
             not season_one_range_tail_refused?(remainder, matched),
           do: same_season_coordinates("1", first, last)

      nil ->
        nil
    end
  end

  defp season_one_range_coordinates(_remainder, _scene_title_won?, _context), do: nil

  defp season_one_range_pattern,
    do:
      ~r/^[\s._\-–—]*(?:(?|\(\s*([0-9]{4})\s*\)[\s._\-–—]*|\[\s*([0-9]{4})\s*\][\s._\-–—]*|([0-9]{4})[\s._\-–—]+))?S01\s+(?:(?|\(\s*([0-9]{4})\s*\)|\[\s*([0-9]{4})\s*\])[\s._\-–—]*)?(?:[-–—]\s+)?([0-9]{1,3})\s*[-–—~〜～]\s*([0-9]{1,3})(?![\p{L}\p{N}])/iu

  defp season_one_range_years?("", "", _context), do: true
  defp season_one_range_years?(year, "", context), do: own_year?(year, context)
  defp season_one_range_years?("", year, context), do: own_year?(year, context)
  defp season_one_range_years?(_year_before, _year_after, _context), do: false

  defp season_one_range_tail_refused?(remainder, matched) do
    tail = tail_after(remainder, matched)

    Regex.match?(~r/(?<![\p{L}\p{N}])S[0-9]{1,3}(?![\p{L}\p{N}])/iu, tail) or
      typed_special(tail) != nil
  end

  # With its Sonarr-compatibility option on, Nyaa.si's definition can also insert ` S01 ` into a
  # whole-season batch name that holds no episode number, so "[X] Show (BD 1080p)" can arrive as
  # "[X] Show S01 (BD 1080p)" (#1952). It inserts it only into an anime-category name with no
  # season token, no ` - 01 [` episode token and no `Movie`, `Movies`, `OVA` or `OAV` word, so a
  # movie named "[X] Show (Subtitle)" can arrive as "[X] Show S01 (Subtitle)". This fallback reads
  # such a name as every season 1 episode in `season_one_episodes`, the episode numbers of the
  # series' season 1 that `Cinder.Acquisition.Anime` puts in the release-title context, as
  # #1952's triage decided. The `S01` follows a title which is no scene title, with only
  # separators between them, and may be followed by the series' own year in brackets
  # (`S01 (1998)`, from "[X] Show (1998) (BD 1080p)"); a year before the `S01` reads nothing, as
  # the triage decided. It reads nothing when the list is empty or longer than 100, or when any
  # of these follows the `S01`: another coordinate, a season token, a typed special, a
  # four-digit number such as a year (`S01 2019-2020`), a part of the season (`Part 1`, `Vol.2`,
  # `Batch 001`, `Cour II`, `Part Two`, `2nd Part`, but not `Batch 1080p`), one episode (`EP05`,
  # `第05話`), a later season, several seasons or a half of one named in words (`2nd Season`,
  # `Season II`, `Season I+II`, `Seasons`, `1st Cour`, but not `1st Season`), or one of the words
  # `Movie`, `Movies`, `Film`, `Films`, `Gekijouban`, `OVA`, `OVAs`, `OAV`, `OAVs`, `OAD`, `OADs`,
  # `ONA`, `ONAs`, `Special`, `Specials`, `OST`, `Soundtrack` and `Soundtracks`. The import
  # preflight's frozen context carries neither `read_season_one_range` nor the list, so it never
  # reads it.
  defp season_one_batch_coordinates(
         remainder,
         false = _scene_title_won?,
         %{read_season_one_range: true, season_one_episodes: episodes} = context
       )
       when is_binary(remainder) and is_list(episodes) and episodes != [] and
              length(episodes) <= @max_range do
    with [matched | year] <- Regex.run(season_one_batch_pattern(), remainder),
         true <- Enum.all?(episodes, &(is_integer(&1) and &1 >= 0)),
         true <- season_one_batch_read?(remainder, matched, year, context) do
      values = Enum.map(episodes, &standard_value("1", Integer.to_string(&1)))
      [coordinate("standard", values)]
    else
      _refused -> nil
    end
  end

  defp season_one_batch_coordinates(_remainder, _scene_title_won?, _context), do: nil

  defp season_one_batch_read?(remainder, matched, year, context) do
    season_one_batch_year?(year, context) and
      not malformed_coordinate_tail?(remainder, matched, context) and
      not season_one_range_tail_refused?(remainder, matched) and
      not season_one_batch_tail_refused?(remainder, matched)
  end

  defp season_one_batch_pattern,
    do: ~r/^[\s._\-–—]*S01(?![\p{L}\p{N}])(?:\s+(?|\(\s*([0-9]{4})\s*\)|\[\s*([0-9]{4})\s*\]))?/iu

  defp season_one_batch_year?([], _context), do: true
  defp season_one_batch_year?([year], context), do: own_year?(year, context)

  # `malformed_coordinate_tail?/3` reads a year, `Part 1`, `Vol.2`, `Disc 1` and `Batch 01` as
  # metadata and no `EP05` or `第05話` as a coordinate, so "S01 2019-2020", "S01 Part 1",
  # "S01 EP05" and "S01 (2nd Season)" each pass it.
  defp season_one_batch_tail_refused?(remainder, matched) do
    tail = tail_after(remainder, matched)
    Enum.any?(season_one_batch_tail_refusals(), &Regex.match?(&1, tail))
  end

  defp season_one_batch_tail_refusals,
    do: [
      ~r/(?<![\p{L}\p{N}])[0-9]{4}(?![\p{L}\p{N}])/u,
      ~r/(?<![\p{L}\p{N}])(?:movies?|films?|gekijouban|ovas?|oavs?|oads?|onas?|specials?|ost|soundtracks?)(?![\p{L}\p{N}])/iu,
      # A part of the season: `Part 1`, `Vol.2`, `Batch 001`, `Cour II`, `Part XI`, `Part Two`. A
      # resolution such as `Batch 1080p`, `Batch 480i` or `Batch 960x720` is no part.
      ~r/(?<![\p{L}\p{N}])(?:vol(?:ume)?|disc|disk|part|cour|batch)[\s._-]*(?:[0-9]{1,3}(?![0-9pix])|(?:x{0,2}(?:i{1,3}|iv|vi{0,3}|ix)|x{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?![\p{L}\p{N}]))/iu,
      # One episode: `EP05`, `Ep.05`, `第05話`, but no resolution such as `EP 1080p` or `EP 480i`.
      ~r/(?<![\p{L}\p{N}])ep\.?\s*[0-9]{1,4}(?![0-9pix])|第\s*[0-9]+\s*[话話集]/iu,
      # A later season named in words, or several: `2nd Season`, `The Final Season`, `Season Two`,
      # `Season II`, `Seasons One and Two`.
      ~r/(?<![\p{L}\p{N}])(?:(?!1st)[0-9]+(?:st|nd|rd|th)|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|last|final)[\s._-]+season/iu,
      ~r/(?<![\p{L}\p{N}])season[\s._-]+(?:two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|x{0,2}(?:i{2,3}|iv|vi{0,3}|ix)|x{1,2}i?)(?![\p{L}\p{N}])/iu,
      ~r/(?<![\p{L}\p{N}])seasons(?![\p{L}\p{N}])/iu,
      ~r/(?<![\p{L}\p{N}])season[\s._-]+(?:i|one)[\s._-]*(?:\+|&|and|-|–|—|~|〜|・|\||,|\/|to|thru|through|plus)[\s._-]*(?:(?:[2-9]|1[0-2]|ten)(?![\s._-]*bit|\.[0-9](?![0-9]))|two|three|four|five|six|seven|eight|nine|eleven|twelve|x{0,2}(?:i{2,3}|iv|vi{0,3}|ix)|x{1,2}i?)(?![\p{L}\p{N}])/iu,
      # A half or a part of a season named by its order: `1st Cour`, `Second Cour`, `2nd Part`.
      ~r/(?<![\p{L}\p{N}])(?:[0-9]+(?:st|nd|rd|th)|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|last|final)[\s._-]+(?:cour|part)(?![\p{L}\p{N}])/iu
    ]

  # What follows `matched`, the anchored match at the start of `remainder`.
  defp tail_after(remainder, matched) do
    tail_start = byte_size(matched)
    binary_part(remainder, tail_start, byte_size(remainder) - tail_start)
  end

  defp unscoped_standard_coordinates(title, context) do
    case Regex.run(~r/(?<![\p{L}\p{N}])S[0-9]{1,3}E[0-9]{1,4}/iu, title, return: :index) do
      [{start, _length}] ->
        prefix = binary_part(title, 0, start)

        unless unsafe_unscoped_prefix?(prefix, context) do
          standard_coordinates(
            binary_part(title, start, byte_size(title) - start),
            context,
            false
          )
        end

      _no_coordinate ->
        nil
    end
  end

  defp unsafe_unscoped_prefix?(prefix, context) do
    malformed_unknown_title_prefix?(prefix, context)
  end

  defp blocked_title?(title, context) do
    normalized = TitleAlias.normalize(title)

    context
    |> Map.get(:blocked_titles, [])
    |> Enum.any?(&(TitleAlias.normalize(&1) == normalized))
  end

  # Range separators accept the ASCII hyphen plus the wave-dash variants (~ 〜 ～) used by
  # CJK-origin uploaders, e.g. a Nyaa batch range written 总第67~77 (A5 dogfood F3, issue #106).
  defp standard_coordinates(remainder, context, direct_only?) do
    remainder = strip_year_before_standard(remainder, context, direct_only?)

    case Regex.run(standard_coordinate_pattern(direct_only?), remainder) do
      nil ->
        nil

      [matched | captures] ->
        unless malformed_coordinate_tail?(remainder, matched, context),
          do: standard_coordinate_captures(captures)
    end
  end

  # A year token between the matched title and the first coordinate is metadata, as it is after
  # the coordinate (#1132). The title guards (#871 in the search, #699 in the release judge)
  # decide whether that year names another series. Under a blocked title (`direct_only?`) the
  # coordinate has to follow the title directly, so only separators, and brackets or parentheses
  # around the year, may sit between them: the words of an omitted longer alias can come before
  # the year ("Foo - The Arc (2021) S01E02"), and that coordinate cannot be read as the series'.
  defp strip_year_before_standard(remainder, context, direct_only?) do
    Regex.replace(year_before_standard_pattern(direct_only?), remainder, fn matched, year ->
      if year_token?(year, context), do: "", else: matched
    end)
  end

  defp year_before_standard_pattern(false),
    do: ~r/^[^0-9]*?([0-9]{4})[^0-9]*?(?=(?<![\p{L}\p{N}])S[0-9]{1,3}E[0-9]{1,4})/iu

  defp year_before_standard_pattern(true),
    do:
      ~r/^[\s._\-–—]*(?|\(\s*([0-9]{4})\s*\)|\[\s*([0-9]{4})\s*\]|([0-9]{4}))[\s._\-–—]*(?=(?<![\p{L}\p{N}])S[0-9]{1,3}E[0-9]{1,4})/iu

  # Before a bare absolute number, only the series' own year is metadata (#1138). A later season
  # can be released under the series' title with its own premiere year and restart its numbering,
  # so "Show (2017) - 01" for a 2016 series is not read as the series' episode 1. A series with no
  # year reads past none. Only separators, and brackets or parentheses around the year, may sit
  # between the title and the number. A bare year joined to the next number by one dot or hyphen
  # reads as a year-month date, so "Show.2020.01" keeps no coordinate.
  defp strip_year_before_absolute(remainder, context) do
    Regex.replace(
      ~r/^[\s._\-–—]*(?|\(\s*([0-9]{4})\s*\)|\[\s*([0-9]{4})\s*\]|([0-9]{4})(?![.-]?[0-9]))[\s._\-–—]*(?=(?:总?第\s*)?[0-9])/u,
      remainder,
      fn matched, year -> if own_year?(year, context), do: "", else: matched end
    )
  end

  defp own_year?(value, %{year: year}) when is_integer(year), do: String.to_integer(value) == year
  defp own_year?(_value, _context), do: false

  defp year_token?(value, context), do: year?(String.to_integer(value), value, context)

  defp standard_coordinate_pattern(true),
    do:
      ~r/^\s*(?:[-–—._]\s*)?S([0-9]{1,3})E([0-9]{1,4})(?:\s*[-~〜～]\s*(?:S([0-9]{1,3})E([0-9]{1,4})|E?([0-9]{1,4})\b))?/iu

  defp standard_coordinate_pattern(false),
    do:
      ~r/^[^0-9]*?(?<![\p{L}\p{N}])S([0-9]{1,3})E([0-9]{1,4})(?:\s*[-~〜～]\s*(?:S([0-9]{1,3})E([0-9]{1,4})|E?([0-9]{1,4})\b))?/iu

  defp standard_coordinate_captures([season, episode, "", "", tail_episode]),
    do: same_season_coordinates(season, episode, tail_episode)

  defp standard_coordinate_captures([season, episode, end_season, end_episode]) do
    start_season = String.to_integer(season)
    finish_season = String.to_integer(end_season)

    start_episode = String.to_integer(episode)
    finish_episode = String.to_integer(end_episode)

    cond do
      finish_season == start_season ->
        same_season_coordinates(season, episode, end_episode)

      finish_season == start_season + 1 and start_episode <= @max_range and
          finish_episode <= @max_range ->
        values = [standard_value(season, episode), standard_value(end_season, end_episode)]
        [coordinate("standard", values)]

      true ->
        nil
    end
  end

  defp standard_coordinate_captures([season, episode]),
    do: [coordinate("standard", [standard_value(season, episode)])]

  # Same-season shorthand tail ("-E12" or "-12"): expand to the full episode range only when it
  # is a sane ascending span. Once explicit range syntax is recognized, a descending or oversized
  # tail must fail closed instead of silently reserving only the leading episode.
  defp same_season_coordinates(season, start_episode, end_episode) do
    start_number = String.to_integer(start_episode)
    end_number = String.to_integer(end_episode)
    width = end_number - start_number + 1

    if end_number > start_number and width <= @max_range do
      values = Enum.map(start_number..end_number, &standard_value(season, Integer.to_string(&1)))
      [coordinate("standard", values)]
    else
      nil
    end
  end

  defp standard_value(season, episode) do
    "S#{pad_number(season, 2)}E#{pad_number(episode, 2)}"
  end

  defp pad_number(value, width) do
    value
    |> String.to_integer()
    |> Integer.to_string()
    |> String.pad_leading(width, "0")
  end

  defp typed_special(title) do
    cond do
      captures = Regex.run(~r/\b(OVA|OAD|ONA)\s*[-._ ]?\s*([0-9]+)\b/iu, title) ->
        [_match, type, number] = captures
        [coordinate("typed_special", ["#{String.upcase(type)}:#{String.to_integer(number)}"])]

      Regex.match?(~r/\bRECAP\b/iu, title) ->
        [coordinate("typed_special", ["RECAP"])]

      captures = Regex.run(~r/\bEPISODE\s*0\b/iu, title) ->
        [_match] = captures
        [coordinate("typed_special", ["EPISODE:0"])]

      true ->
        nil
    end
  end

  # Absolute range separators also accept en/em dashes used in human-written arc batch titles,
  # plus the CJK wave-dash variants (~ 〜 ～), e.g. 总第67~77.
  defp absolute_coordinates(remainder, context) do
    remainder = strip_year_before_absolute(remainder, context)

    case Regex.run(
           ~r/^\s*(?:[-–—._]\s*)?(?:总?第\s*)?([0-9]{1,6})(?:\s*[-–—~〜～]\s*([0-9]{1,6}))?(?:v[0-9]+)?[话集]?(?:\b|$)/iu,
           remainder
         ) do
      [matched, value] ->
        unless malformed_coordinate_tail?(remainder, matched, context),
          do: absolute_scalar(value, context)

      [matched, first, last] ->
        unless malformed_coordinate_tail?(remainder, matched, context),
          do: absolute_range(first, last, context)

      _ ->
        nil
    end
  end

  # Every caller uses an anchored coordinate regex, so the returned match is always the exact
  # prefix whose tail must be validated. Using a second binary search here can select an identical
  # earlier token and validate the wrong suffix.
  defp malformed_coordinate_tail?(text, matched, context) do
    tail_start = byte_size(matched)

    tail =
      text
      |> binary_part(tail_start, byte_size(text) - tail_start)
      |> strip_cinder_suffix()

    malformed_coordinate_tail_fragment?(tail, context)
  end

  defp strip_cinder_suffix(tail) do
    Regex.replace(
      ~r/\.cinder-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?:\.[a-z0-9]{1,10})?$/iu,
      tail,
      ""
    )
  end

  # Examine the remaining suffix as tokens. Known release metadata is removed first; any remaining
  # standard coordinate or standalone number is a second coordinate and invalidates the prefix.
  defp malformed_coordinate_tail_fragment?(tail, context) do
    tail_without_checksums = remove_checksum_metadata(tail)
    cleaned = remove_numeric_metadata(tail_without_checksums, context)

    attached_standard_coordinate?(tail_without_checksums) or over_width_coordinate?(cleaned) or
      later_standard_coordinate?(cleaned) or later_absolute_coordinate?(cleaned)
  end

  # A later coordinate remains coordinate evidence even when it is glued to a metadata token.
  # Isolated eight-digit hexadecimal checksums are removed before this detector runs.
  defp attached_standard_coordinate?(tail) do
    Regex.match?(~r/[\p{L}\p{N}]S[0-9]{1,3}E[0-9]{1,4}/iu, tail) or
      Regex.match?(~r/[\p{L}\p{N}._-]+?E[0-9]{1,4}/iu, tail)
  end

  defp remove_checksum_metadata(tail) do
    Regex.replace(
      ~r/(?<![\p{L}\p{N}])(?:[0-9a-f]{8}|[0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64})(?![\p{L}\p{N}])/iu,
      tail,
      " "
    )
  end

  defp remove_numeric_metadata(tail, context) do
    patterns = [
      ~r/(?<![0-9.-])(?:19|20)[0-9]{2}[.-][0-9]{1,2}[.-][0-9]{1,2}(?![0-9.-])/u,
      ~r/(?<![0-9.-])(?:19|20)[0-9]{2}[.-][0-9]{1,2}(?![0-9.-])/u,
      ~r/(?<![\p{L}\p{N}])batch[\s._-]*[0-9]{1,3}(?![0-9])/iu,
      ~r/(?<![\p{L}\p{N}])[0-9]{1,2}\s*(?:audio\s*)?tracks?\b/iu,
      ~r/(?<![\p{L}\p{N}])[0-9]{1,3}\s*(?:subs?|subtitles?)\b/iu,
      ~r/(?<![\p{L}\p{N}])(?:vol(?:ume)?|disc|disk|part)[\s._-]*[0-9]{1,3}(?![0-9])/iu,
      ~r/\b(?:x26[45]|h[\s._-]?26[45])\b/iu,
      ~r/\b[0-9]{1,2}\s*[- ]?\s*bit\b/iu,
      ~r/\b[0-9]{1,3}(?:\.[0-9]+)?\s*fps\b/iu,
      ~r/\b[0-9]{1,2}(?:\.[0-9]+)?\s*ch\b/iu,
      ~r/\b(?:DDP?|AAC|E?AC-?3|DTS(?:-?HD)?|TRUEHD|ATMOS)\s*[0-9](?:\.[0-9]+){1,2}\b/iu,
      ~r/(?<![0-9.])[1-9](?:\.[0-9]+){1,2}(?![0-9.])/u,
      ~r/\b[0-9]{3,4}[pi]\b/iu
    ]

    cleaned = Enum.reduce(patterns, tail, &Regex.replace(&1, &2, " "))
    remove_year_metadata(cleaned, context)
  end

  defp remove_year_metadata(tail, context) do
    Regex.replace(~r/(?<![0-9])[0-9]{4}(?![0-9])/u, tail, fn value ->
      number = String.to_integer(value)
      if year?(number, value, context), do: " ", else: value
    end)
  end

  defp over_width_coordinate?(tail) do
    Regex.match?(
      ~r/(?:^|[^\p{L}\p{N}])(?:S[0-9]{4,}E[0-9]+|S[0-9]+E[0-9]{5,}|E[0-9]{5,})/iu,
      tail
    )
  end

  defp later_standard_coordinate?(tail) do
    Regex.match?(~r/(?:^|[^\p{L}\p{N}])(?:S[0-9]{1,3}E|E)[0-9]{1,4}/iu, tail)
  end

  defp later_absolute_coordinate?(tail), do: absolute_coordinate_tokens(tail) != []

  defp absolute_coordinate_tokens(tail) do
    Regex.scan(
      ~r/(?:^|[^\p{L}\p{N}])(?:总?第\s*)?[0-9]{1,6}(?:v[0-9]+)?[话集]?(?=$|[^\p{L}\p{N}])/iu,
      tail
    )
  end

  defp absolute_scalar(value, context) do
    number = String.to_integer(value)

    if year?(number, value, context) do
      nil
    else
      [coordinate("absolute", [Integer.to_string(number)])]
    end
  end

  defp absolute_range(first, last, context) do
    first_number = String.to_integer(first)
    last_number = String.to_integer(last)
    width = last_number - first_number + 1

    if year?(first_number, first, context) or year?(last_number, last, context) or width < 1 or
         width > @max_range do
      nil
    else
      values = Enum.map(first_number..last_number, &Integer.to_string/1)
      [coordinate("absolute", values)]
    end
  end

  defp year?(number, value, context) do
    String.length(value) == 4 and
      (number in 1900..(Date.utc_today().year + 1) or number == context.year)
  end

  defp coordinate(scheme, values), do: %{scheme: scheme, values: values}

  defp extra?(title) do
    Regex.match?(
      ~r/(?:^|[\s._\-\[\]()])(?:NCOP|NCED|TRAILER)(?:\s*\d+)?(?:$|[\s._\-\[\]()])/iu,
      title
    )
  end

  defp title_remainder(title, titles) do
    normalized_title = title |> strip_group() |> TitleAlias.normalize()

    titles
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&TitleAlias.normalize/1)
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.find_value(fn known_title ->
      case matching_remainder(normalized_title, known_title) do
        nil -> nil
        remainder -> {remainder, known_title}
      end
    end)
  end

  defp scene_title_remainder(title, scene_titles) when is_list(scene_titles) do
    normalized_title = title |> strip_group() |> TitleAlias.normalize()

    scene_titles
    |> Enum.map(&scene_title/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn {known_title, _scope} -> String.length(known_title) end, :desc)
    |> Enum.find_value(fn {known_title, scope} ->
      case matching_remainder(normalized_title, known_title) do
        nil -> nil
        remainder -> {remainder, scope, known_title}
      end
    end)
  end

  defp scene_title_remainder(_title, _scene_titles), do: nil

  defp scene_title(scene_title) when is_map(scene_title) do
    title = scene_title_field(scene_title, :title)
    season = scene_title_field(scene_title, :season)
    source = scene_title_field(scene_title, :source)
    namespace = scene_title_field(scene_title, :namespace)

    if valid_title_and_season?(title, season) and present_string?(source) and
         present_string?(namespace) do
      scope = %{
        season: season,
        source: source,
        namespace: namespace,
        normalized_title: TitleAlias.normalize(title)
      }

      {scope.normalized_title, scope}
    end
  end

  defp scene_title(_scene_title), do: nil

  defp scene_title_field(scene_title, key),
    do: Map.get(scene_title, key) || Map.get(scene_title, Atom.to_string(key))

  defp valid_title_and_season?(title, season),
    do: is_binary(title) and is_integer(season) and season >= 0

  defp present_string?(value), do: is_binary(value) and value != ""

  defp matching_remainder(title, known_title) do
    if String.starts_with?(canonicalize_separators(title), canonicalize_separators(known_title)) do
      {_prefix, remainder} = String.split_at(title, String.length(known_title))
      if legal_title_boundary?(remainder), do: remainder
    end
  end

  # Scene releases are commonly dot/underscore-separated ("Puella.Magi.Madoka.Magica...") while
  # the known title from TMDB/TVDB is space-separated; canonicalize both (downcase, then map each
  # separator character 1:1 to a space, never collapsing runs) before comparing, so the prefix
  # match lines up while the *returned* remainder keeps its original punctuation for downstream
  # coordinate parsing (#450). `TitleAlias.normalize/1` itself is untouched — its ~15 other call
  # sites compare two already-clean stored titles and rely on its current, non-canonicalizing
  # semantics.
  defp canonicalize_separators(title),
    do: title |> String.downcase() |> String.replace(~r/[._-]/u, " ")

  defp legal_title_boundary?(""), do: true
  defp legal_title_boundary?(remainder), do: Regex.match?(~r/^[\s._\-–—(]/u, remainder)

  defp prefix_group(title) do
    case Regex.run(~r/^\s*\[([^\]\r\n]+)\]\s*/u, title, capture: :all_but_first) do
      [group] -> String.trim(group)
      _ -> nil
    end
  end

  defp strip_group(title), do: Regex.replace(~r/^\s*\[[^\]\r\n]+\]\s*/u, title, "")

  # `/u`-flagged regexes make `:re.run` raise ArgumentError on invalid-UTF-8 subjects, and an
  # indexer aggregates trackers with inconsistent encodings — a single garbled title must not
  # raise and stall that title's whole search pass (#451). Scrub to valid UTF-8 once, up front.
  # Public: `Cinder.Acquisition.Anime` reuses this to sanitize a release title before running it
  # through its own `/u`-flagged title/year guard regexes, rather than duplicating the scrub.
  def sanitize(title) do
    if String.valid?(title), do: title, else: scrub_utf8(title, [])
  end

  defp scrub_utf8(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp scrub_utf8(binary, acc) do
    case :unicode.characters_to_binary(binary, :utf8, :utf8) do
      valid when is_binary(valid) -> scrub_utf8(<<>>, [valid | acc])
      {:error, valid, <<_bad, rest::binary>>} -> scrub_utf8(rest, [valid | acc])
      {:error, valid, <<>>} -> scrub_utf8(<<>>, [valid | acc])
      {:incomplete, valid, _incomplete} -> scrub_utf8(<<>>, [valid | acc])
    end
  end
end
