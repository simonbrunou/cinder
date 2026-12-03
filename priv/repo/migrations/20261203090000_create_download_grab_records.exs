defmodule Cinder.Repo.Migrations.CreateDownloadGrabRecords do
  use Ecto.Migration

  # At most one row per download intent that completed with an owner row (#1981): which release a
  # grab submitted and which indexer source and indexer served it. Only
  # `Cinder.Download.IntentCompletion` writes it, and nothing deletes it. It has no foreign key on
  # purpose: a TV or book grab row is deleted when the grab closes and a movie's download fields
  # are cleared or replaced, and the record outlives them. It holds no link and no secret.
  def change do
    create table(:download_grab_records) do
      add :kind, :string,
        null: false,
        check: %{
          name: "download_grab_records_kind_valid",
          expr: "kind IN ('movie', 'episode', 'season_pack', 'book_target')"
        }

      add :target_id, :integer, null: false
      add :episode_ids, {:array, :integer}, null: false, default: []
      add :remote_id, :string, null: false

      add :protocol, :string,
        null: false,
        check: %{
          name: "download_grab_records_protocol_valid",
          expr: "protocol IN ('torrent', 'usenet')"
        }

      add :release_title, :string
      add :indexer_source, :string
      add :indexer_id, :integer

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:download_grab_records, [:kind, :target_id])
  end
end
