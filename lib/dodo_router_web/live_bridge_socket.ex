defmodule DodoRouterWeb.LiveBridgeSocket do
  @moduledoc "OpenAI transport for Gemini Live clients. Owned by the downstream WebSocket process."
  alias DodoRouter.Proxy.{Fidelity, LiveBridge, RealtimeConnection}
  alias DodoRouterWeb.RealtimeRelay

  def target(session, opcode), do: %{bridge: LiveBridge.new(session), opcode: opcode}

  def connect(url, headers, session) do
    voice = session["audio"]["output"]["voice"]

    Fidelity.record_body_rewrite(
      "setup",
      "Gemini Live to OpenAI Realtime, voice #{voice}, 24 kHz PCM. Google-specific generation and compression settings do not transfer."
    )

    with {:ok, upstream} <- RealtimeConnection.connect(url, headers) do
      update = Jason.encode!(%{"type" => "session.update", "session" => session})
      deadline = System.monotonic_time(:millisecond) + 10_000

      with {:ok, upstream} <- RealtimeConnection.send_frame(upstream, {:text, update}),
           {:ok, conn, frames} <- await_ready(upstream, [], deadline) do
        {:ok, {conn, frames}}
      else
        _ ->
          RealtimeConnection.close(upstream)
          {:error, :setup_rejected}
      end
    end
  end

  defp await_ready(conn, [], deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, conn, frames} <- RealtimeConnection.recv(conn, remaining) do
      await_ready(conn, frames, deadline)
    end
  end

  defp await_ready(conn, [{:ping, bytes} | rest], deadline) do
    with {:ok, conn} <- RealtimeConnection.send_frame(conn, {:pong, bytes}) do
      await_ready(conn, rest, deadline)
    end
  end

  defp await_ready(conn, [{:pong, _} | rest], deadline), do: await_ready(conn, rest, deadline)

  defp await_ready(conn, [{op, bytes} | rest], deadline) when op in [:text, :binary] do
    case Jason.decode(bytes) do
      {:ok, %{"type" => "session.updated"}} ->
        {:ok, conn, [{:text, :ready} | rest]}

      {:ok, %{"type" => type}} when type in ["session.created", "rate_limits.updated"] ->
        await_ready(conn, rest, deadline)

      _ ->
        :error
    end
  end

  defp await_ready(_, _, _), do: :error

  def client(state, message) do
    bridge = state.target.bridge

    case LiveBridge.client(bridge, message) do
      {:ok, ^bridge, [], []}
      when is_map_key(message, "toolResponse") or is_map_key(message, "tool_response") ->
        :ignored

      result ->
        apply_transition(state, result)
    end
  end

  def server(state, :ready), do: {:ok, state, [%{"setupComplete" => %{}}]}

  def server(state, data) do
    with {:ok, event} when is_map(event) <- Jason.decode(data) do
      apply_transition(state, LiveBridge.server(state.target.bridge, event))
    else
      _ -> :error
    end
  end

  defp apply_transition(_, :error), do: :error

  defp apply_transition(state, {:ok, bridge, writes, messages}) do
    state = put_in(state.target.bridge, bridge)
    with {:ok, state} <- write(state, writes), do: {:ok, state, messages}
  end

  defp write(state, []), do: {:ok, state}

  defp write(state, [msg | rest]) do
    with {:ok, state} <- RealtimeRelay.forward({:text, Jason.encode!(msg)}, state) do
      write(state, rest)
    end
  end
end
