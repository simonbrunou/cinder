defmodule Cinder.Library.PolicyVerifierTest do
  use ExUnit.Case, async: true

  import Mox

  alias Cinder.Library.PolicyVerifier

  setup :verify_on_exit!

  test "known missing embedded subtitles are a confirmed mismatch" do
    assert {:mismatch, %{source: "a.mkv", missing_embedded_subtitles: ["fr"]}} =
             verify(policy_report(audio: ["ja", "fr"], subtitles: []))
  end

  test "probe failure or unknown evidence that could satisfy a missing language is unavailable" do
    assert {:unavailable, :media_info_not_configured} =
             PolicyVerifier.verify_sources(["a.mkv"], policy_snapshot(), nil)

    expect(Cinder.Library.MediaInfoMock, :probe_policy, fn "a.mkv" -> {:error, :timeout} end)

    assert {:unavailable, {:probe_failed, "a.mkv", :timeout}} =
             PolicyVerifier.verify_sources(
               ["a.mkv"],
               policy_snapshot(),
               Cinder.Library.MediaInfoMock
             )

    assert {:unavailable, {:unprobeable_audio, "a.mkv"}} =
             verify(policy_report(audio: ["ja"], subtitles: ["fr"], audio_unknown?: true))

    assert {:unavailable, {:unprobeable_subtitles, "a.mkv"}} =
             verify(
               policy_report(
                 audio: ["ja", "fr"],
                 subtitles: [],
                 subtitle_unknown?: true
               )
             )
  end

  test "probe failure evidence drops raw stderr, absolute paths, and arbitrary strings" do
    source = "/downloads/private/a.mkv"
    stderr = "#{source}: token=secret: invalid data"

    expect(Cinder.Library.MediaInfoMock, :probe_policy, 2, fn
      ^source -> {:error, {:ffprobe_exit, 7, stderr}}
      "b.mkv" -> {:error, "token=secret"}
    end)

    assert {:unavailable, {:probe_failed, "a.mkv", {:ffprobe_exit, 7}}} =
             result =
             PolicyVerifier.verify_sources(
               [source],
               policy_snapshot(),
               Cinder.Library.MediaInfoMock
             )

    refute inspect(result) =~ source
    refute inspect(result) =~ stderr
    refute inspect(result) =~ "secret"

    assert {:unavailable, {:probe_failed, "b.mkv", :probe_error}} =
             PolicyVerifier.verify_sources(
               ["b.mkv"],
               policy_snapshot(),
               Cinder.Library.MediaInfoMock
             )
  end

  test "nil or soft-only snapshots need no probe" do
    assert {:ok, %{}} =
             PolicyVerifier.verify_sources(["a.mkv"], nil, Cinder.Library.MediaInfoMock)

    assert {:ok, %{}} =
             PolicyVerifier.verify_sources(
               ["a.mkv"],
               policy_snapshot([], []),
               Cinder.Library.MediaInfoMock
             )
  end

  defp verify(report) do
    expect(Cinder.Library.MediaInfoMock, :probe_policy, fn "a.mkv" -> {:ok, report} end)
    PolicyVerifier.verify_sources(["a.mkv"], policy_snapshot(), Cinder.Library.MediaInfoMock)
  end

  defp policy_snapshot(audio \\ ["ja", "fr"], subtitles \\ ["fr"]) do
    %{
      "version" => 1,
      "required_audio_languages" => audio,
      "required_embedded_subtitle_languages" => subtitles,
      "release_group" => "subsplease",
      "release_title" => "Anime.Release"
    }
  end

  defp policy_report(overrides) do
    Map.merge(
      %{audio: [], subtitles: [], audio_unknown?: false, subtitle_unknown?: false},
      Map.new(overrides)
    )
  end
end
