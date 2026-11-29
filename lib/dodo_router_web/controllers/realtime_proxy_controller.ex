defmodule DodoRouterWeb.RealtimeProxyController do
  use DodoRouterWeb, :controller

  alias DodoRouter.Proxy.{Realtime, RealtimeLog}
  alias DodoRouterWeb.RealtimeSocket

  def connect(conn, _params) do
    router = conn.assigns.current_router

    cond do
      WebSockAdapter.UpgradeValidation.validate_upgrade(conn) != :ok ->
        conn
        |> put_resp_header("upgrade", "websocket")
        |> error(426, "Connect to this endpoint with a WebSocket client.")

      get_req_header(conn, "idempotency-key") != [] ->
        error(conn, 400, "Idempotency-Key is unsupported on Realtime connections.")

      Map.has_key?(conn.query_params, "call_id") or Map.has_key?(conn.query_params, "intent") ->
        error(
          conn,
          400,
          "Realtime supports new conversational sessions. Omit call_id and intent."
        )

      true ->
        upgrade(conn, router, Realtime.steps(router))
    end
  end

  defp upgrade(conn, _router, []) do
    error(
      conn,
      400,
      "Configure an OpenAI Realtime speech-to-speech model with an OpenAI API key on this router."
    )
  end

  defp upgrade(conn, router, steps) do
    context = log_context(conn, router)
    headers = conn.req_headers

    # Dial inside the WebSock owner so upstream and downstream share a
    # lifetime even on HTTP servers that transfer sockets after upgrade.
    connect = fn ->
      case Realtime.connect(steps, headers) do
        {:ok, upstream, step, attempts} ->
          context =
            Map.merge(context, %{
              final_provider: step.provider,
              final_model: step.model,
              attempted_steps: attempts
            })

          {:ok, upstream, &RealtimeLog.record_response(context, &1)}

        {:error, attempts} ->
          RealtimeLog.record_connection_failure(context, attempts)
          {:error, :upstream_unavailable}
      end
    end

    conn
    |> select_subprotocol()
    |> WebSockAdapter.upgrade(RealtimeSocket, %{connect: connect},
      timeout: 120_000,
      max_frame_size: 24_000_000,
      max_fragmented_message_size: 24_000_000
    )
    |> halt()
  end

  defp select_subprotocol(conn) do
    protocols =
      conn
      |> get_req_header("sec-websocket-protocol")
      |> Enum.flat_map(&Plug.Conn.Utils.list/1)

    if "realtime" in protocols,
      do: put_resp_header(conn, "sec-websocket-protocol", "realtime"),
      else: conn
  end

  defp log_context(conn, router) do
    session_header = router.session_header || "x-session-id"

    name_header =
      if session_header == "x-session-id", do: "x-session-name", else: session_header <> "-name"

    %{
      router_id: router.id,
      session_id: List.first(get_req_header(conn, session_header)) || Ecto.UUID.generate(),
      session_name: List.first(get_req_header(conn, name_header)),
      end_user_id: conn.assigns.end_user_id
    }
  end

  defp error(conn, status, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{type: "invalid_request_error", message: message}})
  end
end
