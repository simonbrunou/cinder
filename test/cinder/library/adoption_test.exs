defmodule Cinder.Library.AdoptionTest do
  use Cinder.DataCase, async: false

  import Cinder.BoundedWalkHelpers
  import Cinder.CatalogFixtures
  import Cinder.ConfigCase
  import Mox

  alias Cinder.Catalog
  alias Cinder.Catalog.{Episode, Movie, Series}
  alias Cinder.Library.Adoption
  alias Cinder.Repo

  setup :verify_on_exit!

  test "episode adoption refuses an episode owned by an active grab" do
    series = series_fixture()
    season = season_fixture(series)
    episode = episode_fixture(season)
    assert {:ok, _grab} = Catalog.create_grab("active-grab", :torrent, [episode.id])

    action = %{
      episode: episode,
      episode_code: "S01E01",
      path: "/library/Show.S01E01.mkv",
      type: :primary
    }

    assert {:error, [%{reason: :acquisition_in_progress}]} =
             Catalog.adopt_episode_files([action])

    assert %Episode{file_path: nil, grab_id: grab_id} = Repo.reload!(episode)
    assert is_integer(grab_id)
  end

  # #399: managed_paths/0 (adoption.ex) reads Movie.file_paths/1 — a pure accessor over the
  # STORED file_path, never a name recomputed via Naming — so a title already imported under the
  # old (unguarded) dot-folder spelling is recognized as managed by its literal on-disk path,
  # regardless of what Naming.movie_dest would compute for it today. It must never resurface as
  # an adoption candidate just because its folder happens to start with a dot.
  test "scan recognizes an already-managed dot-folder movie and never re-offers it as a candidate" do
    dot_folder = "/tmp/cinder-test-library/.hackLegend of the Twilight (2003) {tmdb-12345}"
    dot_movie = "#{dot_folder}/.hackLegend of the Twilight (2003) {tmdb-12345}.mkv"

    movie_fixture(%{
      title: ".hack//Legend of the Twilight",
      tmdb_id: 12_345,
      status: :available,
      file_path: dot_movie
    })

    stub_roots([{dot_movie, 10}], [])

    assert Adoption.scan() == []
  end

  test "scan covers a nested Anime root once and adopts its movie with the Anime profile" do
    standard = "/tmp/cinder-test-library/Dune (2021)/Dune (2021).mkv"
    anime_root = "/tmp/cinder-test-library/anime"
    anime = "#{anime_root}/Akira (1988)/Akira (1988).mkv"
    saved = Application.get_env(:cinder, :movies_anime_library_path)
    Application.put_env(:cinder, :movies_anime_library_path, anime_root)

    on_exit(fn ->
      if saved,
        do: Application.put_env(:cinder, :movies_anime_library_path, saved),
        else: Application.delete_env(:cinder, :movies_anime_library_path)
    end)

    expect(Cinder.Library.FilesystemMock, :find_files, 2, fn
      ^anime_root -> {:ok, [{anime, 10}]}
      "/tmp/cinder-test-tv-library" -> {:ok, []}
    end)

    # The movies root's walk skips the Anime root inside it (#1185).
    expect(Cinder.Library.FilesystemMock, :find_files, fn
      "/tmp/cinder-test-library", [skip: [^anime_root]] -> {:ok, [{standard, 20}]}
    end)

    stub_file_stats([{standard, 20}, {anime, 10}])

    expect(Cinder.Catalog.TMDBMock, :search, 2, fn
      "Dune", "en" -> {:ok, [movie_result(10, "Dune", 2021)]}
      "Akira", "en" -> {:ok, [movie_result(20, "Akira", 1988)]}
    end)

    candidates = Adoption.scan()

    assert Enum.map(candidates, & &1.path) |> Enum.sort() == Enum.sort([standard, anime])
    assert Enum.count(candidates, &(anime in &1.paths)) == 1
    assert Enum.find(candidates, &(&1.path == standard)).media_profile == :auto
    anime_candidate = Enum.find(candidates, &(&1.path == anime))
    assert anime_candidate.media_profile == :anime

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 20 ->
      {:ok,
       movie_result(20, "Akira", 1988)
       |> Map.merge(%{imdb_id: "tt0094625", localizations: %{}})}
    end)

    assert %{adopted: 1, skipped: 0} = Adoption.adopt([anime_candidate])
    assert %Movie{media_profile: :anime, file_path: ^anime} = Catalog.get_movie_by_tmdb_id(20)
  end

  # #944: an unbounded scan hangs here, so fail in seconds rather than at ExUnit's 60 s default.
  @tag :tmp_dir
  @tag :capture_log
  @tag timeout: 10_000
  test "a library root whose walk never returns is scan_failed at the deadline, the next scan " <>
         "refuses it at once, and the other roots still scan",
       %{tmp_dir: tmp} do
    wedged = Path.join(tmp, "wedged")
    anime = Path.join(tmp, "anime")
    movie = Path.join(anime, "Dune (2021) {tmdb-438631}/Dune (2021) {tmdb-438631}.mkv")
    Enum.each([wedged, Path.dirname(movie)], &File.mkdir_p!/1)
    File.write!(movie, "video")

    # Only the wedged root, so the shrunk deadline never reaches a healthy root: a loaded CI
    # runner took more than 300 ms to scan one (#1118).
    put_env(
      filesystem: Cinder.Test.WedgedFilesystem,
      movies_library_path: wedged,
      movies_anime_library_path: nil,
      tv_library_path: nil,
      adoption_scan_timeout_ms: 300,
      wedged_filesystem_test: self()
    )

    {elapsed, candidates} = :timer.tc(&Adoption.scan/0, :millisecond)
    assert elapsed < 2_300
    assert_receive {:walking, walk}
    release_walk_on_exit(walk)
    assert [%{directory: ^wedged, reason: {:scan_failed, :timeout}}] = candidates

    # Scans meant to finish get a deadline with headroom for a loaded CI runner, so a refusal that
    # came in well under it came at once.
    put_env(:adoption_scan_timeout_ms, 10_000)
    {elapsed, candidates} = :timer.tc(&Adoption.scan/0, :millisecond)
    assert elapsed < 1_000
    assert [%{directory: ^wedged, reason: {:scan_failed, :timeout}}] = candidates
    refute_received {:walking, _refused_walk}

    # `scan_roots/4` scans the longer of the two movie roots first, so the Anime root, scanned
    # after the refused wedged root, shows the scan carries on past it.
    put_env(:movies_anime_library_path, anime)

    assert [
             %{kind: :movie, path: ^movie, status: :auto_matched, media_profile: :anime},
             %{kind: :movie, directory: ^wedged, reason: {:scan_failed, :timeout}}
           ] = Adoption.scan()
  end

  test "adoption from an explicit named root assigns that exact profile" do
    root = "/tmp/cinder-family-adoption"
    path = "#{root}/Paddington (2014)/Paddington (2014).mkv"

    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "Family adoption",
               kind: :movies,
               handling: :standard,
               library_path: root
             })

    stub(Cinder.Library.FilesystemMock, :find_files, fn
      ^root -> {:ok, [{path, 10}]}
      _other_root -> {:ok, []}
    end)

    stub_file_stats([{path, 10}])

    expect(Cinder.Catalog.TMDBMock, :search, fn "Paddington", "en" ->
      {:ok, [movie_result(30, "Paddington", 2014)]}
    end)

    assert [%{profile_id: profile_id, media_profile: :standard} = candidate] = Adoption.scan()
    assert profile_id == profile.id

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 30 ->
      {:ok,
       movie_result(30, "Paddington", 2014)
       |> Map.merge(%{imdb_id: "tt1109624", localizations: %{}})}
    end)

    assert %{adopted: 1, skipped: 0} = Adoption.adopt([candidate])

    assert %Movie{profile_id: profile_id, media_profile: :standard, file_path: ^path} =
             Catalog.get_movie_by_tmdb_id(30)

    assert profile_id == profile.id
  end

  test "adoption fails closed when its named destination disappears after scanning" do
    root = "/tmp/cinder-stale-adoption"
    path = "#{root}/Dune (2021)/Dune (2021).mkv"

    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "Temporary adoption",
               kind: :movies,
               handling: :standard,
               library_path: root
             })

    stub(Cinder.Library.FilesystemMock, :find_files, fn
      ^root -> {:ok, [{path, 10}]}
      _other_root -> {:ok, []}
    end)

    stub_file_stats([{path, 10}])

    expect(Cinder.Catalog.TMDBMock, :search, fn "Dune", "en" ->
      {:ok, [movie_result(31, "Dune", 2021)]}
    end)

    assert [candidate] = Adoption.scan()
    assert {:ok, _deleted} = Catalog.delete_profile(profile)

    assert %{adopted: 0, skipped: 1} = Adoption.adopt([candidate])
    refute Catalog.get_movie_by_tmdb_id(31)
  end

  test "adoption fails closed when a scanned file is replaced before the catalog write" do
    path = "/tmp/cinder-test-library/Dune (2021)/Dune (2021).mkv"
    stub_roots([{path, 10}], [])

    expect(Cinder.Catalog.TMDBMock, :search, fn "Dune", "en" ->
      {:ok, [movie_result(32, "Dune", 2021)]}
    end)

    assert [candidate] = Adoption.scan()

    stub(Cinder.Library.FilesystemMock, :lstat, fn ^path ->
      {:ok, %{file_stat(path, 10) | inode: :erlang.phash2(path) + 1}}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 32 ->
      {:ok,
       movie_result(32, "Dune", 2021)
       |> Map.merge(%{imdb_id: "tt1160419", localizations: %{}})}
    end)

    assert %{adopted: 0, skipped: 1, failures: []} = Adoption.adopt([candidate])
    refute Catalog.get_movie_by_tmdb_id(32)
  end

  test "two files claiming the same episode are both held, never last-write-wins" do
    dupe_a = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E01.1080p.mkv"
    dupe_b = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E01.720p.mkv"
    clean = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E02.mkv"

    stub_roots([], [{dupe_a, 10}, {dupe_b, 9}, {clean, 8}])

    expect(Cinder.Catalog.TMDBMock, :search_tv, fn "Test Show", "en" ->
      {:ok, [series_result(20, "Test Show", 2001)]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_series, fn 20 ->
      {:ok,
       series_result(20, "Test Show", 2001)
       |> Map.merge(%{tvdb_id: 200, seasons: [%{season_number: 1}]})}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_season, fn 20, 1, "en" ->
      {:ok,
       %{
         season_number: 1,
         episodes: [
           %{tmdb_episode_id: 201, episode_number: 1, title: "One", air_date: ~D[2001-01-01]},
           %{tmdb_episode_id: 202, episode_number: 2, title: "Two", air_date: ~D[2001-01-08]}
         ]
       }}
    end)

    assert [%{kind: :series, status: :auto_matched} = candidate] = Adoption.scan()

    assert %{status: :matched} = Enum.find(candidate.files, &(&1.path == clean))

    for path <- [dupe_a, dupe_b] do
      assert match?(
               %{status: :unmatched, reason: {:duplicate_episode_claim, [{1, 1}]}},
               Enum.find(candidate.files, &(&1.path == path))
             ),
             "expected #{path} to be held as a duplicate claim"
    end
  end

  test "a tvdb-tagged series resolves and adopts through find without title search" do
    path =
      "/tmp/cinder-test-tv-library/Test Show (2001) {tvdb-999}/Test.Show.S01E01.mkv"

    stub_roots([], [{path, 10}])

    expect(Cinder.Catalog.TMDBMock, :find_by_external_id, fn 999, :tvdb_id ->
      {:ok, [series_result(42, "Test Show", 2001) |> Map.put(:type, :tv)]}
    end)

    stub_series_create(42, 2)

    assert [%{kind: :series, status: :auto_matched} = candidate] = Adoption.scan()
    assert %{adopted: 1, skipped: 0} = Adoption.adopt([candidate])

    series = Catalog.get_series_by_tmdb_id(42)
    [season] = Catalog.get_series_with_tree(series.id).seasons

    assert Enum.find(season.episodes, &(&1.episode_number == 1)).file_path == path
  end

  test "an imdb-tagged movie resolves and adopts through find without title search" do
    path = "/tmp/cinder-test-library/Dune (2021) {imdb-tt1160419}/Dune.mkv"
    stub_roots([{path, 10}], [])

    expect(Cinder.Catalog.TMDBMock, :find_by_external_id, fn "tt1160419", :imdb_id ->
      {:ok, [movie_result(10, "Dune", 2021) |> Map.put(:type, :movie)]}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 10 ->
      {:ok,
       movie_result(10, "Dune", 2021)
       |> Map.merge(%{imdb_id: "tt1160419", localizations: %{}})}
    end)

    assert [%{kind: :movie, status: :auto_matched} = candidate] = Adoption.scan()
    assert %{adopted: 1, skipped: 0} = Adoption.adopt([candidate])

    assert %Movie{status: :available, file_path: ^path, media_profile: :auto} =
             Catalog.get_movie_by_tmdb_id(10)
  end

  test "unresolved or ambiguous external tags fall back to operator resolution" do
    no_match =
      "/tmp/cinder-test-library/No Match (2001) {imdb-tt0000001}/No.Match.mkv"

    many_matches =
      "/tmp/cinder-test-library/Many Matches (2001) {imdb-tt0000002}/Many.Matches.mkv"

    stub_roots([{no_match, 10}, {many_matches, 10}], [])

    expect(Cinder.Catalog.TMDBMock, :find_by_external_id, 2, fn
      "tt0000001", :imdb_id ->
        {:ok, []}

      "tt0000002", :imdb_id ->
        {:ok,
         [
           movie_result(20, "Many Matches", 2001) |> Map.put(:type, :movie),
           movie_result(21, "Many Matches", 2001) |> Map.put(:type, :movie)
         ]}
    end)

    expect(Cinder.Catalog.TMDBMock, :search, 2, fn
      "No Match", "en" -> {:ok, [movie_result(10, "No Match", 2002)]}
      "Many Matches", "en" -> {:ok, [movie_result(20, "Many Matches", 2002)]}
    end)

    candidates = Adoption.scan()
    assert Enum.all?(candidates, &(&1.status == :ambiguous))
    assert Enum.all?(candidates, &(&1.match == nil))
  end

  test "adopt inserts a movie directly at available, never exposing it to the requested poller query" do
    path = "/tmp/cinder-test-library/Dune (2021)/Dune (2021).mkv"

    candidate =
      %{
        kind: :movie,
        status: :auto_matched,
        path: path,
        match: %{tmdb_id: 10}
      }
      |> with_file_identities()

    expect(Cinder.Catalog.TMDBMock, :get_movie, fn 10 ->
      {:ok,
       movie_result(10, "Dune", 2021)
       |> Map.merge(%{imdb_id: "tt1160419", localizations: %{}})}
    end)

    :ok = Catalog.subscribe()

    {summary, transitions} =
      Cinder.TelemetryHelpers.capture([:cinder, :transition], fn ->
        Adoption.adopt([candidate])
      end)

    assert %{adopted: 1, skipped: 0, failures: []} = summary

    assert_receive {:movie_created, %Movie{tmdb_id: 10, status: :available, file_path: ^path}}

    refute_receive {:movie_updated, %Movie{tmdb_id: 10}}
    assert transitions == []
    assert Catalog.list_by_status(:requested) == []

    assert %Movie{status: :available, file_path: ^path} = Catalog.get_movie_by_tmdb_id(10)
    assert %{adopted: 0, skipped: 1} = Adoption.adopt([candidate])

    stub_roots([{path, 10}], [])
    assert Adoption.scan() == []
  end

  test "adopt creates an unmonitored series, maps episodes through transition_episode, and leaves holds untouched" do
    stub_series_create(42)

    episode_path = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E01.mkv"
    held_path = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E02.mkv"

    candidate =
      %{
        kind: :series,
        status: :auto_matched,
        match: %{tmdb_id: 42},
        files: [
          %{
            path: episode_path,
            season_number: 1,
            episode_numbers: [1],
            status: :matched
          },
          %{
            path: held_path,
            season_number: 1,
            episode_numbers: [2],
            status: :unmatched,
            reason: :held
          }
        ]
      }
      |> with_file_identities()

    :ok = Catalog.subscribe_series()

    assert %{adopted: 1, skipped: 0} = Adoption.adopt([candidate])

    series = Catalog.get_series_by_tmdb_id(42)
    assert %Series{monitor_strategy: :none, monitored: false, media_profile: :auto} = series
    assert_receive {:series_updated, series_id} when series_id == series.id

    [season] = Catalog.get_series_with_tree(series.id).seasons
    by_number = Map.new(season.episodes, &{&1.episode_number, &1})
    assert by_number[1].file_path == episode_path
    assert by_number[2].file_path == nil

    assert %{adopted: 0, skipped: 1} = Adoption.adopt([candidate])
    assert Catalog.count_series() == 1
  end

  test "adopting files into an existing series preserves all monitoring choices" do
    series =
      series_fixture(%{
        tmdb_id: 42,
        monitored: true,
        monitor_strategy: :all
      })

    season = season_fixture(series, %{monitored: true})
    monitored = episode_fixture(season, %{episode_number: 1, monitored: true})
    unmonitored = episode_fixture(season, %{episode_number: 2, monitored: false})
    path = "/tmp/cinder-test-tv-library/Test Show (2001)/Test.Show.S01E01.mkv"

    candidate =
      %{
        kind: :series,
        status: :auto_matched,
        match: %{tmdb_id: 42},
        files: [
          %{
            path: path,
            season_number: 1,
            episode_numbers: [1],
            status: :matched
          }
        ]
      }
      |> with_file_identities()

    assert %{adopted: 1, skipped: 0, failures: []} = Adoption.adopt([candidate])

    assert %Series{monitored: true, monitor_strategy: :all} = Repo.reload!(series)
    assert Repo.reload!(season).monitored
    assert Repo.reload!(monitored).monitored
    refute Repo.reload!(unmonitored).monitored
    assert Repo.reload!(monitored).file_path == path
  end

  test "a failed episode write rolls back earlier files and is reported separately from skips" do
    series = series_fixture(%{tmdb_id: 42, monitor_strategy: :all})
    season = season_fixture(series)
    first = episode_fixture(season, %{episode_number: 1})
    second = episode_fixture(season, %{episode_number: 2})
    root = "/tmp/cinder-atomic-tv"
    first_path = "#{root}/Test Show (2001)/Test.Show.S01E01.mkv"
    failed_path = "#{root}/Test Show (2001)/Test.Show.S01E02.part.mkv"

    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "Atomic TV",
               kind: :tv,
               handling: :anime,
               library_path: root
             })

    candidate =
      %{
        kind: :series,
        status: :auto_matched,
        match: %{tmdb_id: 42},
        library_root: root,
        profile_id: profile.id,
        media_profile: :anime,
        files: [
          %{
            path: first_path,
            season_number: 1,
            episode_numbers: [1],
            status: :matched
          },
          %{
            path: failed_path,
            status: :part,
            part_of: %{season_number: 1, episode_number: 2}
          }
        ]
      }
      |> with_file_identities()

    Catalog.subscribe_series()

    assert %{
             adopted: 0,
             skipped: 0,
             failures: [
               %{
                 episode_code: "S01E02",
                 path: ^failed_path,
                 reason: :primary_file_missing
               }
             ]
           } = Adoption.adopt([candidate])

    assert %Episode{file_path: nil} = Repo.reload!(first)
    assert %Episode{file_path: nil, part_file_paths: []} = Repo.reload!(second)
    assert %Series{profile_id: nil, media_profile: :auto} = Repo.reload!(series)
    refute_receive {:series_updated, _}
  end

  defp stub_roots(movie_files, tv_files) do
    expect(Cinder.Library.FilesystemMock, :find_files, 2, fn
      "/tmp/cinder-test-library" -> {:ok, movie_files}
      "/tmp/cinder-test-tv-library" -> {:ok, tv_files}
    end)

    stub_file_stats(movie_files ++ tv_files)
  end

  defp stub_file_stats(files) do
    stats = Map.new(files, fn {path, size} -> {Path.expand(path), file_stat(path, size)} end)

    stub(Cinder.Library.FilesystemMock, :lstat, fn path ->
      case Map.fetch(stats, Path.expand(path)) do
        {:ok, stat} -> {:ok, stat}
        :error -> {:error, :enoent}
      end
    end)
  end

  defp with_file_identities(candidate) do
    paths =
      case candidate do
        %{paths: paths} when is_list(paths) and paths != [] -> paths
        %{path: path} when is_binary(path) -> [path]
        %{files: files} -> Enum.map(files, & &1.path)
      end

    files = Enum.map(paths, &{&1, 10})
    stub_file_stats(files)

    root =
      case candidate.kind do
        :movie -> "/tmp/cinder-test-library"
        :series -> "/tmp/cinder-test-tv-library"
      end

    identities =
      Map.new(files, fn {path, size} -> {Path.expand(path), file_identity(path, size)} end)

    candidate
    |> Map.put_new(:library_root, root)
    |> Map.put_new(:profile_id, nil)
    |> Map.put_new(:media_profile, :auto)
    |> Map.put(:file_identities, identities)
  end

  defp file_stat(path, size) do
    %File.Stat{
      type: :regular,
      size: size,
      major_device: 1,
      inode: :erlang.phash2(path),
      mtime: {{2026, 8, 15}, {0, 0, 0}}
    }
  end

  defp file_identity(path, size),
    do: Map.take(file_stat(path, size), [:size, :major_device, :inode, :mtime])

  defp stub_series_create(tmdb_id, calls \\ 1) do
    expect(Cinder.Catalog.TMDBMock, :get_series, calls, fn ^tmdb_id ->
      {:ok,
       series_result(tmdb_id, "Test Show", 2001)
       |> Map.merge(%{tvdb_id: 999, seasons: [%{season_number: 1}]})}
    end)

    canonical = %{
      season_number: 1,
      episodes: [
        %{tmdb_episode_id: 101, episode_number: 1, title: "One", air_date: ~D[2001-01-01]},
        %{tmdb_episode_id: 102, episode_number: 2, title: "Two", air_date: ~D[2001-01-08]}
      ]
    }

    expect(Cinder.Catalog.TMDBMock, :get_season, calls, fn ^tmdb_id, 1, "en" ->
      {:ok, canonical}
    end)

    stub(Cinder.Catalog.TMDBMock, :get_season, fn ^tmdb_id, 1, "fr" ->
      {:ok, %{canonical | episodes: Enum.map(canonical.episodes, &%{&1 | title: ""})}}
    end)

    expect(Cinder.Catalog.TMDBMock, :get_series_alternative_titles, fn ^tmdb_id -> {:ok, []} end)
    expect(Cinder.Catalog.TMDBMock, :get_episode_groups, fn ^tmdb_id -> {:ok, []} end)
  end

  defp movie_result(tmdb_id, title, year) do
    %{
      tmdb_id: tmdb_id,
      title: title,
      year: year,
      poster_path: "/poster.jpg",
      original_language: "en"
    }
  end

  defp series_result(tmdb_id, title, year) do
    %{
      tmdb_id: tmdb_id,
      title: title,
      year: year,
      poster_path: "/poster.jpg",
      original_language: "en"
    }
  end
end
