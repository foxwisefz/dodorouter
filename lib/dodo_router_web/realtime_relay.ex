defmodule DodoRouterWeb.RealtimeRelay do
  @moduledoc false

  alias DodoRouter.Proxy.RealtimeConnection

  def forward(frame, state) do
    case RealtimeConnection.send_frame(state.upstream, frame) do
      {:ok, upstream} -> {:ok, %{state | upstream: upstream}}
      :error -> disconnected(state)
    end
  end

  def handle_info(message, state, on_data) do
    case RealtimeConnection.stream(state.upstream, message) do
      {:ok, upstream, frames} -> relay(frames, %{state | upstream: upstream}, on_data)
      :unknown -> {:ok, state}
      :error -> disconnected(state)
    end
  end

  # A read can contain multiple messages followed by a close; flush those
  # messages to the caller before propagating the provider's close code.
  def relay(frames, state, on_data, pending \\ [])
  def relay([], state, _fun, []), do: {:ok, state}
  def relay([], state, _fun, pending), do: {:push, Enum.reverse(pending), state}

  def relay([{opcode, _} = frame | rest], state, on_data, pending)
      when opcode in [:text, :binary] do
    case on_data.(frame, state) do
      {:ok, out, state} -> relay(rest, state, on_data, [out | pending])
      {:emit, frames, state} -> relay(rest, state, on_data, Enum.reverse(frames, pending))
      {:stop, _, _, _} = stop -> flush_pending(stop, pending)
      :error -> flush_pending(disconnected(state), pending)
    end
  end

  def relay([{:ping, data} | rest], state, on_data, pending) do
    case RealtimeConnection.send_frame(state.upstream, {:pong, data}) do
      {:ok, upstream} -> relay(rest, %{state | upstream: upstream}, on_data, pending)
      :error -> flush_pending(disconnected(state), pending)
    end
  end

  def relay([{:pong, _} | rest], state, on_data, pending),
    do: relay(rest, state, on_data, pending)

  def relay([{:close, code, reason} | _], state, _, pending),
    do: {:stop, :normal, {code || 1000, reason || ""}, Enum.reverse(pending), state}

  def relay([_invalid | _], state, _, pending), do: flush_pending(disconnected(state), pending)

  defp flush_pending(stop, []), do: stop

  defp flush_pending({:stop, reason, code, state}, pending),
    do: {:stop, reason, code, Enum.reverse(pending), state}

  defp disconnected(state), do: {:stop, :normal, {1011, "Realtime provider disconnected."}, state}

  def terminate(_reason, %{upstream: upstream}), do: RealtimeConnection.close(upstream)
  def terminate(_reason, _state), do: :ok
end
