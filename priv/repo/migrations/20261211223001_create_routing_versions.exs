defmodule DodoRouter.Repo.Migrations.CreateRoutingVersions do
  use Ecto.Migration

  def change do
    create table(:routing_versions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :router_id, references(:routers, type: :binary_id, on_delete: :delete_all), null: false
      add :steps, {:array, :map}, null: false
      add :fail_on_context_overflow, :boolean, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:routing_versions, [:router_id, :inserted_at])
  end
end
