defmodule DodoRouter.Proxy.RealtimeConnection do
  @moduledoc """
  A single provider WebSocket owned by the downstream socket process.
  Reads use active-once delivery and writes are synchronous, so neither
  direction needs a frame queue or an intermediate relay process.
  """

  alias Mint.{HTTP, WebSocket}
  require Mint.HTTP

  @timeout 10_000
  # Cap the data held while waiting for a complete provider event, including
  # fragmented messages. Audio travels in small, incremental JSON events.
  @max_pending_bytes 32 * 1024 * 1024

  defstruct [:http, :websocket, :ref, pending_bytes: 0]

  def connect(url, headers) do
    with %URI{scheme: scheme, host: host} = uri when scheme in ["ws", "wss"] and is_binary(host) <-
           URI.parse(url),
         {http_scheme, ws_scheme, port} <- schemes(uri),
         {:ok, http} <-
           HTTP.connect(http_scheme, host, port,
             mode: :passive,
             protocols: [:http1],
             transport_opts: [timeout: @timeout, send_timeout: @timeout, send_timeout_close: true]
           ) do
      path = uri.path || "/"
      target = if uri.query, do: path <> "?" <> uri.query, else: path
      deadline = System.monotonic_time(:millisecond) + @timeout

      with {:ok, upgraded, ref} <- WebSocket.upgrade(ws_scheme, http, target, headers),
           {:ok, connection} <- await_upgrade(upgraded, ref, nil, deadline) do
        {:ok, connection}
      else
        {:error, {:http, _status}} = denial ->
          HTTP.close(http)
          denial

        _ ->
          HTTP.close(http)
          {:error, :upgrade_failed}
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp schemes(%URI{scheme: "wss", port: port}), do: {:https, :wss, port || 443}
  defp schemes(%URI{scheme: "ws", port: port}), do: {:http, :ws, port || 80}

  defp await_upgrade(http, ref, status, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, http, responses} <- HTTP.recv(http, 0, remaining) do
      status =
        Enum.reduce(responses, status, fn
          {:status, ^ref, value}, _ -> value
          _, previous -> previous
        end)

      cond do
        is_integer(status) and status >= 200 ->
          {:error, {:http, status}}

        {:done, ref} in responses and status == 101 ->
          accept_upgrade(http, ref, responses)

        true ->
          await_upgrade(http, ref, status, deadline)
      end
    end
  end

  defp accept_upgrade(http, ref, responses) do
    # The final headers belong to the 101 even if an informational
    # response occupied the same packet.
    {:headers, ^ref, headers} = List.keyfind(Enum.reverse(responses), :headers, 0)

    with {:ok, http, ws} <- WebSocket.new(http, ref, 101, headers) do
      # A provider may send session.created in the same packet as the 101.
      # Deliver it before enabling further socket messages.
      for {:data, ^ref, data} <- responses, data != "" do
        send(self(), {:realtime_initial_data, ref, data})
      end

      with {:ok, http} <- HTTP.set_mode(http, :active) do
        {:ok, %__MODULE__{http: http, ref: ref, websocket: ws}}
      end
    end
  end

  def send_frame(conn, frame) do
    with {:ok, ws, bytes} <- WebSocket.encode(conn.websocket, frame),
         {:ok, http} <- WebSocket.stream_request_body(conn.http, conn.ref, bytes) do
      {:ok, %{conn | websocket: ws, http: http}}
    else
      _ -> :error
    end
  end

  def stream(%{ref: ref} = conn, {:realtime_initial_data, ref, data}), do: decode(conn, data)

  def stream(conn, message) do
    case WebSocket.stream(conn.http, message) do
      {:ok, http, [{:data, _, data}]} -> decode(%{conn | http: http}, data)
      :unknown -> :unknown
      _ -> :error
    end
  end

  # During protocol setup the owner can await a provider reply without
  # consuming any queued messages from the downstream client's socket.
  def recv(%{http: http, ref: ref} = conn, timeout) do
    receive do
      {:realtime_initial_data, ^ref, _} = message -> stream(conn, message)
      message when HTTP.is_connection_message(http, message) -> stream(conn, message)
    after
      timeout -> :timeout
    end
  end

  defp decode(conn, data) do
    pending_bytes = conn.pending_bytes + byte_size(data)

    with true <- pending_bytes <= @max_pending_bytes,
         {:ok, ws, frames} <- WebSocket.decode(conn.websocket, data) do
      # A completed data message frees all preceding fragments. The last packet
      # can also contain the beginning of the next message, so count it again.
      incomplete =
        if Enum.any?(frames, &match?({type, _} when type in [:text, :binary], &1)),
          do: byte_size(data),
          else: pending_bytes

      {:ok, %{conn | websocket: ws, pending_bytes: incomplete}, frames}
    else
      _ -> :error
    end
  end

  def close(conn) do
    _ = send_frame(conn, :close)
    HTTP.close(conn.http)
  end
end
