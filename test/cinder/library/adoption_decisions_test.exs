defmodule Cinder.Library.AdoptionDecisionsTest do
  # Pure decision-building extracted from the adoption LiveView: candidates plus
  # the operator's selections/decisions in, confirmed candidates or migration
  # commands out. No filesystem, TMDB, or catalog access.
  use ExUnit.Case, async: true

  alias Cinder.Library.Adoption

  describe "confirmed_candidates/2" do
    test "an empty or missing selection confirms nothing" do
      candidates = [movie_candidate(1)]

      assert Adoption.confirmed_candidates(candidates, %{}) == []
      assert Adoption.confirmed_candidates(candidates, %{"selected" => []}) == []
    end

    test "malformed parts payloads are ignored" do
      file = held_file(7, part_candidates: [part(1, 2, "Two")])
      candidates = [series_candidate(5, [file])]

      for parts <- ["junk", %{"5" => "junk"}, %{"other" => %{"7" => "2"}}] do
        params = %{"selected" => ["5"], "parts" => parts}

        assert [%{files: [confirmed]}] = Adoption.confirmed_candidates(candidates, params)
        assert confirmed.status == :unmatched
      end
    end

    test "ambiguous candidates are confirmed only with a chosen TMDB id" do
      candidates = [ambiguous_candidate(4)]

      assert [%{id: 4, chosen_tmdb_id: 42}] =
               Adoption.confirmed_candidates(candidates, %{"chosen" => %{"4" => "42"}})

      assert Adoption.confirmed_candidates(candidates, %{}) == []
      assert Adoption.confirmed_candidates(candidates, %{"chosen" => %{"4" => ""}}) == []
      assert Adoption.confirmed_candidates(candidates, %{"chosen" => %{"4" => "abc"}}) == []
      assert Adoption.confirmed_candidates(candidates, %{"chosen" => "junk"}) == []
    end
  end

  describe "confirmed_migration_commands/3" do
    test "blocked and already-managed buckets never produce commands" do
      buckets =
        buckets(
          blocked: [migration_candidate(8, :blocked)],
          already_managed: [migration_candidate(9, :already_managed)]
        )

      selected = MapSet.new([8, 9])
      decisions = %{8 => "fold", 9 => "part"}

      assert Adoption.confirmed_migration_commands(buckets, selected, decisions) == []
    end
  end

  defp movie_candidate(id, attrs \\ %{}) do
    Map.merge(
      %{
        id: id,
        kind: :movie,
        status: :auto_matched,
        title: "Movie #{id}",
        year: 2020,
        match: %{tmdb_id: 100 + id, title: "Movie #{id}", year: 2020, poster_path: nil},
        candidates: [],
        reason: nil
      },
      attrs
    )
  end

  defp ambiguous_candidate(id) do
    movie_candidate(id, %{
      status: :ambiguous,
      match: nil,
      candidates: [
        %{tmdb_id: 42, title: "Movie #{id}", year: 2019, poster_path: nil},
        %{tmdb_id: 77, title: "Movie #{id}", year: 2020, poster_path: nil}
      ]
    })
  end

  defp series_candidate(id, files) do
    %{
      id: id,
      kind: :series,
      status: :auto_matched,
      title: "Show #{id}",
      year: 2020,
      match: %{tmdb_id: 100 + id, title: "Show #{id}", year: 2020, poster_path: nil},
      candidates: [],
      files: files,
      reason: nil
    }
  end

  defp held_file(id, attrs) do
    Map.merge(
      %{
        id: id,
        path: "/tv/Show/Show.S01E0#{id}.mkv",
        season_number: 1,
        episode_numbers: [id],
        status: :unmatched,
        mappings: [],
        part_candidates: [],
        part_of: nil,
        reason: {:episode_not_found, [%{season_number: 1, episode_number: id}]}
      },
      Map.new(attrs)
    )
  end

  defp part(season, episode, title),
    do: %{season_number: season, episode_number: episode, title: title}

  defp migration_candidate(id, status) do
    %{id: id, key: "key-#{id}", status: status, title: "Title #{id}", path: "/media/#{id}.mkv"}
  end

  defp buckets(overrides) do
    Map.merge(
      %{ready: [], needs_decision: [], blocked: [], already_managed: []},
      Map.new(overrides)
    )
  end
end
