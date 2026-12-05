defmodule Cinder.Download.PolicyMarker do
  @moduledoc """
  The anime release-policy marker a movie or TV grab's release carries into its download intent
  (`Cinder.Download.grab_movie/2`, `Cinder.Download.grab_episodes/3`).
  """

  alias Cinder.Acquisition.{AnimePreferences, Release}
  alias Cinder.Catalog
  alias Cinder.Catalog.MediaProfile
  alias Cinder.Settings

  @doc """
  `release` with its anime policy snapshot settled for `title`, a movie or series. Under an Anime
  handling profile, or under an automatic anime fallback when the release already carries a
  snapshot, the release keeps a map snapshot it carries, or gets the one `title`'s anime
  preferences resolve to. There, an error of `AnimePreferences.resolve/2` comes back as it is,
  and a snapshot that is neither `nil` nor a map then answers
  `{:error, :invalid_release_policy_snapshot}`.
  Otherwise the snapshot is cleared.
  """
  @spec ensure(struct(), struct()) :: {:ok, struct()} | {:error, term()}
  def ensure(%Release{} = release, title) do
    summary = Catalog.media_profile_summary(title)

    cond do
      summary.effective == :anime ->
        mark_anime_policy(release, title)

      MediaProfile.auto_anime_fallback?(summary) and
          not is_nil(release.release_policy_snapshot) ->
        mark_anime_policy(release, title)

      true ->
        {:ok, %{release | release_policy_snapshot: nil}}
    end
  end

  defp mark_anime_policy(release, title) do
    with {:ok, policy} <- AnimePreferences.resolve(title, Settings.anime_defaults()) do
      put_anime_policy_marker(release, policy)
    end
  end

  defp put_anime_policy_marker(%Release{release_policy_snapshot: %{}} = release, _policy),
    do: {:ok, release}

  defp put_anime_policy_marker(%Release{release_policy_snapshot: nil} = release, policy) do
    {:ok, %{release | release_policy_snapshot: AnimePreferences.snapshot(policy, release)}}
  end

  defp put_anime_policy_marker(%Release{}, _policy),
    do: {:error, :invalid_release_policy_snapshot}
end
