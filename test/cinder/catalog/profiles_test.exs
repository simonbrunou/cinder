defmodule Cinder.Catalog.ProfilesTest do
  use Cinder.DataCase, async: false

  alias Cinder.Catalog
  alias Cinder.Catalog.{Movie, Series}

  import Cinder.CatalogFixtures

  test "validates names and explicit roots" do
    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "  Kids  ",
               kind: :movies,
               handling: :standard,
               library_path: "/srv/media/kids"
             })

    assert profile.name == "Kids"

    assert {:error, duplicate} =
             Catalog.create_profile(%{name: "kids", kind: :movies, handling: :anime})

    assert "has already been taken" in errors_on(duplicate).name

    for path <- ["relative", "/", "/srv/media/../movies"] do
      assert {:error, changeset} =
               Catalog.create_profile(%{
                 name: "Bad #{path}",
                 kind: :tv,
                 handling: :standard,
                 library_path: path
               })

      assert errors_on(changeset).library_path != []
    end

    assert {:error, duplicate_root} =
             Catalog.create_profile(%{
               name: "Other",
               kind: :movies,
               handling: :anime,
               library_path: "/srv/media/kids"
             })

    assert "has already been taken" in errors_on(duplicate_root).library_path
  end

  test "ebook profiles accept only standard handling and can be listed" do
    assert {:ok, ebook} =
             Catalog.create_profile(%{name: "Ereader", kind: :ebook, handling: :standard})

    assert Catalog.list_profiles(:ebook) == [ebook]

    assert {:error, changeset} =
             Catalog.create_profile(%{name: "Anime", kind: :ebook, handling: :anime})

    assert errors_on(changeset).handling != []
  end

  test "assigns matching profiles and synchronizes legacy handling in one update" do
    movie =
      %Movie{}
      |> Movie.changeset(%{tmdb_id: 90_001, title: "Movie"})
      |> Repo.insert!()

    series =
      %{tmdb_id: 90_002, title: "Series"}
      |> Series.create_changeset()
      |> Repo.insert!()

    movie_anime = profile!(:movies, :anime)
    tv_anime = profile!(:tv, :anime)

    assert {:ok, assigned_movie} = Catalog.assign_profile(movie, movie_anime)
    assert {assigned_movie.profile_id, assigned_movie.media_profile} == {movie_anime.id, :anime}

    assert {:ok, assigned_series} = Catalog.assign_profile(series, tv_anime)
    assert {assigned_series.profile_id, assigned_series.media_profile} == {tv_anime.id, :anime}

    assert {:error, :wrong_profile_kind} = Catalog.assign_profile(movie, tv_anime)
    assert Repo.get!(Movie, movie.id).profile_id == movie_anime.id
  end

  test "movie profile assignment keeps every existing primary and part file fenced" do
    root = "/tmp/cinder-profile-fence-movies"

    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "Movie fence",
               kind: :movies,
               handling: :standard,
               library_path: root
             })

    movie = movie_fixture(%{file_path: "#{root}/Movie/Movie.mkv"})

    assert {:ok, movie} =
             seed_movie_state(movie, %{
               status: movie.status,
               part_file_paths: ["#{root}/Movie/Movie-cd2.mkv"]
             })

    assert {:ok, assigned} = Catalog.assign_profile(movie, profile)
    assert assigned.profile_id == profile.id

    assert {:error, :files_outside_profile_root} = Catalog.assign_profile(assigned, nil)
    assert Repo.reload!(assigned).profile_id == profile.id

    split_stack = movie_fixture(%{file_path: "#{root}/Split/Split.mkv"})

    assert {:ok, split_stack} =
             seed_movie_state(split_stack, %{
               status: split_stack.status,
               part_file_paths: ["/tmp/outside-profile/Split-cd2.mkv"]
             })

    assert {:error, :files_outside_profile_root} = Catalog.assign_profile(split_stack, profile)
    assert Repo.reload!(split_stack).profile_id == nil
    assert {:error, :in_use} = Catalog.delete_profile(profile)
  end

  test "series profile assignment keeps every episode primary and part file fenced" do
    root = "/tmp/cinder-profile-fence-tv"

    assert {:ok, profile} =
             Catalog.create_profile(%{
               name: "TV fence",
               kind: :tv,
               handling: :anime,
               library_path: root
             })

    series = series_fixture()
    season = season_fixture(series)
    episode = episode_fixture(season)

    assert {:ok, _episode} =
             Catalog.transition_episode(episode, %{
               file_path: "#{root}/Show/S01E01.mkv",
               part_file_paths: ["#{root}/Show/S01E01-part2.mkv"]
             })

    assert {:ok, assigned} = Catalog.assign_profile(series, profile)
    assert {assigned.profile_id, assigned.media_profile} == {profile.id, :anime}

    assert {:error, :files_outside_profile_root} = Catalog.assign_profile(assigned, nil)
    assert Repo.reload!(assigned).profile_id == profile.id

    outside = episode_fixture(season, %{episode_number: 2})

    assert {:ok, _episode} =
             Catalog.transition_episode(outside, %{
               file_path: "#{root}/Show/S01E02.mkv",
               part_file_paths: ["/tmp/outside-profile/S01E02-part2.mkv"]
             })

    assert {:error, :files_outside_profile_root} = Catalog.assign_profile(assigned, profile)
    assert Repo.reload!(assigned).profile_id == profile.id
  end

  # The operator's assignment, as both detail pages make it: published by default.
  describe "a published assignment" do
    test "a movie deleted mid-action is rejected and returns :stale_entry" do
      movie = movie_fixture()
      Repo.delete!(movie)

      assert Catalog.assign_profile(movie, profile!(:movies, :standard)) ==
               {:error, :stale_entry}
    end
  end

  defp profile!(kind, handling) do
    Catalog.list_profiles(kind) |> Enum.find(&(&1.handling == handling))
  end
end
