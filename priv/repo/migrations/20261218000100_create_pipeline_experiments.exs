defmodule DodoRouter.Repo.Migrations.CreatePipelineExperiments do
  use Ecto.Migration

  def change do
    create table(:pipeline_experiments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :router_id, references(:routers, type: :binary_id, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :definition, :map, null: false
      add :status, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:pipeline_experiments, [:router_id, :inserted_at])

    create table(:pipeline_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :experiment_id,
          references(:pipeline_experiments, type: :binary_id, on_delete: :delete_all), null: false

      add :name, :string, null: false
      add :label, :string, null: false
      add :status, :string, null: false
      add :stages, {:array, :map}, default: [], null: false
      add :ratings, {:array, :map}, default: [], null: false
      add :error, :string
      add :wav, :binary
    end

    create unique_index(:pipeline_runs, [:experiment_id, :label])
  end
end
