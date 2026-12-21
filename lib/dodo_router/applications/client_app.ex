defmodule DodoRouter.Applications.ClientApp do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "client_apps" do
    field :name, :string
    field :lock_version, :integer, default: 1
    belongs_to :user, DodoRouter.Accounts.User

    many_to_many :routers, DodoRouter.Routers.Router,
      join_through: "client_app_routers",
      on_replace: :delete

    timestamps()
  end
end
