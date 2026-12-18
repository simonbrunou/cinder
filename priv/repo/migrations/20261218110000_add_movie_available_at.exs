defmodule Cinder.Repo.Migrations.AddMovieAvailableAt do
  use Ecto.Migration

  def change do
    alter table(:movies) do
      add :available_at, :utc_datetime
    end
  end
end
