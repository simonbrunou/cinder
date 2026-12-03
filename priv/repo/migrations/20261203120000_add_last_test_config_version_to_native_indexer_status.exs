defmodule Cinder.Repo.Migrations.AddLastTestConfigVersionToNativeIndexerStatus do
  use Ecto.Migration

  # The `config_version` the last per-indexer Test ran under (#1779), beside `last_test`,
  # `last_test_code` and `last_test_at`. A row written before it holds null, which reads as a
  # Test from another `config_version`. No row is rewritten.
  def change do
    alter table(:native_indexer_status) do
      add :last_test_config_version, :integer
    end
  end
end
