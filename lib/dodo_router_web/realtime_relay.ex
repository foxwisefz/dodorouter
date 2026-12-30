defmodule DodoRouterWeb.RealtimeRelay do
  @moduledoc false

  alias DodoRouter.Proxy.{RealtimeConnection, VoiceDiagnostics, VoiceEngine}

  def forward(frame, state) do
    case RealtimeConnection.send_frame(state.upstream, frame) do
      {:ok, upstream} -> {:ok, %{state | upstream: upstream}}
      :error -> disconnected(state, "write_failed")
    end
  end

  def handle_info(message, state, on_data) do
    case RealtimeConnection.stream(state.upstream, message) do
      {:ok, upstream, frames} -> relay(frames, %{state | upstream: upstream}, on_data)
      :unknown -> {:ok, state}
      :error -> disconnected(state, "read_failed")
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
      {:ok, out, state} ->
        relay(rest, state, on_data, [out | pending])

      {:emit, frames, state} ->
        relay(rest, state, on_data, Enum.reverse(frames, pending))

      {:stop, reason, code, %{voice_failure: _, target: %{bridge: _}} = stopped} ->
        stopped = update_in(stopped.target.bridge, &VoiceEngine.trailing_usage(&1, rest))
        flush_pending({:stop, reason, code, stopped}, pending)

      {:stop, _, _, _} = stop ->
        flush_pending(stop, pending)

      :error ->
        flush_pending(disconnected(state, "invalid_frame"), pending)
    end
  end

  def relay([{:ping, data} | rest], state, on_data, pending) do
    case RealtimeConnection.send_frame(state.upstream, {:pong, data}) do
      {:ok, upstream} -> relay(rest, %{state | upstream: upstream}, on_data, pending)
      :error -> flush_pending(disconnected(state, "write_failed"), pending)
    end
  end

  def relay([{:pong, _} | rest], state, on_data, pending),
    do: relay(rest, state, on_data, pending)

  def relay([{:close, code, reason} | _], state, _, pending) do
    state =
      if code in [nil, 1000] do
        state
      else
        remember(state, VoiceDiagnostics.closed(VoiceDiagnostics.stage(state), code))
      end

    {:stop, :normal, {code || 1000, reason || ""}, Enum.reverse(pending), state}
  end

  def relay([_invalid | _], state, _, pending),
    do: flush_pending(disconnected(state, "invalid_frame"), pending)

  defp flush_pending(stop, []), do: stop

  defp flush_pending({:stop, reason, code, state}, pending),
    do: {:stop, reason, code, Enum.reverse(pending), state}

  defp disconnected(state, reason),
    do: failed(state, VoiceDiagnostics.failure(VoiceDiagnostics.stage(state), reason))

  def failed(state, failure) do
    {:stop, :normal, {1011, "Realtime provider disconnected."}, remember(state, failure)}
  end

  defp remember(%{target: _} = state, failure), do: Map.put_new(state, :voice_failure, failure)
  defp remember(state, _failure), do: state

  def terminate(_reason, %{upstream: upstream}), do: RealtimeConnection.close(upstream)
  def terminate(_reason, _state), do: :ok
end
