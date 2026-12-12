defmodule DodoRouter.Repo.Migrations.CreateGeminiVoiceClips do
  use Ecto.Migration

  def change do
    create table(:gemini_voice_clips, primary_key: false) do
      add :log_id, references(:request_logs, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :side, :string, primary_key: true
      add :wav, :binary, null: false
    end
  end
end
