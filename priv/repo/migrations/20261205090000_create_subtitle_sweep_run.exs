defmodule Cinder.Repo.Migrations.CreateSubtitleSweepRun do
  use Ecto.Migration

  # The last pass of the subtitle sweep (#2115): one row, id 1, that each pass overwrites, so the
  # sweep's schedule outlives a restart. Only `Cinder.Subtitles.Sweeper` writes this table.
  def change do
    create table(:subtitle_sweep_run, primary_key: false) do
      add :id, :integer, primary_key: true
      add :started_at, :utc_datetime, null: false
      # NULL until a pass finishes: a first pass that a restart cut short records only its start.
      add :finished_at, :utc_datetime
    end
  end
end
