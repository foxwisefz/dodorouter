defmodule DodoRouter.Repo.Migrations.UpgradeAttestoPhoenixTo42 do
  @moduledoc false

  use Ecto.Migration

  def up do
    prefix = effective_prefix(nil)

    alter table(:attesto_logout_sessions, prefix: prefix) do
      # Add delivery_id as nullable for the deterministic legacy-row backfill;
      # it becomes required before the migration commits.
      add(:delivery_id, :string, size: 255)
      add(:lease_id, :string, size: 255)
      add(:lease_expires_at, :utc_datetime)
      add(:delivery_attempts, :integer, null: false, default: 0)
    end

    table = qualify_table("attesto_logout_sessions", prefix)

    # The existing UUID primary key is already stable and unique. Reusing its
    # text representation avoids a database-extension dependency and gives
    # every pre-upgrade handoff an immutable delivery identifier.
    execute("UPDATE " <> table <> " SET delivery_id = id::text WHERE delivery_id IS NULL")

    alter table(:attesto_logout_sessions, prefix: prefix) do
      # A database default keeps 4.1 writers inserting during a rolling
      # upgrade; 4.2 writers always supply their own identifier. md5 over
      # random() and the clock needs no extension on any supported PostgreSQL.
      modify(:delivery_id, :string,
        size: 255,
        null: false,
        default: fragment("md5(random()::text || clock_timestamp()::text)")
      )
    end

    create(unique_index(:attesto_logout_sessions, [:delivery_id], prefix: prefix))
    create(index(:attesto_logout_sessions, [:lease_expires_at], prefix: prefix))
    create(index(:attesto_logout_sessions, [:lease_id, :delivery_id], prefix: prefix))
  end

  def down do
    prefix = effective_prefix(nil)
    table = qualify_table("attesto_logout_sessions", prefix)

    # Do not discard an in-flight worker's ownership marker. A rollback is
    # safe after workers stop and every claim is acknowledged or released.
    repo().query!("LOCK TABLE " <> table <> " IN ACCESS EXCLUSIVE MODE", [], log: false)
    repo().query!("SET LOCAL row_security = off", [], log: false)

    %{rows: rows} =
      repo().query!(
        "SELECT 1 FROM " <> table <> " WHERE lease_id IS NOT NULL LIMIT 1",
        [],
        log: false
      )

    if rows != [] do
      raise "Cannot safely rollback 4.2 migration: logout deliveries still carry " <>
              "active or unreleased lease ownership. Stop delivery workers and acknowledge " <>
              "or release every lease before retrying the rollback."
    end

    drop(index(:attesto_logout_sessions, [:lease_id, :delivery_id], prefix: prefix))
    drop(index(:attesto_logout_sessions, [:lease_expires_at], prefix: prefix))
    drop(index(:attesto_logout_sessions, [:delivery_id], prefix: prefix))

    alter table(:attesto_logout_sessions, prefix: prefix) do
      remove(:lease_expires_at)
      remove(:lease_id)
      remove(:delivery_attempts)
      remove(:delivery_id)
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
