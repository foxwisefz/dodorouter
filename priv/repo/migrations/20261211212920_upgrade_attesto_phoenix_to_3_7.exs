defmodule DodoRouter.Repo.Migrations.UpgradeAttestoPhoenixTo37 do
  use Ecto.Migration

  def up do
    prefix = effective_prefix(nil)

    alter table(:attesto_authorization_codes, prefix: prefix) do
      # Existing successful family rows intentionally remain NULL. Runtime
      # correlates them with the refresh-token table, retaining the replay
      # marker while an unexpired family member exists and retiring it after
      # the family ends.
      add(:replay_retain_until, :utc_datetime)
    end
  end

  def down do
    prefix = effective_prefix(nil)
    table = qualify_table("attesto_authorization_codes", prefix)

    # A downgrade would restore cleanup based only on code/access-token
    # expiry. Lock out writers and reject it while any pending reservation or
    # refresh-family replay marker still depends on the new retention rule.
    repo().query!("LOCK TABLE " <> table <> " IN ACCESS EXCLUSIVE MODE", [], log: false)
    repo().query!("SET LOCAL row_security = off", [], log: false)

    %{rows: rows} =
      repo().query!(
        "SELECT 1 FROM " <>
          table <>
          " WHERE replay_retain_until IS NOT NULL" <>
          " OR (consumed_success = TRUE AND family_id IS NOT NULL AND family_id <> '') LIMIT 1",
        [],
        log: false
      )

    if rows != [] do
      raise "Cannot safely rollback 3.7 migration: authorization-code rows still retain " <>
              "claim-finalization or refresh-family replay state. Wait for bounded rows to " <>
              "expire and be swept, and explicitly revoke/retire unbounded families before " <>
              "deleting their markers; do not clear the deadline to force a rollback."
    end

    alter table(:attesto_authorization_codes, prefix: prefix) do
      remove(:replay_retain_until)
    end
  end

  defp effective_prefix(explicit_prefix) do
    cond do
      is_binary(explicit_prefix) and byte_size(explicit_prefix) > 0 ->
        explicit_prefix

      migrator_prefix = Ecto.Migration.prefix() ->
        to_string(migrator_prefix)

      repo_default = repo().config()[:migration_default_prefix] ->
        to_string(repo_default)

      true ->
        nil
    end
  end

  defp qualify_table(table, nil), do: quote_identifier(table)
  defp qualify_table(table, ""), do: quote_identifier(table)

  defp qualify_table(table, prefix),
    do: quote_identifier(prefix) <> "." <> quote_identifier(table)

  defp quote_identifier(identifier) do
    "\"" <> String.replace(to_string(identifier), "\"", "\"\"") <> "\""
  end
end
