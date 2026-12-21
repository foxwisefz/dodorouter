defmodule DodoRouter.Applications.Keys do
  @moduledoc "Application proxy credentials. Authorization checks current membership on every call."
  import Ecto.Query
  alias DodoRouter.{Applications, Applications.Key, Routers.Router, Repo}

  defp active(scope, app_id) do
    from k in Key,
      join: a in assoc(k, :client_app),
      where: a.user_id == ^scope.user.id and a.id == ^app_id and is_nil(k.revoked_at)
  end

  def list(scope, app_id),
    do: Repo.all(from k in active(scope, app_id), order_by: [desc: k.inserted_at])

  def issue(scope, app_id, name, routes) when is_binary(name) do
    with %{routers: routers} <- Applications.get(scope, app_id),
         label = String.trim(name),
         true <- String.length(label) in 1..80,
         true <- permitted?(routers, routes) do
      token = "sk-dodo-app-" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      key = %Key{
        client_app_id: app_id,
        name: label,
        prefix: String.slice(token, 0, 19),
        digest: Router.hash_api_key(token),
        all_routes: routes == :all,
        route_ids: if(routes == :all, do: [], else: Enum.uniq(routes))
      }

      case key
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.foreign_key_constraint(:client_app_id)
           |> Repo.insert() do
        {:ok, row} -> {:ok, row, token}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  def issue(_, _, _, _), do: :error

  defp permitted?(_, :all), do: true

  defp permitted?(routers, [_ | _] = ids),
    do: MapSet.subset?(MapSet.new(ids), MapSet.new(routers, & &1.id))

  defp permitted?(_, _), do: false

  def revoke(scope, app_id, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         query = from(k in active(scope, app_id), where: k.id == ^uuid),
         {1, _} <-
           Repo.update_all(query,
             set: [revoked_at: DateTime.truncate(DateTime.utc_now(), :second)]
           ) do
      :ok
    else
      _ -> :error
    end
  end

  def authenticate(app_id, slug, token) do
    digest = Router.hash_api_key(token)

    keys =
      case app_id do
        :from_key -> Key
        id -> from k in Key, where: k.client_app_id == ^id
      end

    Repo.one(
      from r in Router,
        join: k in ^keys,
        on: k.digest == ^digest,
        join: a in assoc(k, :client_app),
        join: member in assoc(a, :routers),
        on: member.id == r.id,
        join: u in assoc(r, :user),
        where:
          is_nil(k.revoked_at) and
            a.user_id == r.user_id and r.slug == ^slug and (k.all_routes or r.id in k.route_ids),
        select: r,
        preload: [user: u]
    )
  end
end
