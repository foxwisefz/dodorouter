defmodule DodoRouterWeb.LiveBridgeSocket do
  @moduledoc "OpenAI transport for Gemini Live clients. Owned by the downstream WebSocket process."
  alias DodoRouter.Proxy.{Fidelity, GPTLive, LiveBridge, RealtimeConnection}
  alias DodoRouterWeb.RealtimeRelay

  def target(session, opcode, :gpt_live, backend),
    do: %{bridge: GPTLive.new(session, backend), opcode: opcode}

  def target(session, opcode, :openai, _), do: %{bridge: LiveBridge.new(session), opcode: opcode}

  def connect_live(url, headers, session, backend) do
    with {:ok, config} <- GPTLive.setup(session, backend) do
      Fidelity.record_body_rewrite(
        "setup",
        "Gemini Live to GPT-Live 1.2, Marin, continuous 24 kHz PCM. Turn boundaries inferred from output gaps. Gemini VAD settings do not transfer."
      )

      handshake(url, headers, config, "session.start", "session.started")
    end
  end

  def connect(url, headers, session) do
    voice = session["audio"]["output"]["voice"]

    Fidelity.record_body_rewrite(
      "setup",
      "Gemini Live to OpenAI Realtime, voice #{voice}, 24 kHz PCM. Google-specific generation and compression settings do not transfer."
    )

    handshake(url, headers, session, "session.update", "session.updated")
  end

  defp handshake(url, headers, session, command, ack) do
    with {:ok, upstream} <- RealtimeConnection.connect(url, headers) do
      update = Jason.encode!(%{"type" => command, "session" => session})
      deadline = System.monotonic_time(:millisecond) + 10_000

      with {:ok, upstream} <- RealtimeConnection.send_frame(upstream, {:text, update}),
           {:ok, conn, frames} <- await_ready(upstream, [], deadline, ack) do
        {:ok, {conn, frames}}
      else
        _ ->
          RealtimeConnection.close(upstream)
          {:error, :setup_rejected}
      end
    end
  end

  defp await_ready(conn, [], deadline, ack) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, conn, frames} <- RealtimeConnection.recv(conn, remaining) do
      await_ready(conn, frames, deadline, ack)
    end
  end

  defp await_ready(conn, [{:ping, bytes} | rest], deadline, ack) do
    with {:ok, conn} <- RealtimeConnection.send_frame(conn, {:pong, bytes}) do
      await_ready(conn, rest, deadline, ack)
    end
  end

  defp await_ready(conn, [{:pong, _} | rest], deadline, ack),
    do: await_ready(conn, rest, deadline, ack)

  defp await_ready(conn, [{op, bytes} | rest], deadline, ack) when op in [:text, :binary] do
    case Jason.decode(bytes) do
      {:ok, %{"type" => ^ack}} ->
        {:ok, conn, [{:text, :ready} | rest]}

      {:ok, %{"type" => type}} when type in ["session.created", "rate_limits.updated"] ->
        await_ready(conn, rest, deadline, ack)

      _ ->
        :error
    end
  end

  defp await_ready(_, _, _, _), do: :error

  def client(state, message) do
    bridge = state.target.bridge

    adapter = if match?(%GPTLive{}, bridge), do: GPTLive, else: LiveBridge

    case adapter.client(bridge, message) do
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
      bridge = state.target.bridge
      adapter = if match?(%GPTLive{}, bridge), do: GPTLive, else: LiveBridge
      apply_transition(state, adapter.server(bridge, event))
    else
      _ -> :error
    end
  end

  def finalize(_, %GPTLive{closed: true} = live), do: live

  def finalize(conn, live) do
    case RealtimeConnection.send_frame(conn, {:text, Jason.encode!(%{"type" => "session.close"})}) do
      {:ok, conn} -> drain(conn, live, System.monotonic_time(:millisecond) + 1500)
      :error -> live
    end
  end

  defp drain(conn, live, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0 and not live.closed,
         {:ok, conn, frames} <- RealtimeConnection.recv(conn, remaining) do
      live =
        Enum.reduce(frames, live, fn
          {:text, bytes}, acc ->
            with {:ok, %{"type" => type} = msg}
                 when type in ["session.usage.updated", "session.closed", "response.event"] <-
                   Jason.decode(bytes),
                 {:ok, next, [], []} <- GPTLive.server(acc, msg) do
              next
            else
              _ -> acc
            end

          _, acc ->
            acc
        end)

      drain(conn, live, deadline)
    else
      _ -> live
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
