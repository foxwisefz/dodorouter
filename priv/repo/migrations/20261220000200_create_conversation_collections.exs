defmodule DodoRouter.Repo.Migrations.CreateConversationCollections do
  use Ecto.Migration

  def change do
    create table(:conversation_collections, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :app_id, references(:client_apps, type: :binary_id, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :session_ids, {:array, :text}, null: false
      timestamps()
    end

    create unique_index(:conversation_collections, [:app_id, :name])
  end
end
