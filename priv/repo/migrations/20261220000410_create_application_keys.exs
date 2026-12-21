defmodule DodoRouter.Repo.Migrations.CreateApplicationKeys do
  use Ecto.Migration

  def change do
    create table(:application_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :client_app_id, references(:client_apps, type: :binary_id, on_delete: :delete_all),
        null: false

      add :name, :string, null: false
      add :prefix, :string, null: false
      add :digest, :string, null: false
      add :all_routes, :boolean, default: false, null: false
      add :route_ids, {:array, :uuid}, default: [], null: false
      add :revoked_at, :utc_datetime
      timestamps()
    end

    create unique_index(:application_keys, [:digest])
    create index(:application_keys, [:client_app_id])
  end
end
