defmodule DodoRouter.Repo.Migrations.AddGptLiveBackend do
  use Ecto.Migration

  def change do
    alter table(:routers) do
      add :gpt_live_backend, :string
    end
  end
end
