defmodule DodoRouter.Repo.Migrations.AddPipelineTrialProvenance do
  use Ecto.Migration

  def change do
    alter table(:pipeline_experiments) do
      add :source_router_ids, {:array, :binary_id}, default: [], null: false
      add :baseline, :map
    end

    alter table(:pipeline_runs) do
      add :scenario, :integer
      add :variant, :integer
    end
  end
end
