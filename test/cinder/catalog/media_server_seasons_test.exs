defmodule Cinder.Catalog.MediaServerSeasonsTest do
  use ExUnit.Case, async: true

  alias Cinder.Catalog.MediaServerSeasons

  # A normalized TMDB series (`Cinder.Catalog.TMDB` `get_series/1`) listing specials, seasons of
  # 10, 10 and 8 episodes, and a season 4 with no count. `last` and `next` are the
  # `{season, episode}` of its last and next episodes to air, or nil.
  defp series(last, next) do
    %{
      seasons: [
        %{season_number: 0, episode_count: 3},
        %{season_number: 1, episode_count: 10},
        %{season_number: 2, episode_count: 10},
        %{season_number: 3, episode_count: 8},
        %{season_number: 4, episode_count: nil}
      ],
      last_episode_to_air: episode(last),
      next_episode_to_air: episode(next)
    }
  end

  defp episode(nil), do: nil
  defp episode({season, number}), do: %{season_number: season, episode_number: number}

  describe "coverage/3" do
    test "a season with no episode_count is never complete" do
      assert MediaServerSeasons.coverage(series({2, 8}, {2, 9}), 4, 12) == {:incomplete, nil}

      assert MediaServerSeasons.coverage(
               %{seasons: [%{season_number: 1, episode_count: 0}]},
               1,
               0
             ) ==
               {:incomplete, 0}
    end
  end
end
