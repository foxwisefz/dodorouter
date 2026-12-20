defmodule DodoRouter.Applications.Collections do
  @moduledoc "Named bookmarks for conversation IDs. Recheck current application membership on every read."
  import Ecto.Query
  import Ecto.Changeset

  alias DodoRouter.{
    Applications,
    Applications.Collection,
    Applications.ClientApp,
    Repo,
    Traces.Conversations
  }

  defp owned(scope, app_id) do
    from c in Collection,
      join: a in ClientApp,
      on: c.app_id == a.id,
      where: a.user_id == ^scope.user.id and c.app_id == ^app_id
  end

  def list(scope, app_id) do
    Repo.all(
      from c in owned(scope, app_id),
        order_by: [desc: c.inserted_at, asc: c.name],
        select: %{id: c.id, name: c.name, size: fragment("cardinality(?)", c.session_ids)}
    )
  end

  def search(scope, app_id, term) do
    case Applications.get(scope, app_id) do
      nil -> []
      app -> Conversations.list(scope, Enum.map(app.routers, & &1.id), term, 30, 0)
    end
  end

  defp visible(scope, app, sessions) do
    Conversations.list(scope, Enum.map(app.routers, & &1.id), "", 20, 0, {:sessions, sessions})
  end

  def open(scope, app_id, id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %ClientApp{} = app <- Applications.get(scope, app_id),
         %Collection{} = c <- Repo.get(owned(scope, app_id), uuid) do
      rows = visible(scope, app, c.session_ids)
      {:ok, %{id: c.id, name: c.name, missing: length(c.session_ids) - length(rows)}, rows}
    else
      _ -> :error
    end
  end

  def open(_, _, _), do: :error

  def create(scope, app_id, name, sessions)
      when is_binary(name) and is_list(sessions) and length(sessions) in 1..20 do
    with %ClientApp{} = app <- Applications.get(scope, app_id),
         true <- Enum.all?(sessions, &is_binary/1),
         true <- length(visible(scope, app, sessions)) == length(sessions) do
      %Collection{app_id: app_id, session_ids: sessions}
      |> change(name: String.trim(name))
      |> validate_required(:name)
      |> validate_length(:name, max: 80)
      |> unique_constraint(:name, name: :conversation_collections_app_id_name_index)
      |> foreign_key_constraint(:app_id)
      |> Repo.insert()
    else
      _ -> {:error, :unavailable}
    end
  end

  def create(_, _, _, _), do: {:error, :unavailable}

  def remove(scope, app_id, id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {1, _} <- Repo.delete_all(from c in owned(scope, app_id), where: c.id == ^uuid) do
      :ok
    else
      _ -> :error
    end
  end
end
