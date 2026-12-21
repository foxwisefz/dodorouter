defmodule DodoRouterWeb.LegacyNavigationController do
  use DodoRouterWeb, :controller
  alias DodoRouterWeb.ApplicationPath

  def route_conversations(conn, params), do: from_route(conn, params, :conversations)
  def route_captures(conn, params), do: from_route(conn, params, :recordings)
  def timeline(conn, params), do: from_route(conn, params, :timeline)
  def capture(conn, params), do: from_route(conn, params, :capture)

  defp from_route(conn, params, section) do
    case Ecto.UUID.cast(params["router_id"]) do
      {:ok, _} -> go(conn, params, section)
      :error -> redirect(conn, to: ~p"/applications")
    end
  end

  def overview(conn, %{"section" => "costs"} = params), do: go(conn, params, :costs)
  def overview(conn, params), do: go(conn, params, :overview)
  def experiments(conn, params), do: go(conn, params, :experiments)

  def conversations(conn, %{"open" => id}) when is_binary(id) and byte_size(id) in 1..512,
    do: redirect(conn, to: ~p"/sessions/#{id}/timeline")

  def conversations(conn, params), do: go(conn, params, :conversations)
  def sessions(conn, params), do: lookup(conn, params, :sessions, :conversations)
  def recordings(conn, params), do: lookup(conn, params, :recordings, :recordings)

  defp lookup(conn, %{"open" => id} = params, kind, section)
       when is_binary(id) and byte_size(id) in 1..512 do
    case DodoRouter.WorkspaceActivity.lookup(conn.assigns.current_scope, kind, id) do
      [row] when kind == :sessions ->
        go(conn, %{"router_id" => row.router_id, "session_id" => row.id}, :timeline)

      [row] ->
        go(conn, %{"router_id" => row.router_id, "recording_id" => row.id}, :capture)

      _ ->
        go(conn, Map.put(params, "q", id), section)
    end
  end

  defp lookup(conn, params, _, section), do: go(conn, params, section)

  defp go(conn, params, section),
    do:
      redirect(conn, to: ApplicationPath.for_section(conn.assigns.current_scope, params, section))
end
