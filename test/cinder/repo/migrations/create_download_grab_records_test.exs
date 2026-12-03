unless Code.ensure_loaded?(Cinder.Repo.Migrations.CreateDownloadGrabRecords) do
  Code.require_file(
    Path.expand(
      "../../../../priv/repo/migrations/20261203090000_create_download_grab_records.exs",
      __DIR__
    )
  )
end

defmodule Cinder.Repo.Migrations.CreateDownloadGrabRecordsTest do
  use ExUnit.Case, async: false

  alias Cinder.MigrationRepoHelpers
  alias Cinder.Repo.Migrations.CreateDownloadGrabRecords
  alias Ecto.Adapters.SQL

  defmodule Repo do
    use Ecto.Repo, otp_app: :cinder, adapter: Ecto.Adapters.SQLite3
  end

  @version 20_261_203_090_000

  setup do
    database =
      Path.join(
        System.tmp_dir!(),
        "cinder-grab-records-migration-#{System.unique_integer([:positive])}.db"
      )

    MigrationRepoHelpers.start_repo!(Repo,
      database: database,
      telemetry_prefix: [:cinder, :grab_records_migration_test]
    )

    on_exit(fn -> File.rm(database) end)
    :ok
  end

  test "creates the record table with the kind, target, download, title and indexer columns" do
    :ok = Ecto.Migrator.up(Repo, @version, CreateDownloadGrabRecords, log: false)

    # SQLite reports no NOT NULL on an INTEGER PRIMARY KEY, the rowid alias.
    assert query!(
             "SELECT name, type, \"notnull\" FROM pragma_table_info('download_grab_records')"
           ).rows ==
             [
               ["id", "INTEGER", 0],
               ["kind", "TEXT", 1],
               ["target_id", "INTEGER", 1],
               ["episode_ids", "TEXT", 1],
               ["remote_id", "TEXT", 1],
               ["protocol", "TEXT", 1],
               ["release_title", "TEXT", 0],
               ["indexer_source", "TEXT", 0],
               ["indexer_id", "INTEGER", 0],
               ["inserted_at", "TEXT", 1]
             ]

    assert query!("SELECT name FROM pragma_index_list('download_grab_records')").rows ==
             [["download_grab_records_kind_target_id_index"]]

    assert query!("SELECT * FROM pragma_foreign_key_list('download_grab_records')").rows == []
  end

  test "refuses a kind or protocol outside the intent's" do
    :ok = Ecto.Migrator.up(Repo, @version, CreateDownloadGrabRecords, log: false)

    insert = fn kind, protocol ->
      SQL.query(
        Repo,
        """
        INSERT INTO download_grab_records (kind, target_id, remote_id, protocol, inserted_at)
        VALUES (?, 1, 'r', ?, '2026-12-03T00:00:00Z')
        """,
        [kind, protocol]
      )
    end

    for kind <- ~w(movie episode season_pack book_target),
        do: assert({:ok, _} = insert.(kind, "usenet"))

    assert {:ok, _} = insert.("movie", "torrent")
    assert {:error, %Exqlite.Error{}} = insert.("series", "torrent")
    assert {:error, %Exqlite.Error{}} = insert.("movie", "ftp")
  end

  test "down drops the table" do
    :ok = Ecto.Migrator.up(Repo, @version, CreateDownloadGrabRecords, log: false)
    :ok = Ecto.Migrator.down(Repo, @version, CreateDownloadGrabRecords, log: false)

    assert query!("SELECT name FROM sqlite_master WHERE name = 'download_grab_records'").rows ==
             []
  end

  defp query!(sql, params \\ []), do: SQL.query!(Repo, sql, params)
end
