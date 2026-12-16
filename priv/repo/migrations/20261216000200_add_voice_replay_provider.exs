defmodule DodoRouter.Repo.Migrations.AddVoiceReplayProvider do
  use Ecto.Migration

  def change do
    alter table(:voice_replays) do
      add :provider, :string, null: false, default: "google"
    end
  end
end
