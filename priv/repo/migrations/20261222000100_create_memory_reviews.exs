defmodule DodoRouter.Repo.Migrations.CreateMemoryReviews do
  use Ecto.Migration

  def change do
    create table(:memory_reviews, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :session_id, :text, null: false
      add :router_ids, {:array, :binary_id}, null: false
      add :model, :text, null: false
      add :provider, :text, null: false
      add :estimate_usd, :float, null: false
      add :budget_usd, :float, null: false
      add :result, :map
      add :review, :string
      timestamps(type: :utc_datetime_usec)
    end

    create index(:memory_reviews, [:user_id, :session_id, :inserted_at])
  end
end
