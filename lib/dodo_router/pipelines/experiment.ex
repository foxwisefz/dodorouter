defmodule DodoRouter.Pipelines.Experiment do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "pipeline_experiments" do
    field :router_id, :binary_id
    field :source_router_ids, {:array, :binary_id}, default: []
    field :baseline, :map
    field :name, :string
    field :definition, :map, redact: true
    field :status, :string
    timestamps(type: :utc_datetime_usec)
  end
end
