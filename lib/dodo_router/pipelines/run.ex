defmodule DodoRouter.Pipelines.Run do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "pipeline_runs" do
    field :experiment_id, :binary_id
    field :name, :string
    field :scenario, :integer
    field :variant, :integer
    field :label, :string
    field :status, :string
    field :stages, {:array, :map}, default: [], redact: true
    field :ratings, {:array, :map}, default: []
    field :error, :string
    field :wav, :binary, load_in_query: false, redact: true
  end
end
