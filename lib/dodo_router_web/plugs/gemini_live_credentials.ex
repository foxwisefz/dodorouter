defmodule DodoRouterWeb.Plugs.GeminiLiveCredentials do
  @moduledoc "Consumes Google SDK credentials on the native Gemini Live route."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = fetch_query_params(conn)
    key = List.first(get_req_header(conn, "x-goog-api-key")) || conn.query_params["key"]
    conn = delete_req_header(conn, "x-goog-api-key")

    # The SDK's query addresses this router. A Gemini provider key is resolved
    # separately and sent on the upstream handshake in its own header.
    conn = %{conn | query_params: %{}, query_string: "", params: conn.path_params}

    if is_binary(key) and get_req_header(conn, "x-api-key") == [] do
      put_req_header(conn, "x-api-key", key)
    else
      conn
    end
  end
end
