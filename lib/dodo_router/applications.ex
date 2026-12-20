defmodule DodoRouter.Applications do
  @moduledoc "Owner-defined views over existing routers. Membership never changes proxy configuration."
  import Ecto.Query
  import Ecto.Changeset

  alias DodoRouter.{
    Accounts.Scope,
    Applications.ClientApp,
    Logs.RequestLog,
    Repo,
    Routers,
    Routers.Router,
    Routers.RoutingStep
  }

  defp owned(%Scope{user: user}), do: from(a in ClientApp, where: a.user_id == ^user.id)

  def list(scope),
    do: Repo.all(from a in owned(scope), order_by: a.name, select: %{id: a.id, name: a.name})

  @doc "Provision a first application exactly once, including pre-application routes."
  def ensure_home(scope) do
    case list(scope) do
      [] ->
        {:ok, apps} =
          Repo.transaction(fn ->
            Repo.one!(
              from u in DodoRouter.Accounts.User,
                where: u.id == ^scope.user.id,
                lock: "FOR UPDATE"
            )

            if list(scope) == [] do
              ids = Enum.map(Routers.list_routers(scope.user), & &1.id)
              {:ok, _} = save(scope, nil, "My application", ids)
            end

            list(scope)
          end)

        apps

      apps ->
        apps
    end
  end

  def creation_target(scope, %{"application_id" => id}), do: get(scope, id)

  def creation_target(scope, _) do
    case ensure_home(scope) do
      [app] -> get(scope, app.id)
      _ -> nil
    end
  end

  def for_route(scope, route_id) do
    Repo.all(
      from a in owned(scope),
        join: r in assoc(a, :routers),
        where: r.id == ^route_id and r.user_id == ^scope.user.id,
        select: a.id
    )
  end

  def get(scope, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %ClientApp{} = app <- Repo.get(owned(scope), uuid) do
      routers = from r in Router, where: r.user_id == ^scope.user.id, order_by: r.name
      Repo.preload(app, routers: routers)
    else
      _ -> nil
    end
  end

  def resolve(scope, %{"application_id" => id}) do
    case get(scope, id) do
      nil -> :error
      app -> {:ok, app, app.routers}
    end
  end

  def resolve(scope, _), do: {:ok, nil, Routers.list_routers(scope.user)}

  def params(nil), do: %{}
  def params(app), do: %{"application_id" => app.id}

  def save(scope, app, name, ids) when is_list(ids) and is_binary(name) do
    selected = Enum.uniq(ids)
    routers = Enum.filter(Routers.list_routers(scope.user), &(&1.id in selected))

    cond do
      app && app.user_id != scope.user.id ->
        {:error, "Application unavailable."}

      length(routers) != length(selected) ->
        {:error, "Check the selected routers and try again."}

      true ->
        record = app || %ClientApp{user_id: scope.user.id}

        changes =
          record
          |> change(name: String.trim(name))
          |> validate_required(:name)
          |> validate_length(:name, max: 80)
          |> unique_constraint(:name, name: :client_apps_user_id_name_index)
          |> put_assoc(:routers, routers)

        changes = if app, do: optimistic_lock(changes, :lock_version), else: changes

        case Repo.insert_or_update(changes, stale_error_field: :lock_version) do
          {:ok, saved} ->
            notify(saved)
            {:ok, saved}

          {:error, %{errors: errors}} ->
            cond do
              errors[:lock_version] ->
                {:error, "This application changed. Reload before editing."}

              match?({_, [{:constraint, :unique} | _]}, errors[:name]) ->
                {:error, "That application name is already in use."}

              true ->
                {:error, "Choose a unique name from 1 to 80 characters."}
            end
        end
    end
  end

  def save(_, _, _, _), do: {:error, "Invalid application."}

  def delete(scope, %ClientApp{} = app) do
    if app.user_id == scope.user.id do
      app
      |> change()
      |> optimistic_lock(:lock_version)
      |> Repo.delete(stale_error_field: :lock_version)
      |> tap(fn
        {:ok, removed} -> notify(removed)
        _ -> :ok
      end)
    else
      {:error, :unavailable}
    end
  end

  def notify(app),
    do:
      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        DodoRouter.Applications.Flow.app_topic(app.id),
        :flow_membership_changed
      )

  def memberships(scope, ids) do
    Repo.all(
      from a in owned(scope),
        join: r in assoc(a, :routers),
        where: r.id in ^ids and r.user_id == ^scope.user.id,
        order_by: a.name,
        select: {r.id, %{id: a.id, name: a.name}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  def routes(scope, ids) do
    steps = from s in RoutingStep, order_by: s.position

    Repo.all(
      from r in Router,
        where: r.user_id == ^scope.user.id and r.id in ^ids,
        order_by: r.name,
        preload: [routing_steps: ^steps]
    )
  end

  defp production(scope, ids) do
    since = DateTime.add(DateTime.utc_now(), -24, :hour)

    from l in RequestLog,
      join: r in Router,
      on: r.id == l.router_id,
      where:
        r.user_id == ^scope.user.id and l.router_id in ^ids and l.traffic_type == "proxy" and
          is_nil(l.replayed_from_id) and l.inserted_at >= ^since
  end

  def by_router(scope, ids) do
    Repo.all(
      from l in production(scope, ids),
        group_by: l.router_id,
        select:
          {l.router_id,
           %{
             requests: count(l.id),
             priced: count(l.estimated_cost_usd),
             cost: sum(l.estimated_cost_usd)
           }}
    )
    |> Map.new()
  end

  def usage(scope, ids) do
    Repo.one(
      from l in production(scope, ids),
        select: %{
          requests: count(l.id),
          errors: filter(count(l.id), l.status == "error"),
          priced: count(l.estimated_cost_usd),
          cost: sum(l.estimated_cost_usd),
          sessions: count(l.session_id, :distinct)
        }
    )
  end
end
