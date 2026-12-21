defmodule DodoRouter.Applications.Collection do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "conversation_collections" do
    belongs_to :app, DodoRouter.Applications.ClientApp, type: :binary_id
    field :name, :string
    field :session_ids, {:array, :string}
    timestamps()
  end
end
