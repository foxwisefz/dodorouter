defmodule DodoRouterWeb.RealtimeProxyController do
  use DodoRouterWeb, :controller

  alias DodoRouter.Proxy.{Realtime, RealtimeLog}
  alias DodoRouterWeb.{GeminiLiveSocket, RealtimeSocket}

  def connect(conn, _params), do: websocket(conn, :openai)
  def gemini(conn, _params), do: websocket(conn, :gemini)

  defp websocket(conn, protocol) do
    router = conn.assigns.current_router
    # ApiAuth already consumed these. Keep router credentials out of the
    # socket's setup closure and custom session-header attribution.
    conn = conn |> delete_req_header("authorization") |> delete_req_header("x-api-key")

    cond do
      WebSockAdapter.UpgradeValidation.validate_upgrade(conn) != :ok ->
        conn
        |> put_resp_header("upgrade", "websocket")
        |> error(426, "Connect to this endpoint with a WebSocket client.")

      get_req_header(conn, "idempotency-key") != [] ->
        error(conn, 400, "Idempotency-Key is unsupported on Realtime connections.")

      protocol == :openai and
          (Map.has_key?(conn.query_params, "call_id") or Map.has_key?(conn.query_params, "intent")) ->
        error(
          conn,
          400,
          "Realtime supports new conversational sessions. Omit call_id and intent."
        )

      true ->
        upgrade(conn, router, Realtime.steps(router, protocol), protocol)
    end
  end

  defp upgrade(conn, _router, [], protocol) do
    family = if protocol == :openai, do: "OpenAI Realtime", else: "Google Gemini Live"

    error(
      conn,
      400,
      "Configure a #{family} speech-to-speech model with a matching provider API key on this router."
    )
  end

  defp upgrade(conn, router, steps, protocol) do
    context = log_context(conn, router)
    headers = conn.req_headers

    {conn, socket, state} =
      case protocol do
        :openai ->
          connect = fn -> connect_openai(steps, headers, context) end
          {select_subprotocol(conn), RealtimeSocket, %{connect: connect}}

        :gemini ->
          connect = fn setup, opcode, target ->
            configure = &GeminiLiveSocket.setup(&1, &2, setup, opcode)
            connect_gemini(steps, headers, context, target, configure)
          end

          {conn, GeminiLiveSocket, %{connect: connect, router_id: router.id}}
      end

    conn
    |> WebSockAdapter.upgrade(socket, state,
      timeout: 120_000,
      max_frame_size: 24_000_000,
      max_fragmented_message_size: 24_000_000
    )
    |> halt()
  end

  # Connect from the downstream WebSocket owner so both sockets share a lifetime.
  defp connect_openai(steps, headers, context) do
    case Realtime.connect(steps, headers) do
      {:ok, upstream, step, attempts} ->
        context = serving_context(context, step, attempts)
        {:ok, upstream, &RealtimeLog.record_response(context, &1)}

      {:error, attempts} ->
        connection_failure(context, attempts)
    end
  end

  defp connect_gemini(steps, headers, context, target, configure) do
    case Realtime.connect_gemini(steps, headers, target, configure) do
      {:ok, {upstream, frames}, step, attempts} ->
        context = serving_context(context, step, attempts)
        target = %{provider_key_id: step.provider_key_id, model: step.model}
        {:ok, upstream, frames, &RealtimeLog.record_gemini_turn(context, &1, &2), target}

      {:error, attempts} ->
        connection_failure(context, attempts)
    end
  end

  defp serving_context(context, step, attempts) do
    Map.merge(context, %{
      final_provider: step.provider,
      final_model: step.model,
      attempted_steps: attempts
    })
  end

  defp connection_failure(context, attempts) do
    if attempts != [], do: RealtimeLog.record_connection_failure(context, attempts)
    {:error, :upstream_unavailable}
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
