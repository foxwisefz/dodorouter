defmodule DodoRouter.MCP.RoutingChanges do
  @moduledoc false

  alias DodoRouter.{
    Accounts.Scope,
    Agents.Principal,
    Applications,
    Routers.Impact,
    Routers.RoutingVersion
  }

  def list(principal, args) do
    scope = Scope.for_user(principal.user)

    with page when is_integer(page) and page in 1..100_000 <- Map.get(args, "page", 1),
         {app_id, routers} <- reachable(scope, principal, args["application_id"]) do
      rows = RoutingVersion.list(scope, Map.keys(routers), page)
      changes = for version <- Enum.take(rows, 20), do: change(version, app_id, routers)

      {:ok, %{application_id: app_id, changes: changes, page: page, more: length(rows) > 20}}
    else
      _ ->
        {:error,
         "Choose a reachable application_id from list_routers and a page from 1 to 100000."}
    end
  end

  def impact(principal, args) do
    scope = Scope.for_user(principal.user)

    with {:ok, id} <- Ecto.UUID.cast(args["change_id"]),
         {app_id, routers} <- reachable(scope, principal, args["application_id"]),
         %{router_id: router_id} = version <- RoutingVersion.get(scope, id),
         true <- Map.has_key?(routers, router_id),
         {:ok, %{router_id: ^router_id} = report} <- Impact.fetch(scope, id) do
      {:ok, %{application_id: app_id, change: change(version, app_id, routers), impact: report},
       %{target_type: "routing_change", target_id: id, returned_bodies: false}}
    else
      _ -> {:error, "Choose an application_id and change_id from list_routing_changes."}
    end
  end

  defp reachable(scope, principal, id) do
    with %{id: app_id, routers: routes} <- Applications.get(scope, id),
         [_ | _] = allowed <- Enum.filter(routes, &Principal.allows_router?(principal, &1)) do
      {app_id, Map.new(allowed, &{&1.id, &1.slug})}
    end
  end

  defp change(version, app_id, routers) do
    previous = RoutingVersion.before_snapshot(version)
    following = RoutingVersion.after_snapshot(version)

    %{
      change_id: version.id,
      router_id: version.router_id,
      router: Map.fetch!(routers, version.router_id),
      changed_at: version.inserted_at,
      source: version.source,
      before: settings(previous),
      after: settings(following),
      connection_changed_positions: connection_changes(previous, following),
      url: DodoRouterWeb.Endpoint.url() <> "/applications/#{app_id}/changes/#{version.id}"
    }
  end

  # Explicit allowlist: stored versions also carry internal provider key IDs.
  defp settings(nil), do: nil

  defp settings(snapshot) do
    fields =
      ~w(position provider model plan_type temperature max_tokens thinking_enabled reasoning_effort)

    %{
      fail_on_context_overflow: snapshot.fail_on_context_overflow,
      steps: Enum.map(snapshot.steps, &Map.take(&1, fields))
    }
  end

  defp connection_changes(_, nil), do: nil

  defp connection_changes(previous, following) do
    old = Map.new(previous.steps, &{&1["position"], &1["provider_key_id"]})

    for step <- following.steps,
        position = step["position"],
        Map.has_key?(old, position),
        old[position] != step["provider_key_id"],
        do: position
  end
end
