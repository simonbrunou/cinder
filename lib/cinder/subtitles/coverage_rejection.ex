defmodule Cinder.Subtitles.CoverageRejection do
  @moduledoc """
  The OpenSubtitles ID matches `Cinder.Subtitles` downloaded for a video file that holds several
  episodes and refused because their cues do not cover it (`Cinder.Subtitles.Coverage`, #2236).

  One row per video, language and OpenSubtitles file. The video is its moviehash, or its path when
  it has none: the same subtitle can be right for a file that holds only its episode, so
  `Cinder.Subtitles.DownloadRejection`, which holds a file for every video, does not store it.

  A refusal holds for 30 days from the last time the file was refused. While 3 hold for one video
  and language, no ID match is downloaded for that pair, which bounds what a fetch on every sweep
  can take from the daily quota. A hash match is not looked up here.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Cinder.Repo

  @holds_days 30
  @max_held 3

  @type t :: %__MODULE__{}

  schema "subtitle_coverage_rejections" do
    field :video, :string
    field :language, :string
    field :file_id, :string
    field :rejected_at, :utc_datetime
  end

  @doc """
  The ID matches of `results` that may be downloaded for `video` and `language`: the ones no held
  refusal names, or none while #{@max_held} refusals hold for that pair.
  """
  @spec without_held([map()], String.t(), String.t()) :: [map()]
  def without_held(results, video, language) do
    since = DateTime.add(DateTime.utc_now(:second), -@holds_days, :day)

    held =
      Repo.all(
        from rejection in __MODULE__,
          where:
            rejection.video == ^video and rejection.language == ^language and
              rejection.rejected_at > ^since,
          select: rejection.file_id
      )

    if length(held) >= @max_held,
      do: [],
      else: Enum.reject(results, &(to_string(&1.file_id) in held))
  end

  @doc """
  Records that `file_id` was refused for `video` and `language` now. A repeat refreshes the date. A
  failed write is logged and the fetch goes on: the next one may download the file again.
  """
  @spec reject(term(), String.t(), String.t()) :: :ok
  def reject(file_id, video, language) do
    Repo.insert!(
      %__MODULE__{
        video: video,
        language: language,
        file_id: to_string(file_id),
        rejected_at: DateTime.utc_now(:second)
      },
      on_conflict: {:replace, [:rejected_at]},
      conflict_target: [:video, :language, :file_id]
    )

    :ok
  rescue
    error ->
      Logger.warning("subtitle coverage rejection store failed: #{inspect(error)}")
      :ok
  end
end
