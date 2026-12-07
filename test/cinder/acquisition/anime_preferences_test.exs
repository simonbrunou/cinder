defmodule Cinder.Acquisition.AnimePreferencesTest do
  use Cinder.DataCase, async: true

  alias Cinder.Acquisition.{AnimePreferences, Release}
  alias Cinder.Catalog.Series
  alias Cinder.Download.Intent

  @defaults %{
    subtitle_languages: ["fr", "en"],
    embedded_subtitle_mode: :prefer,
    preferred_groups: ["subsplease"],
    blocked_groups: ["badgroup"],
    group_fallback_delay: 86_400
  }

  test "the Audio pick derives the hard audio requirement" do
    base = %Series{original_language: "jpn"}

    assert {:ok, %{required_audio_languages: ["ja"]}} =
             AnimePreferences.resolve(%{base | preferred_language: "original"}, @defaults)

    assert {:ok, %{required_audio_languages: ["fr"]}} =
             AnimePreferences.resolve(%{base | preferred_language: "french"}, @defaults)

    assert {:ok, %{required_audio_languages: ["ja", "fr"]}} =
             AnimePreferences.resolve(%{base | preferred_language: "dual"}, @defaults)

    assert {:ok, %{required_audio_languages: []}} =
             AnimePreferences.resolve(%{base | preferred_language: "any"}, @defaults)
  end

  describe "group_wait/3" do
    @now ~U[2026-07-13 12:00:00Z]

    defp waiting_policy(groups), do: %{preferred_groups: groups, group_fallback_delay: 3_600}

    test "no preferred groups means nothing waits, dated or not" do
      assert AnimePreferences.group_wait(%Release{group: "Other"}, waiting_policy([]), @now) ==
               :eligible
    end
  end

  test "a standard intent exposes no release policy snapshot by default" do
    intent =
      %Intent{}
      |> Intent.changeset(%{
        operation_key: "standard:#{System.unique_integer([:positive])}",
        kind: :movie,
        target_id: System.unique_integer([:positive]),
        protocol: :torrent,
        release: %{"title" => "Movie.1080p-GROUP"}
      })
      |> Repo.insert!()

    assert %Intent{release_policy_snapshot: nil} = intent
  end
end
