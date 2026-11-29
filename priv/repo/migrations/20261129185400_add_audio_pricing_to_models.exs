defmodule DodoRouter.Repo.Migrations.AddAudioPricingToModels do
  use Ecto.Migration

  def change do
    alter table(:models) do
      add :audio_input_price_per_million, :decimal
      add :audio_output_price_per_million, :decimal
    end
  end
end
