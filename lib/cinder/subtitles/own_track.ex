defmodule Cinder.Subtitles.OwnTrack do
  @moduledoc """
  The video's own subtitle track in a wanted language, preferred over a downloaded one
  (`specs/069-subtitle-timing-rules`, option C). It comes with the video, so it is timed to exactly
  this cut: the lines a downloaded file has for a scene the video trims are not in it.

  Only a full dialogue track qualifies: the exact language (an ambiguous generic tag such as "chi"
  for a Cantonese request does not, nor a "por" track for a "pt-br" request), not forced, and at
  least #{200} cues, which rules out signs and songs tracks. A track that is not for the hearing
  impaired is preferred, then the longest.

  The same minimum tells a sparse track from a full one (`sparse?/2`), for the fallback that takes
  shorter tracks when OpenSubtitles gives no file it can use. `outnumbered?/2` compares the default
  track with a sidecar for the same fallback.
  """

  alias Cinder.Subtitles.WantedLanguage

  @min_cues 200

  # A sparse track holds under a tenth of the cues of the file's longest track (#2237).
  @sparse_ratio 10

  @doc """
  Whether to look at the file's tracks (which reads the whole file) before searching OpenSubtitles.

  At import (`fresh: true`), always: a movie's criteria are built from the record as it was before
  this file landed, so its recorded streams describe the previous file or nothing. The answer is kept
  per file (`Cinder.Subtitles.TrackProbe`), so later sweeps of the same file read it from there.
  Otherwise only when the import probe recorded a stream in `language`. That list also counts
  image-based (PGS) streams, so a match is necessary, not sufficient: `select/2` decides on the
  text tracks.
  """
  @spec wanted?(map(), String.t()) :: boolean()
  def wanted?(%{fresh: true}, _language), do: true

  def wanted?(criteria, language) do
    case Map.get(criteria, :embedded_subtitles) do
      codes when is_list(codes) ->
        Enum.any?(codes, &(WantedLanguage.track(language, &1) == :exact))

      _unknown ->
        false
    end
  end

  @doc "The best qualifying text track for `language`, or nil."
  @spec select([map()], String.t()) :: map() | nil
  def select(tracks, language) do
    tracks
    |> Enum.filter(fn track ->
      WantedLanguage.track(language, track.language) == :exact and not track.forced? and
        Map.get(track, :packet_count, 0) >= @min_cues
    end)
    |> Enum.sort_by(fn track ->
      {Map.get(track, :hearing_impaired?, false), -Map.get(track, :packet_count, 0)}
    end)
    |> List.first()
  end

  @doc """
  Whether `track` holds so few cues beside the longest of `tracks`, the file's text tracks, that
  it is taken for a part of the dialogue, such as the on-screen signs (#2237). Its count is under
  #{@min_cues} and under a tenth of the file's largest count, which is at least #{@min_cues}.
  A count is the probe's `packet_count`: the text is not read, so this is a guess.

  The largest count can be that of any text track: the only full one can be forced or for the
  hearing impaired. A count of 0 or an absent one means the probe could not count, so such a track
  is never sparse. A file with no track of #{@min_cues} cues has no sparse track.
  """
  @spec sparse?(map(), [map()]) :: boolean()
  def sparse?(track, tracks) do
    count = cue_count(track)
    largest = tracks |> Enum.map(&cue_count/1) |> Enum.max(fn -> 0 end)

    count > 0 and count < @min_cues and largest >= @min_cues and count * @sparse_ratio < largest
  end

  @doc """
  Whether `track`, as a translation source, holds under half the `cues` of a sidecar that could be
  translated instead (#2232): a default track of 95 cues beside a sidecar of 1,899. `sparse?/2`
  cannot tell such a track when the file has no longer one. A count of 0 or an absent one is
  unknown, so that track is never outnumbered.
  """
  @spec outnumbered?(map(), non_neg_integer()) :: boolean()
  def outnumbered?(track, cues) do
    count = cue_count(track)
    count > 0 and count * 2 < cues
  end

  defp cue_count(track), do: Map.get(track, :packet_count, 0)
end
