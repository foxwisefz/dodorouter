defmodule DodoRouter.Repo.Migrations.CreateClientApps do
  use Ecto.Migration

  def change do
    create table(:client_apps, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :lock_version, :integer, default: 1, null: false
      timestamps()
    end

    create unique_index(:client_apps, [:user_id, :name])

    create table(:client_app_routers, primary_key: false) do
      add :client_app_id, references(:client_apps, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :router_id, references(:routers, type: :binary_id, on_delete: :delete_all),
        primary_key: true
    end

    create index(:client_app_routers, [:router_id])
  end
end
