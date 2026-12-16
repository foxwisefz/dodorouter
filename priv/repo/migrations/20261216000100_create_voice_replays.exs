defmodule DodoRouter.Repo.Migrations.CreateVoiceReplays do
  use Ecto.Migration

  def change do
    create table(:voice_replays, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :source_log_id, references(:request_logs, type: :binary_id, on_delete: :delete_all),
        null: false

      add :status, :string, null: false
      add :model, :string, null: false
      add :tool_mode, :string, null: false
      add :warnings, {:array, :text}, null: false
      add :error, :text
      add :round_id, :binary_id
      add :calls, {:array, :map}
      add :results, {:array, :map}
      timestamps(type: :utc_datetime_usec)
    end

    create index(:voice_replays, [:source_log_id])
  end
end
