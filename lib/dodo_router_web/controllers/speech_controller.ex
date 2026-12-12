defmodule DodoRouterWeb.SpeechController do
  use DodoRouterWeb, :controller
  alias DodoRouter.Proxy.Speech
  alias DodoRouter.Traces.Headers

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
         {:ok, speech} <- Speech.prepare(router, conn.body_params) do
      capture? = get_req_header(conn, "x-dodo-capture-audio") == ["output"]

      conn =
        conn
        |> put_resp_header("x-request-id", attrs.request_id)
        |> put_resp_header("cache-control", "private, no-store")

      result = Speech.stream(speech, &write/2, conn, capture?)
      Speech.log(speech, result, attrs)

      if result.target.state == :chunked do
        result.target
      else
        error(result.target, result.http, "Speech synthesis failed.")
      end
    else
      false -> error(conn, 400, "Invalid session header.")
      {:error, message} -> error(conn, 400, message)
    end
  end

  defp write(conn, data) do
    conn =
      if conn.state == :chunked,
        do: conn,
        else: conn |> put_resp_header("content-type", "audio/pcm;rate=24000") |> send_chunked(200)

    case chunk(conn, data) do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> {:error, conn}
    end
  end

  defp error(conn, code, message),
    do: conn |> put_status(code) |> json(%{error: %{message: message}})
end
