defmodule DodoRouterWeb.TraceEventsController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Traces.{Events, OTLP}

  def create(conn, _params), do: receive_batch(conn, :events)
  def traces(conn, _params), do: receive_batch(conn, :otlp)

  defp receive_batch(conn, format) do
    router = conn.assigns.current_router
    body = conn.body_params
    session = List.first(get_req_header(conn, router.session_header || "x-session-id"))

    with [content_type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Plug.Conn.Utils.content_type(content_type),
         %{} when not is_struct(body) <- body,
         true <- byte_size(Jason.encode!(body)) <= 1_048_576,
         {:ok, events, fallback} <- decode(format, body, session),
         {:ok, result} <- Events.ingest(router, events, fallback) do
      json(conn, if(format == :otlp, do: %{}, else: result))
    else
      false -> error(conn, format, 413, "Limit the JSON batch to 1 MiB.")
      {:error, reason} -> error(conn, format, 400, reason)
      _ -> error(conn, format, 415, "Send application/json.")
    end
  end

  defp decode(:events, %{"events" => events} = body, session),
    do: {:ok, events, Map.get(body, "session_id", session)}

  defp decode(:events, body, session), do: {:ok, [body], session}
  defp decode(:otlp, body, session), do: OTLP.decode(body, session)

  defp error(conn, :otlp, status, reason),
    do: conn |> put_status(status) |> json(%{code: 3, message: reason})

  defp error(conn, :events, status, reason),
    do:
      conn
      |> put_status(status)
      |> json(%{error: %{type: "invalid_request_error", message: reason}})
end
