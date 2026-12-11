defmodule DodoRouterWeb.RealtimeSocket do
  @moduledoc false
  @behaviour WebSock

  alias DodoRouter.Proxy.OpenAIRealtimeTranscript
  alias DodoRouterWeb.RealtimeRelay
  require Logger

  @impl true
  def init(%{connect: connect}) do
    case connect.() do
      {:ok, upstream, reporter} when is_function(reporter, 2) ->
        {:ok, %{upstream: upstream, reporter: reporter, transcript: []}}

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
  def handle_in(_frame, nil), do: {:ok, nil}

  def handle_in({data, opcode: :text}, %{reporter: reporter, transcript: transcript} = state) do
    with {:ok, forwarded} <- RealtimeRelay.forward({:text, data}, state) do
      {transcript, reports} = OpenAIRealtimeTranscript.forwarded(transcript, data)
      Enum.each(reports, fn {event, payload} -> report(reporter, event, payload) end)
      {:ok, %{forwarded | transcript: transcript}}
    end
  end

  def handle_in({data, opcode: :text}, state), do: RealtimeRelay.forward({:text, data}, state)

  def handle_in({_data, opcode: :binary}, state),
    do: {:stop, :normal, {1003, "Realtime events must be JSON text."}, state}

  @impl true
  def handle_info(_message, nil), do: {:ok, nil}
  def handle_info(message, state), do: RealtimeRelay.handle_info(message, state, &on_data/2)

  defp on_data({:text, data} = frame, %{reporter: reporter, transcript: transcript} = state) do
    {transcript, reports} = OpenAIRealtimeTranscript.observe(transcript, data)
    Enum.each(reports, fn {event, payload} -> report(reporter, event, payload) end)
    {:ok, frame, %{state | transcript: transcript}}
  end

  # Connections that predate a hot upgrade still hold the usage-only callback.
  defp on_data({:text, data} = frame, state) do
    observe_response(data, state.on_response_done)
    {:ok, frame, state}
  end

  defp on_data({:binary, _}, _state), do: :error

  defp report(reporter, event, payload) do
    reporter.(event, payload)
  catch
    _kind, _reason -> Logger.warning("Could not record Realtime response")
  end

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
  defdelegate terminate(reason, state), to: RealtimeRelay
end
