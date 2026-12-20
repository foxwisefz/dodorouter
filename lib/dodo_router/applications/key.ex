defmodule DodoRouter.Applications.Key do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "application_keys" do
    belongs_to :client_app, DodoRouter.Applications.ClientApp
    field :name, :string
    field :prefix, :string
    field :digest, :string, redact: true, load_in_query: false
    field :all_routes, :boolean
    field :route_ids, {:array, :binary_id}
    field :revoked_at, :utc_datetime
    timestamps()
  end
end
