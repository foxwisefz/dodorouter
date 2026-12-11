defmodule DodoRouter.Repo.Migrations.UpgradeAttestoPhoenixTo419 do
  use Ecto.Migration

  def up do
    prefix = effective_prefix(nil)

    alter table(:attesto_authorization_codes, prefix: prefix) do
      add(:authorization_family_id, :string, size: 255)
    end
  end

  def down do
    prefix = effective_prefix(nil)

    alter table(:attesto_authorization_codes, prefix: prefix) do
      remove(:authorization_family_id)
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
