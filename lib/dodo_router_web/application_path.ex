defmodule DodoRouterWeb.ApplicationPath do
  use DodoRouterWeb, :verified_routes
  alias DodoRouter.Applications

  @sections ~w(overview routing costs experiments recordings conversations timeline capture)
  @filters ~w(q page filter previews range router_id session_id recording_id)

  def for_section(scope, params, section) do
    apps = Applications.ensure_home(scope)

    matches =
      case Ecto.UUID.cast(params["router_id"]) do
        {:ok, id} -> Map.get(Applications.memberships(scope, [id]), id, [])
        _ -> apps
      end

    case {matches, params["application_id"]} do
      {[], _} ->
        ~p"/applications"

      {[app], nil} ->
        destination(app, params, to_string(section))

      {_, nil} ->
        options = Map.put(filters(params), "destination", to_string(section))
        ~p"/applications?#{options}"

      {_, id} ->
        case Enum.find(matches, &(&1.id == id)) do
          nil -> ~p"/applications"
          app -> destination(app, params, to_string(section))
        end
    end
  end

  def options(params) do
    if params["destination"] in @sections,
      do: Map.put(filters(params), "destination", params["destination"]),
      else: %{}
  end

  defp filters(params) do
    for {k, v} <- Map.take(params, @filters), is_binary(v), into: %{}, do: {k, v}
  end

  def destination(app, params, section) do
    query = Map.take(filters(params), ~w(q page filter previews))
    performance = is_binary(params["router_id"]) or is_binary(params["range"])

    session = params["session_id"]
    capture = params["recording_id"]
    route = params["router_id"]

    case section do
      "timeline" when is_binary(session) ->
        ~p"/sessions/#{session}/timeline?#{[application_id: app.id]}"

      "capture" when is_binary(capture) and is_binary(route) ->
        ~p"/logs?#{[application_id: app.id, router_id: route, recording_id: capture]}"

      "experiments" ->
        ~p"/applications/#{app.id}/experiments"

      "routing" ->
        ~p"/applications/#{app.id}/routing"

      "costs" ->
        ~p"/applications/#{app.id}/costs"

      "overview" when performance ->
        options = Map.take(filters(params), ~w(router_id range))
        ~p"/applications/#{app.id}/costs/details?#{options}"

      "recordings" ->
        ~p"/applications/#{app.id}/collections?#{Map.put(query, "filter", "captures")}"

      "conversations" ->
        options = if is_binary(route), do: Map.put(query, "router_id", route), else: query
        ~p"/applications/#{app.id}/conversations?#{options}"

      _ ->
        ~p"/applications/#{app.id}"
    end
  end
end
