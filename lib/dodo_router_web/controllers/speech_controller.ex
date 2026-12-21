defmodule DodoRouterWeb.SpeechController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Proxy.Speech
  alias DodoRouter.Traces.Headers

  alias DodoRouterWeb.Plugs.ApiAuth

  def cancel(conn, %{"cancel_id" => id}) when is_binary(id) do
    with {:ok, topic} <- topic(conn, [id]) do
      :ok = Phoenix.PubSub.broadcast(DodoRouter.PubSub, topic, {:cancel_speech, topic})
      send_resp(conn, 202, "")
    else
      {:error, message} -> error(conn, 400, message)
    end
  end

  def cancel(conn, _), do: error(conn, 400, "Provide a cancel_id UUID.")

  defp topic(_, []), do: {:ok, nil}

  defp topic(conn, [id]) when byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        digest =
          :crypto.hash(:sha256, [
            conn.assigns.current_router.id,
            ApiAuth.credential_fingerprint(conn),
            uuid
          ])

        {:ok, "speech:" <> Base.url_encode64(digest, padding: false)}

      _ ->
        {:error, "Use a UUID for the cancellation ID."}
    end
  end

  defp topic(_, _), do: {:error, "Use a single UUID for the cancellation ID."}

  def create(conn, _params) do
    router = conn.assigns.current_router
    session_header = router.session_header || "x-session-id"

    name_header =
      if session_header == "x-session-id", do: "x-session-name", else: session_header <> "-name"

    attrs = %{
      router_id: router.id,
      request_id: Ecto.UUID.generate(),
      end_user_id: conn.assigns[:end_user_id],
      session_id: List.first(get_req_header(conn, session_header)),
      session_name: List.first(get_req_header(conn, name_header)),
      request_headers: Headers.encode(conn.req_headers)
    }

    with true <-
           Enum.all?(
             [attrs.session_id, attrs.session_name],
             &(is_nil(&1) or (String.valid?(&1) and byte_size(&1) <= 255))
           ),
         {:ok, topic} <- topic(conn, get_req_header(conn, "x-dodo-cancel-id")),
         {:ok, speech} <- Speech.prepare(router, conn.body_params, conn.query_params) do
      capture? = get_req_header(conn, "x-dodo-capture-audio") == ["output"]

      conn =
        conn
        |> put_resp_header("x-request-id", attrs.request_id)
        |> put_resp_header("cache-control", "private, no-store")

      pending =
        DodoRouter.Logs.PendingLog.build(
          router,
          attrs.request_id,
          %{provider: "elevenlabs", model: speech.params["model"]},
          true
        )
        |> Map.merge(attrs)
        |> Map.put(:call_type, "speech")

      DodoRouter.Activity.request_started(router.id, attrs.request_id, pending)

      result =
        try do
          result = Speech.stream(speech, &write/3, conn, capture?, topic)
          Speech.log(speech, result, attrs)
          result
        after
          DodoRouter.Activity.request_completed(router.id, attrs.request_id)
        end

      if result.target.state == :chunked do
        result.target
      else
        error(
          result.target,
          result.http,
          if(result.http == 499,
            do: "Speech synthesis cancelled.",
            else: "Speech synthesis failed."
          )
        )
      end
    else
      false -> error(conn, 400, "Invalid session header.")
      {:error, message} -> error(conn, 400, message)
    end
  end

  defp write(conn, data, state) do
    conn =
      if conn.state == :chunked,
        do: conn,
        else:
          conn
          |> put_resp_header(
            "content-type",
            DodoRouter.Proxy.SpeechRequest.content_type(state.format)
          )
          |> put_resp_header("x-dodo-input-characters", Integer.to_string(state.characters))
          |> optional_header("character-cost", state.character_cost)
          |> optional_header("request-id", state.provider_request_id)
          |> send_chunked(200)

    case chunk(conn, data) do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> {:error, conn}
    end
  end

  defp optional_header(conn, _, nil), do: conn
  defp optional_header(conn, key, value), do: put_resp_header(conn, key, to_string(value))

  defp error(conn, code, message),
    do: conn |> put_status(code) |> json(%{error: %{message: message}})
end
