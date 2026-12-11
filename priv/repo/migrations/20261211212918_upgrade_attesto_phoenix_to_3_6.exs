defmodule DodoRouter.Repo.Migrations.UpgradeAttestoPhoenixTo36 do
  use Ecto.Migration

  def change do
    prefix = effective_prefix(nil)

    alter table(:attesto_client_id_metadata, prefix: prefix) do
      modify(:url, :text, from: {:string, size: 255}, null: false)
    end
  end

  defp effective_prefix(explicit_prefix) do
    cond do
      is_binary(explicit_prefix) and byte_size(explicit_prefix) > 0 ->
        explicit_prefix

      migrator_prefix = Ecto.Migration.prefix() ->
        migrator_prefix

      true ->
        repo().config()[:migration_default_prefix]
    end
  end
end
