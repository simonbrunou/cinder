defmodule Cinder.Subtitles.Coverage do
  @moduledoc """
  Whether a subtitle covers a video file that holds several episodes (#2236). An OpenSubtitles ID
  match is listed for one episode, and its content can stop where that episode ends.

  The video's length is cut into two equal parts per episode, and at least one cue must start in
  each part. A cue that starts at or after the end of the video counts for none.
  """

  @parts_per_episode 2

  @doc "How many parts a file of `episodes` episodes is cut into."
  @spec parts(pos_integer()) :: pos_integer()
  def parts(episodes), do: episodes * @parts_per_episode

  @doc """
  The parts of a video of `duration_ms` holding `episodes` episodes in which none of `cues` (as
  `Cinder.Subtitles.Sync.Timing.cue_times/2` lists them) starts, numbered from 1. `[]` means the
  cues cover the file.
  """
  @spec empty_parts([{non_neg_integer(), non_neg_integer()}], pos_integer(), pos_integer()) ::
          [pos_integer()]
  def empty_parts(cues, duration_ms, episodes) do
    parts = parts(episodes)

    # A cue that starts at or after the end lands past the last part.
    filled = for {start_ms, _finish_ms} <- cues, do: div(start_ms * parts, duration_ms) + 1

    Enum.to_list(1..parts) -- Enum.uniq(filled)
  end
end
