defmodule DodoRouterWeb.LegacyNavigationController do
  use DodoRouterWeb, :controller
  alias DodoRouterWeb.ApplicationPath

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
        redirect(conn, to: ~p"/routers/#{row.router_id}/sessions/#{row.id}")

      [row] ->
        redirect(conn, to: ~p"/routers/#{row.router_id}/recordings/#{row.id}")

      _ ->
        go(conn, Map.put(params, "q", id), section)
    end
  end

  defp lookup(conn, params, _, section), do: go(conn, params, section)

  defp go(conn, params, section),
    do:
      redirect(conn, to: ApplicationPath.for_section(conn.assigns.current_scope, params, section))
end
