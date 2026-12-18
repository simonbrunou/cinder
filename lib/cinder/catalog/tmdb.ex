defmodule Cinder.Catalog.TMDB do
  @moduledoc """
  Behaviour for TMDB discovery: search and fetch details for movies and TV.

  The concrete impl is resolved from config; tests use a Mox mock. Movie and TV
  callbacks are kept distinct (no overloaded `search/2`).
  """

  @doc "Movie search. Returns `%{tmdb_id, title, year, poster_path, imdb_id, original_language, overview, runtime, genres, vote_average, release_date}` per result (`imdb_id`/`runtime` are `nil` and `genres` is `[]` on search results — only `get_movie` details carry them; `original_language`/`overview`/`vote_average`/`release_date` are populated by `/search/movie`)."
  @callback search(query :: String.t(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "Single movie details. Returns `%{tmdb_id, title, year, poster_path, imdb_id, original_language, overview, runtime, genres, vote_average, release_date, cast, collection}` (`genres` is a list of names, `release_date` a `Date` or `nil`; `cast` is top-billed `%{tmdb_id, name, character, profile_path}` and `collection` is `%{tmdb_id, title}` or `nil` — both render-only, never persisted)."
  @callback get_movie(tmdb_id :: integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  Finds movie, TV-series, and TV-episode matches for an IMDb or TVDB id. Movie and series maps
  are search-normalized and carry `type: :movie | :tv`; episode maps carry
  `%{type: :episode, tmdb_episode_id, series_tmdb_id, season_number, episode_number, title,
  air_date}`. Callers must reject zero or multiple matches for the requested type.
  """
  @callback find_by_external_id(
              external_id :: integer() | String.t(),
              external_source :: :imdb_id | :tvdb_id
            ) ::
              {:ok, [map()]} | {:error, term()}

  @doc "TV search. Returns normalized series maps (`%{tmdb_id, title, year, poster_path, original_language}`)."
  @callback search_tv(query :: String.t(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Series details + the list of seasons. Returns
  `%{tmdb_id, tvdb_id, title, year, poster_path, original_language, overview, genres,
  vote_average, first_air_date, cast, seasons: [%{season_number, episode_count}],
  last_episode_to_air, next_episode_to_air}` (`episode_count` counts announced episodes too, and
  is `nil` when TMDB omits it). `last_episode_to_air` and `next_episode_to_air` are
  `%{season_number, episode_number}`, or `nil` when TMDB has none. `tvdb_id` is `nil` when TMDB
  has no `external_ids` block; `genres` is a list of names, `first_air_date` a `Date` or `nil`;
  `cast` is top-billed `%{tmdb_id, name, character, profile_path}` (render-only, never persisted).
  """
  @callback get_series(tmdb_id :: integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  One season's episodes. Returns
  `%{season_number, episodes: [%{tmdb_episode_id, episode_number, title, air_date}]}`
  (`air_date` is a `Date` or `nil`).
  """
  @callback get_season(
              series_id :: integer(),
              season_number :: integer(),
              locale :: String.t()
            ) ::
              {:ok, map()} | {:error, term()}

  @doc "Alternative movie titles normalized as title, country code, and `:alternative` kind."
  @callback get_movie_alternative_titles(tmdb_id :: integer()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "Alternative series titles normalized as title, country code, and `:alternative` kind."
  @callback get_series_alternative_titles(tmdb_id :: integer()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "Lists a series' TMDB episode groups, with their group/episode counts for the alternate-numbering picker."
  @callback get_episode_groups(series_id :: integer()) ::
              {:ok,
               [
                 %{
                   id: String.t(),
                   type: integer(),
                   name: String.t(),
                   group_count: integer() | nil,
                   episode_count: integer() | nil
                 }
               ]}
              | {:error, term()}

  @doc "Fetches an episode group with its flattened, ordered episode coordinates."
  @callback get_episode_group(group_id :: String.t()) ::
              {:ok,
               %{
                 id: String.t(),
                 type: integer(),
                 name: String.t(),
                 entries: [map()]
               }}
              | {:error, term()}

  @doc """
  This week's trending movies + TV, pre-mixed by TMDB. Each result is a
  search-normalized map (movie or TV shape) plus a `:type` key (`:movie | :tv`);
  person results are dropped. For a backdrop path starting with "/", the HTTP
  adapter includes :backdrop_path, :overview and :vote_average. The latter two can be nil.
  """
  @callback trending(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Popular movies (`/movie/popular`). Same normalized shape as `search/2`, each
  tagged `type: :movie`.
  """
  @callback popular_movies(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc "Top-rated movies (`/movie/top_rated`). Same shape as `popular_movies/1`."
  @callback top_rated_movies(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc "Movies currently in theaters (`/movie/now_playing`). Same shape as `popular_movies/1`."
  @callback now_playing_movies(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Popular TV series (`/tv/popular`). Same normalized TV shape as `search_tv/2`
  results (`%{tmdb_id, title, year, poster_path, original_language}`), each tagged
  `type: :tv`.
  """
  @callback popular_tv(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc "Top-rated TV series (`/tv/top_rated`). Same shape as `popular_tv/1`."
  @callback top_rated_tv(locale :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Movies matching TMDB genre id `genre_id` (`/discover/movie?with_genres=`). Same
  shape as `popular_movies/1`.
  """
  @callback discover_movies(genre_id :: integer(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  TV series matching TMDB TV genre id `genre_id` (`/discover/tv?with_genres=`).
  Same shape as `popular_tv/1` (TMDB's TV genre list is distinct from its movie one).
  """
  @callback discover_tv(genre_id :: integer(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Recommendations for a movie (`/movie/{id}/recommendations`), normalized like
  `popular_movies/1` (each tagged `type: :movie`) — feeds the "More like this" rail.
  """
  @callback recommended_movies(tmdb_id :: integer(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Recommendations for a series (`/tv/{id}/recommendations`), same shape as
  `popular_tv/1` (each tagged `type: :tv`) — feeds the "More like this" rail.
  """
  @callback recommended_tv(tmdb_id :: integer(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Person search. Returns
  `%{tmdb_id, title, year: nil, poster_path, department}` per result (`title` is
  the person's name and `poster_path` is their TMDB profile path).
  """
  @callback search_person(query :: String.t(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Collection search. Returns `%{tmdb_id, title, year: nil, poster_path}` per
  result (`title` is the collection name).
  """
  @callback search_collection(query :: String.t(), locale :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Person details and their top movie/TV credits. Returns
  `%{tmdb_id, name, profile_path, department, credits: [map()], total_credits}`.
  Credits carry `type: :movie | :tv`; `total_credits` is counted before the
  top-60 cap.
  """
  @callback get_person(tmdb_id :: integer(), locale :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Collection details. Returns
  `%{tmdb_id, title, poster_path, parts: [map()]}` with chronologically sorted
  movie parts carrying `type: :movie`.
  """
  @callback get_collection(tmdb_id :: integer(), locale :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @doc "Lightweight reachability/token check — `:ok` if TMDB answers, else `{:error, reason}`."
  @callback health() :: :ok | {:error, term()}
end
