defmodule DodoRouterWeb.Plugs.GeminiLiveCredentials do
  @moduledoc "Consumes optional Google-style credentials and capture preferences on /v1/live."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = fetch_query_params(conn)
    key = List.first(get_req_header(conn, "x-goog-api-key")) || conn.query_params["key"]
    mode = capture_mode(conn, "dodo_capture_audio", get_req_header(conn, "x-dodo-capture-audio"))

    conn =
      conn
      |> assign(:gemini_audio, mode)
      |> delete_req_header("x-dodo-capture-audio")
      |> delete_req_header("x-goog-api-key")

    # The SDK's query addresses this router. A Gemini provider key is resolved
    # separately and sent on the upstream handshake in its own header.
    conn = %{conn | query_params: %{}, query_string: "", params: conn.path_params}

    if is_binary(key) and get_req_header(conn, "x-api-key") == [] do
      put_req_header(conn, "x-api-key", key)
    else
      conn
    end
  end

  # Inspect the original query because Plug collapses duplicate parameters.
  def capture_mode(conn, name, headers) do
    query = for {^name, value} <- URI.query_decoder(conn.query_string), do: value

    case headers ++ query do
      [value] -> value
      _ -> nil
    end
  end
end
