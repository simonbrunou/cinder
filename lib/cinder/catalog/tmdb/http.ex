defmodule Cinder.Catalog.TMDB.HTTP do
  @moduledoc """
  Real `Cinder.Catalog.TMDB` impl, backed by `Req`.

  Reads `base_url`, `token` (v4 bearer) and optional `req_options` from
  `config :cinder, #{inspect(__MODULE__)}` at runtime. Returns normalized maps for both
  movies (`%{tmdb_id, title, year, poster_path, imdb_id, original_language}`; search results
  carry `imdb_id: nil`) and TV (see the `Cinder.Catalog.TMDB` callback docs).
  """
  @behaviour Cinder.Catalog.TMDB

  alias Cinder.HTTPPolicy
  alias Cinder.Locales
  alias Cinder.Util

  @default_base_url "https://api.themoviedb.org"
  @max_response_bytes 4 * 1024 * 1024
  @max_person_credits 60
  @max_cast 10
  @tmdb_tags %{"en" => "en-US", "fr" => "fr-FR"}
  @tmdb_regions %{"fr" => "FR", "en" => "US"}

  @impl true
  def search(query, locale) do
    case request(
           url: "/3/search/movie",
           params: [query: query, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &normalize/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_movie(tmdb_id) do
    # append_to_response folds translations (localized titles/overviews for display) and credits
    # (the detail-page cast strip) into the one request. `cast` + `collection` are render-only —
    # never persisted (see put_cast/2, put_collection/2).
    case request(url: "/3/movie/#{tmdb_id}", params: [append_to_response: "translations,credits"]) do
      {:ok, %{status: 200, body: %{"id" => _} = body}} ->
        movie = body |> normalize() |> put_original_title(body["original_title"])
        {:ok, movie |> put_cast(body) |> put_collection(body)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def find_by_external_id(external_id, external_source)
      when external_source in [:imdb_id, :tvdb_id] do
    case request(
           url: "/3/find/#{external_id}",
           params: [external_source: Atom.to_string(external_source)]
         ) do
      {:ok,
       %{
         status: 200,
         body: %{"movie_results" => movies, "tv_results" => series} = body
       }}
      when is_list(movies) and is_list(series) ->
        case Map.get(body, "tv_episode_results", []) do
          episodes when is_list(episodes) ->
            {:ok,
             Enum.map(movies, &tag_movie/1) ++
               Enum.map(series, &tag_series/1) ++ Enum.map(episodes, &tag_episode/1)}

          _not_a_list ->
            {:error, :unexpected_response}
        end

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  def find_by_external_id(_external_id, _external_source),
    do: {:error, :unsupported_external_source}

  @impl true
  def search_tv(query, locale) do
    case request(
           url: "/3/search/tv",
           params: [query: query, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &normalize_tv/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_series(tmdb_id) do
    # append_to_response folds external_ids (tvdb_id), translations, and credits (the detail-page
    # cast strip) into the one details call. `cast` is render-only — never persisted.
    case request(
           url: "/3/tv/#{tmdb_id}",
           params: [append_to_response: "external_ids,translations,credits"]
         ) do
      {:ok, %{status: 200, body: %{"id" => _} = body}} ->
        {:ok, body |> normalize_series() |> put_cast(body)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_season(series_id, season_number, locale) do
    case request(
           url: "/3/tv/#{series_id}/season/#{season_number}",
           params: [language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"episodes" => episodes} = body}} when is_list(episodes) ->
        {:ok, normalize_season(body)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_movie_alternative_titles(tmdb_id) do
    alternative_titles("/3/movie/#{tmdb_id}/alternative_titles", "titles")
  end

  @impl true
  def get_series_alternative_titles(tmdb_id) do
    alternative_titles("/3/tv/#{tmdb_id}/alternative_titles", "results")
  end

  @impl true
  def get_episode_groups(series_id) do
    normalized_list("/3/tv/#{series_id}/episode_groups", "results", &normalize_group/1)
  end

  @impl true
  def get_episode_group(group_id) do
    case request(url: "/3/tv/episode_group/#{group_id}") do
      {:ok, %{status: 200, body: body}} -> normalize_group_detail(body)
      other -> error(other)
    end
  end

  @impl true
  def trending(locale) do
    case request(
           url: "/3/trending/all/week",
           params: [language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok,
         Enum.flat_map(results, fn
           %{"media_type" => "movie"} = item -> [put_backdrop(tag_movie(item), item)]
           %{"media_type" => "tv"} = item -> [put_backdrop(tag_tv(item), item)]
           _person -> []
         end)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  defp put_backdrop(result, %{"backdrop_path" => "/" <> _ = path} = item) do
    Map.merge(result, %{
      backdrop_path: path,
      overview: item["overview"],
      vote_average: item["vote_average"]
    })
  end

  defp put_backdrop(result, _item), do: result

  @impl true
  def popular_movies(locale), do: movie_list("/3/movie/popular", locale)

  @impl true
  def top_rated_movies(locale), do: movie_list("/3/movie/top_rated", locale)

  @impl true
  def now_playing_movies(locale), do: movie_list("/3/movie/now_playing", locale)

  @impl true
  def popular_tv(locale), do: tv_list("/3/tv/popular", locale)

  @impl true
  def top_rated_tv(locale), do: tv_list("/3/tv/top_rated", locale)

  @impl true
  def discover_movies(genre_id, locale) do
    case request(
           url: "/3/discover/movie",
           params: [with_genres: genre_id, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &tag_movie/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def discover_tv(genre_id, locale) do
    case request(
           url: "/3/discover/tv",
           params: [with_genres: genre_id, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &tag_tv/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def recommended_movies(tmdb_id, locale),
    do: movie_list("/3/movie/#{tmdb_id}/recommendations", locale)

  @impl true
  def recommended_tv(tmdb_id, locale),
    do: tv_list("/3/tv/#{tmdb_id}/recommendations", locale)

  @impl true
  def search_person(query, locale) do
    case request(
           url: "/3/search/person",
           params: [query: query, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &normalize_person/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def search_collection(query, locale) do
    case request(
           url: "/3/search/collection",
           params: [query: query, language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &normalize_collection/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_person(tmdb_id, locale) do
    case request(
           url: "/3/person/#{tmdb_id}",
           params: [
             append_to_response: "combined_credits",
             language: Map.fetch!(@tmdb_tags, locale)
           ]
         ) do
      {:ok,
       %{
         status: 200,
         body:
           %{
             "id" => _,
             "combined_credits" => %{"cast" => cast, "crew" => crew}
           } = body
       }}
      when is_list(cast) and is_list(crew) ->
        {:ok, normalize_person_details(body, cast ++ crew)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def get_collection(tmdb_id, locale) do
    case request(
           url: "/3/collection/#{tmdb_id}",
           params: [language: Map.fetch!(@tmdb_tags, locale)]
         ) do
      {:ok, %{status: 200, body: %{"id" => _, "parts" => parts} = body}}
      when is_list(parts) ->
        {:ok, normalize_collection_details(body, parts)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  @impl true
  def health do
    # /3/authentication validates the bearer token; short timeouts (receive AND
    # connect) so a down/slow TMDB can't hang the settings "Test connection".
    # Errors stay sanitized (no token/headers).
    case request(
           url: "/3/authentication",
           receive_timeout: 3_000,
           connect_options: [timeout: 3_000]
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:tmdb_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request(opts) do
    config = Application.get_env(:cinder, __MODULE__, [])

    # retry: false — Req's default 3-retry backoff turns one hung/500ing TMDB call
    # into ~a minute; callers (search UI, poller, refresher) all prefer failing fast.
    [
      base_url: HTTPPolicy.without_fragment(Keyword.get(config, :base_url, @default_base_url)),
      receive_timeout: 15_000,
      pool_timeout: 5_000,
      connect_options: [timeout: 5_000],
      retry: false
    ]
    |> auth(Keyword.get(config, :token))
    |> Keyword.merge(opts)
    |> Keyword.merge(Keyword.get(config, :req_options, []))
    |> Keyword.put(:redirect, false)
    |> Req.new()
    |> HTTPPolicy.bounded_request(@max_response_bytes)
    |> drop_adult()
  end

  # TMDB flags porn with `adult: true`. Dropped here rather than at the nine list call sites
  # because trending/popular/discover/recommendations take no `include_adult` param at all —
  # only the /search/* endpoints do (and default it to false).
  # ponytail: catches only what TMDB actually flags; entries contributors left `adult: false`
  # still come through, and TMDB has no fix for those (themoviedb.org/talk/687a42f8ac0991943b16951b).
  defp drop_adult({:ok, %{body: %{"results" => results}} = response}) when is_list(results),
    do: {:ok, put_in(response.body["results"], Enum.reject(results, &adult?/1))}

  defp drop_adult(result), do: result

  # Matched, not indexed: `results` also carries episode_groups/alternative_titles, whose
  # malformed entries must still reach their normalizer's {:error, :unexpected_response}
  # rather than raise out of `request/1` on an Access lookup.
  defp adult?(%{"adult" => true}), do: true
  defp adult?(_entry), do: false

  defp auth(opts, nil), do: opts
  defp auth(opts, token), do: Keyword.put(opts, :auth, {:bearer, token})

  # Shared by popular_movies/top_rated_movies/now_playing_movies — same shape, only the path
  # differs.
  defp movie_list(path, locale) do
    case request(url: path, params: [language: Map.fetch!(@tmdb_tags, locale)]) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &tag_movie/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  # TV twin of movie_list/2 — shared by popular_tv/top_rated_tv.
  defp tv_list(path, locale) do
    case request(url: path, params: [language: Map.fetch!(@tmdb_tags, locale)]) do
      {:ok, %{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.map(results, &tag_tv/1)}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  defp tag_movie(movie), do: movie |> normalize() |> Map.put(:type, :movie)
  defp tag_series(series), do: series |> normalize_tv() |> Map.put(:type, :tv)

  defp tag_episode(episode) do
    %{
      type: :episode,
      tmdb_episode_id: episode["id"],
      series_tmdb_id: episode["show_id"],
      season_number: episode["season_number"],
      episode_number: episode["episode_number"],
      title: episode["name"],
      air_date: date_from(episode["air_date"])
    }
  end

  defp tag_tv(series), do: series |> normalize_tv() |> Map.put(:type, :tv)

  defp error({:ok, %{status: status}}), do: {:error, {:tmdb_status, status}}
  defp error({:error, reason}), do: {:error, reason}

  defp alternative_titles(path, container) do
    normalized_list(path, container, &normalize_alternative_title/1)
  end

  defp normalized_list(path, container, normalize) do
    case request(url: path) do
      {:ok, %{status: 200, body: body}} when is_map(body) ->
        case Map.fetch(body, container) do
          {:ok, items} when is_list(items) -> normalize_items(items, normalize)
          _other -> {:error, :unexpected_response}
        end

      {:ok, %{status: 200}} ->
        {:error, :unexpected_response}

      other ->
        error(other)
    end
  end

  defp normalize_items(items, normalize) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, normalized} ->
      case normalize.(item) do
        {:ok, value} -> {:cont, {:ok, [value | normalized]}}
        {:error, :unexpected_response} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp normalize_alternative_title(%{"title" => title, "iso_3166_1" => country_code})
       when is_binary(title) and is_binary(country_code) do
    {:ok, %{title: title, country_code: country_code, kind: :alternative}}
  end

  defp normalize_alternative_title(_title), do: {:error, :unexpected_response}

  defp normalize_group(%{"id" => id, "type" => type, "name" => name} = group)
       when is_binary(id) and is_integer(type) and is_binary(name) do
    {:ok,
     %{
       id: id,
       type: type,
       name: name,
       group_count: Map.get(group, "group_count"),
       episode_count: Map.get(group, "episode_count")
     }}
  end

  defp normalize_group(_group), do: {:error, :unexpected_response}

  defp normalize_group_detail(%{
         "id" => id,
         "type" => type,
         "name" => name,
         "groups" => groups
       })
       when is_binary(id) and is_integer(type) and is_binary(name) and is_list(groups) do
    with {:ok, nested_entries} <- normalize_items(groups, &normalize_group_entries/1) do
      entries =
        nested_entries
        |> List.flatten()
        |> Enum.sort_by(&{&1.group_order, &1.order})

      {:ok, %{id: id, type: type, name: name, entries: entries}}
    end
  end

  defp normalize_group_detail(_body), do: {:error, :unexpected_response}

  defp normalize_group_entries(%{"order" => group_order, "episodes" => episodes} = subgroup)
       when is_integer(group_order) and is_list(episodes) do
    # "name" is the subgroup's own label ("Season 2", "Specials", …) — absent on the fixture
    # payloads that only need absolute ordering, so it's read loosely (nil, not required) and
    # only consumed by the scene-numbering derivation
    # (`Cinder.Catalog.SeriesIdentitySync`'s scene coordinates and preview).
    group_name = Map.get(subgroup, "name")
    normalize_items(episodes, &normalize_group_entry(&1, group_name, group_order))
  end

  defp normalize_group_entries(_group), do: {:error, :unexpected_response}

  defp normalize_group_entry(
         %{
           "id" => tmdb_episode_id,
           "order" => order,
           "season_number" => season_number,
           "episode_number" => episode_number
         },
         group_name,
         group_order
       )
       when is_integer(tmdb_episode_id) and is_integer(order) and is_integer(season_number) and
              is_integer(episode_number) do
    {:ok,
     %{
       tmdb_episode_id: tmdb_episode_id,
       group_name: group_name,
       group_order: group_order,
       order: order,
       season_number: season_number,
       episode_number: episode_number
     }}
  end

  defp normalize_group_entry(_episode, _group_name, _group_order),
    do: {:error, :unexpected_response}

  defp normalize_person(person) do
    %{
      tmdb_id: person["id"],
      title: person["name"],
      year: nil,
      poster_path: person["profile_path"],
      department: person["known_for_department"]
    }
  end

  defp normalize_collection(collection) do
    %{
      tmdb_id: collection["id"],
      title: collection["name"],
      year: nil,
      poster_path: collection["poster_path"]
    }
  end

  defp normalize_person_details(body, entries) do
    credits =
      entries
      |> Enum.filter(&(&1["media_type"] in ["movie", "tv"]))
      |> Enum.reject(&adult?/1)
      |> Enum.sort_by(fn entry -> entry["popularity"] || 0 end, :desc)
      |> Enum.uniq_by(&{&1["media_type"], &1["id"]})

    %{
      tmdb_id: body["id"],
      name: body["name"],
      profile_path: body["profile_path"],
      department: body["known_for_department"],
      credits: credits |> Enum.take(@max_person_credits) |> Enum.map(&normalize_credit/1),
      total_credits: length(credits)
    }
  end

  defp normalize_credit(%{"media_type" => "movie"} = entry),
    do: entry |> normalize() |> Map.put(:type, :movie)

  defp normalize_credit(%{"media_type" => "tv"} = entry),
    do: entry |> normalize_tv() |> Map.put(:type, :tv)

  defp normalize_collection_details(body, parts) do
    parts =
      parts
      |> Enum.reject(&adult?/1)
      |> Enum.map(&(normalize(&1) |> Map.put(:type, :movie)))
      |> Enum.sort_by(&(&1.release_date || ~D[9999-12-31]), Date)

    %{
      tmdb_id: body["id"],
      title: body["name"],
      poster_path: body["poster_path"],
      parts: parts
    }
  end

  # Top-billed cast for the detail-page strip — render-only, never persisted. TMDB orders
  # credits.cast by billing (`order`); drop adult-flagged people (the flag here is the person's,
  # not the title's) and malformed entries, sort defensively, cap at @max_cast.
  # Absent when append_to_response=credits wasn't requested (search/find) or TMDB omits it.
  defp put_cast(base, body), do: Map.put(base, :cast, cast_from(body["credits"]))

  defp cast_from(%{"cast" => cast}) when is_list(cast) do
    cast
    |> Enum.reject(&adult?/1)
    |> Enum.sort_by(&(&1["order"] || 9_999))
    |> Enum.flat_map(&normalize_cast_member/1)
    |> Enum.take(@max_cast)
  end

  defp cast_from(_), do: []

  defp normalize_cast_member(%{"id" => id, "name" => name} = member)
       when is_integer(id) and is_binary(name) do
    [
      %{
        tmdb_id: id,
        name: name,
        character: present_value(member["character"]),
        profile_path: member["profile_path"]
      }
    ]
  end

  defp normalize_cast_member(_member), do: []

  # "Part of <collection>" link target — movies only, render-only. nil when the movie belongs to
  # no TMDB collection (belongs_to_collection is a top-level details field, no append needed).
  defp put_collection(base, body),
    do: Map.put(base, :collection, collection_from(body["belongs_to_collection"]))

  defp collection_from(%{"id" => id, "name" => name}) when is_integer(id) and is_binary(name),
    do: %{tmdb_id: id, title: name}

  defp collection_from(_), do: nil

  # TMDB can leave the title blank in the movie's own language, as for "T'as pas changé".
  # Keep the original alongside any regional translation so the IMDb guard can use both.
  defp put_original_title(%{original_language: lang} = movie, title) do
    if lang in Locales.noncanonical() and Util.present?(title) do
      put_in(
        movie,
        [Access.key(:localizations, %{}), Access.key(lang, %{}), "original_title"],
        title
      )
    else
      movie
    end
  end

  defp normalize(movie) do
    base = %{
      tmdb_id: movie["id"],
      title: movie["title"],
      year: year_from(movie["release_date"]),
      poster_path: movie["poster_path"],
      imdb_id: movie["imdb_id"],
      original_language: movie["original_language"],
      # Descriptive metadata — only the details endpoint (get_movie) carries genres/runtime;
      # /search/movie omits them (genre_ids only), so a search map gets genres: [], runtime: nil.
      # Harmless: only get_movie feeds Movie.metadata_changeset.
      overview: movie["overview"],
      runtime: movie["runtime"],
      genres: genre_names(movie["genres"]),
      vote_average: movie["vote_average"],
      release_date: date_from(movie["release_date"])
    }

    maybe_put_localizations(base, movie)
  end

  defp normalize_tv(series) do
    %{
      tmdb_id: series["id"],
      title: series["name"],
      year: year_from(series["first_air_date"]),
      poster_path: series["poster_path"],
      original_language: series["original_language"]
    }
  end

  defp normalize_series(body) do
    # external_ids only present with append_to_response; for TV the ids (tvdb_id)
    # live under it, unlike movies where imdb_id is top-level.
    external = body["external_ids"] || %{}

    base = %{
      tmdb_id: body["id"],
      tvdb_id: external["tvdb_id"],
      title: body["name"],
      year: year_from(body["first_air_date"]),
      poster_path: body["poster_path"],
      original_language: body["original_language"],
      overview: body["overview"],
      genres: genre_names(body["genres"]),
      vote_average: body["vote_average"],
      first_air_date: date_from(body["first_air_date"]),
      seasons:
        for(
          s <- body["seasons"] || [],
          do: %{season_number: s["season_number"], episode_count: s["episode_count"]}
        ),
      last_episode_to_air: episode_coordinates(body["last_episode_to_air"]),
      next_episode_to_air: episode_coordinates(body["next_episode_to_air"])
    }

    maybe_put_localizations(base, body)
  end

  defp episode_coordinates(%{"season_number" => season, "episode_number" => episode})
       when is_integer(season) and is_integer(episode),
       do: %{season_number: season, episode_number: episode}

  defp episode_coordinates(_episode), do: nil

  # Translations are only present on detail endpoints (get_movie / get_series) when
  # append_to_response=translations is requested. Search results never carry them, so this
  # stays a no-op there and the returned map does not gain an empty `localizations` key.
  defp maybe_put_localizations(base, body) do
    case localizations_from(body["translations"]) do
      localizations when map_size(localizations) > 0 ->
        Map.put(base, :localizations, localizations)

      _ ->
        base
    end
  end

  defp localizations_from(%{"translations" => translations}) when is_list(translations) do
    for lang <- Locales.noncanonical(),
        candidates = Enum.filter(translations, &(is_map(&1) and &1["iso_639_1"] == lang)),
        preferred = Enum.find(candidates, %{}, &(&1["iso_3166_1"] == @tmdb_regions[lang])),
        # Bound as one tuple: a bare `title = ...` binding to nil would act as a comprehension
        # FILTER and drop the language before the or-guard below could keep its other field.
        {title, overview} = {
          translation_field(preferred, candidates, ["title", "name"]),
          translation_field(preferred, candidates, ["overview"])
        },
        Util.present?(title) or Util.present?(overview) do
      {lang, %{"title" => title, "overview" => overview}}
    end
    |> Map.new()
  end

  defp localizations_from(_), do: %{}

  defp translation_field(preferred, candidates, keys) do
    Enum.find_value([preferred | candidates], &translation_value(&1, keys))
  end

  defp translation_value(%{"data" => data}, keys) when is_map(data),
    do: Enum.find_value(keys, &present_value(data[&1]))

  defp translation_value(_, _), do: nil

  defp present_value(value), do: if(Util.present?(value), do: value)

  # TMDB genres are `[%{"id" => _, "name" => _}]` on the details endpoints; keep the names only.
  # Search endpoints send `genre_ids` (no names) — so a search body yields `[]` here.
  defp genre_names(genres) when is_list(genres) do
    for %{"name" => name} <- genres, is_binary(name), do: name
  end

  defp genre_names(_), do: []

  defp normalize_season(body) do
    %{
      season_number: body["season_number"],
      episodes:
        for e <- body["episodes"] || [] do
          %{
            tmdb_episode_id: e["id"],
            episode_number: e["episode_number"],
            title: e["name"],
            air_date: date_from(e["air_date"])
          }
        end
    }
  end

  defp year_from(date) when is_binary(date) and date != "" do
    case Integer.parse(date) do
      {year, _rest} -> year
      :error -> nil
    end
  end

  defp year_from(_), do: nil

  # TMDB returns "" (or omits the key) for un-aired/TBA dates; map both to nil so the
  # :date cast and the monitor-strategy `>= today` comparison never see a bad string.
  defp date_from(date) when is_binary(date) and date != "" do
    case Date.from_iso8601(date) do
      {:ok, parsed} -> parsed
      {:error, _} -> nil
    end
  end

  defp date_from(_), do: nil
end
