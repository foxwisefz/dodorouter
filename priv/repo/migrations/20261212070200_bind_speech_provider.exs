defmodule DodoRouter.Repo.Migrations.BindSpeechProvider do
  use Ecto.Migration

  def change do
    alter table(:routers) do
      add :speech_provider_key_id,
          references(:provider_keys, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:routers, [:speech_provider_key_id])
  end
end
