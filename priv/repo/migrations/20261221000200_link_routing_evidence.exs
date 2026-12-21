defmodule DodoRouter.Repo.Migrations.LinkRoutingEvidence do
  use Ecto.Migration

  def change do
    alter table(:routing_versions) do
      add :source_run_id, :binary_id
      add :evidence, :map
    end
  end
end
