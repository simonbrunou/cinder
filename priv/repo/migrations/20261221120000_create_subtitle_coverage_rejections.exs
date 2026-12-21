defmodule Cinder.Repo.Migrations.CreateSubtitleCoverageRejections do
  use Ecto.Migration

  # #2236: an OpenSubtitles match for one episode was saved as the subtitle of a video file that
  # holds several. One whose cues leave part of the file empty is now refused, and kept here with
  # the video and the language it was refused for. Only `Cinder.Subtitles.CoverageRejection`
  # writes this table.
  def change do
    create table(:subtitle_coverage_rejections) do
      add :video, :string, null: false
      add :language, :string, null: false
      add :file_id, :string, null: false
      add :rejected_at, :utc_datetime, null: false
    end

    create unique_index(:subtitle_coverage_rejections, [:video, :language, :file_id])
  end
end
