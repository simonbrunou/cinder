defmodule Cinder.Repo.Migrations.CreateSubtitleDownloadRejections do
  use Ecto.Migration

  # #2232: a downloaded subtitle that failed the timing check was downloaded again on every sweep.
  # Its OpenSubtitles file is kept here with the reason and the date of its last rejection. Only
  # `Cinder.Subtitles.DownloadRejection` writes this table.
  def change do
    create table(:subtitle_download_rejections, primary_key: false) do
      add :file_id, :string, primary_key: true, null: false
      add :reason, :string, null: false
      add :rejected_at, :utc_datetime, null: false
    end
  end
end
