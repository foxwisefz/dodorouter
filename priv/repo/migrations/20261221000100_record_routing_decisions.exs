defmodule DodoRouter.Repo.Migrations.RecordRoutingDecisions do
  use Ecto.Migration

  def change do
    alter table(:routing_versions) do
      add :after_steps, {:array, :map}
      add :after_fail_on_context_overflow, :boolean
      add :source, :string, null: false, default: "manual"
      add :source_id, :binary_id
      add :actor_id, references(:users, type: :binary_id, on_delete: :nilify_all)
    end
  end
end
