defmodule DodoRouter.Repo.Migrations.TimeVoiceClips do
  use Ecto.Migration

  def change do
    alter table(:gemini_voice_clips) do
      add :started_at_ms, :bigint
      add :duration_ms, :integer
    end
  end
end
