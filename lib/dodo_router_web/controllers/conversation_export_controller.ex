defmodule DodoRouterWeb.ConversationExportController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Traces.Timeline

  def show(conn, %{"session_id" => session}) do
    case Timeline.fetch(conn.assigns.current_scope, session, dashboard: false) do
      {:ok, trace} ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> send_download({:binary, Jason.encode!(trace)},
          filename: "conversation.json",
          content_type: "application/json"
        )

      {:error, _} ->
        send_resp(conn, 404, "")
    end
  end
end
