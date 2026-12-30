defmodule DodoRouterWeb.LiveBridgeSocket do
  @moduledoc "Provider transports for Live clients. Owned by the downstream WebSocket process."
  alias DodoRouter.Proxy.{VoiceDiagnostics, VoiceEngine}
  alias DodoRouterWeb.RealtimeRelay

  def client(state, message) do
    bridge = state.target.bridge

    case VoiceEngine.client(bridge, message) do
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

      case VoiceEngine.server(bridge, event) do
        :error ->
          RealtimeRelay.failed(
            state,
            VoiceDiagnostics.event(VoiceDiagnostics.stage(state), event)
          )

        transition ->
          apply_transition(state, transition)
      end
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
