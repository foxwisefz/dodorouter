defmodule DodoRouterWeb.RealtimeSocket do
  @moduledoc false
  @behaviour WebSock

  alias DodoRouter.Proxy.RealtimeConnection
  require Logger

  @impl true
  def init(%{connect: connect}) do
    case connect.() do
      {:ok, upstream, on_response_done} ->
        {:ok, %{upstream: upstream, on_response_done: on_response_done}}

      {:error, _} ->
        message = "Could not connect to a Realtime provider."

        error =
          Jason.encode!(%{
            type: "error",
            event_id: "event_" <> Ecto.UUID.generate(),
            error: %{type: "server_error", code: "upstream_unavailable", message: message}
          })

        {:stop, :normal, {1011, message}, {:text, error}, nil}
    end
  end

  @impl true
  def handle_in({data, opcode: :text}, state) do
    case RealtimeConnection.send_frame(state.upstream, {:text, data}) do
      {:ok, upstream} -> {:ok, %{state | upstream: upstream}}
      :error -> upstream_lost(state)
    end
  end

  def handle_in({_data, opcode: :binary}, state),
    do: {:stop, :normal, {1003, "Realtime events must be JSON text."}, state}

  @impl true
  def handle_info(_message, nil), do: {:ok, nil}

  def handle_info(message, state) do
    case RealtimeConnection.stream(state.upstream, message) do
      {:ok, upstream, frames} -> relay(frames, %{state | upstream: upstream}, [])
      :unknown -> {:ok, state}
      :error -> upstream_lost(state)
    end
  end

  defp relay([], state, []), do: {:ok, state}
  defp relay([], state, messages), do: {:push, Enum.reverse(messages), state}

  defp relay([{:text, data} = frame | rest], state, messages) do
    observe_response(data, state.on_response_done)
    relay(rest, state, [frame | messages])
  end

  defp relay([{:ping, data} | rest], state, messages) do
    case RealtimeConnection.send_frame(state.upstream, {:pong, data}) do
      {:ok, upstream} -> relay(rest, %{state | upstream: upstream}, messages)
      :error -> upstream_lost(state)
    end
  end

  defp relay([{:pong, _} | rest], state, messages), do: relay(rest, state, messages)

  defp relay([{:close, code, reason} | _], state, messages),
    do: {:stop, :normal, {code || 1000, reason || ""}, Enum.reverse(messages), state}

  defp relay([_invalid | _], state, _messages), do: upstream_lost(state)

  defp upstream_lost(state),
    do: {:stop, :normal, {1011, "Realtime provider disconnected."}, state}

  defp observe_response(data, on_response_done) do
    # Avoid parsing/copying routine base64 audio deltas. Escaped JSON strings
    # can encode the event type, so fall back to the parser when present.
    with true <- String.contains?(data, ["response.done", "\\"]),
         {:ok, %{"type" => "response.done", "response" => response}} when is_map(response) <-
           Jason.decode(data) do
      on_response_done.(response)
    end
  catch
    # Both database exceptions and exits from a disconnected logger must
    # leave the current audio turn available to the client.
    _kind, _reason -> Logger.warning("Could not record Realtime response usage")
  end

  @impl true
  def terminate(_reason, %{upstream: upstream}), do: RealtimeConnection.close(upstream)
  def terminate(_reason, nil), do: :ok
end
