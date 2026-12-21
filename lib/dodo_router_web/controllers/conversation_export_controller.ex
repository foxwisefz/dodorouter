defmodule DodoRouterWeb.ConversationExportController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Traces.Timeline

  def show(conn, %{"session_id" => session} = params) do
    scope = conn.assigns.current_scope

    with {:ok, _, routers} <- DodoRouter.Applications.resolve(scope, params),
         {:ok, trace} <-
           Timeline.fetch(scope, session,
             dashboard: false,
             router_ids: Enum.map(routers, & &1.id)
           ) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> send_download({:binary, Jason.encode!(trace)},
        filename: "conversation.json",
        content_type: "application/json"
      )
    else
      _ ->
        send_resp(conn, 404, "")
    end
  end
end
