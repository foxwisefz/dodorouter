defmodule DodoRouter.Repo.Migrations.CreateConversationExperiments do
  use Ecto.Migration

  def change do
    create table(:conversation_experiments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :router_ids, {:array, :binary_id}, null: false
      add :name, :string, null: false
      add :session_id, :string, null: false
      add :mode, :string, null: false
      add :model, :string, null: false
      add :result, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:conversation_experiments, [:user_id, :inserted_at])
  end
end
