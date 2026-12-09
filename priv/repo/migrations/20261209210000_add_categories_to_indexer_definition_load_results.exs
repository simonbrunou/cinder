defmodule Cinder.Repo.Migrations.AddCategoriesToIndexerDefinitionLoadResults do
  use Ecto.Migration

  # The category names a definition copy lists (#2151), which the Add indexer list filters on.
  # A row written before it holds the empty list. No row is rewritten: the loader's revision
  # rises with this column, so the boot re-check writes a new row for each copy.
  def change do
    alter table(:indexer_definition_load_results) do
      add :categories, {:array, :string}, null: false, default: []
    end
  end
end
