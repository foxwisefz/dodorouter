defmodule DodoRouter.Proxy.Adapters.XAIResponses do
  @moduledoc "Native xAI Responses. SSE parsing is a side channel for logs only."
  alias DodoRouter.Proxy.Adapter
  alias DodoRouter.Proxy.Adapters.ResponsesAPI
  alias DodoRouter.Routers.RoutingStep

  @event_budget 512 * 1024

  def endpoint, do: "https://api.x.ai/v1/responses"

  def call(request, %RoutingStep{} = step, api_key, client_headers \\ []) do
    post(request, step, api_key, client_headers, nil)
  end

  def stream(request, %RoutingStep{} = step, api_key, send_chunk, client_headers \\ []) do
    post(Map.put(request, "stream", true), step, api_key, client_headers, send_chunk)
  end

  defp post(request, step, key, client_headers, sink) do
    headers = ResponsesAPI.build_headers(key, client_headers: client_headers)

    body =
      request
      |> Map.put("model", step.model)
      |> Adapter.inject_reasoning_effort(step.reasoning_effort, :responses)

    bytes = Adapter.record_outbound_body(body)
    meta = %{outbound_headers: headers, outbound_body: body}
    start = System.monotonic_time(:millisecond)

    opts = [
      url: endpoint(),
      json: body,
      headers: headers,
      retry: false,
      redirect: false,
      receive_timeout: Adapter.receive_timeout()
    ]

    opts = if sink, do: [into: :self, decode_body: false, compressed: false] ++ opts, else: opts
    timing = %{"payload_size_bytes" => bytes, "ttfb_ms" => nil}

    case Req.post(
           Keyword.merge(opts, Application.get_env(:dodo_router, :xai_responses_req_options, []))
         ) do
      {:ok, %Req.Response{status: 200, headers: upstream} = resp} when not is_nil(sink) ->
        Adapter.record_stream_response_headers(upstream)

        state = %{
          buffer: "",
          events: [],
          budget: @event_budget,
          terminal: nil,
          started: start,
          timing: timing,
          meta: Map.put(meta, :headers, upstream)
        }

        receive_stream(resp, sink, state)

      {:ok, %Req.Response{status: 200, body: response, headers: upstream}}
      when is_map(response) ->
        success(response, Map.put(meta, :headers, upstream), timing)

      {:ok, resp} ->
        body =
          if sink do
            raw = Enum.join(resp.body)

            case Jason.decode(raw) do
              {:ok, value} -> value
              _ -> raw
            end
          else
            resp.body
          end

        status = if resp.status == 200, do: 502, else: resp.status

        {:error, categorize(status, body),
         Map.merge(meta, %{
           status: status,
           headers: resp.headers,
           body: body,
           latency_ms: elapsed(start)
         })}

      {:error, reason} ->
        {:error, reason_for(reason),
         Map.merge(meta, %{reason: reason, latency_ms: elapsed(start)})}
    end
  end

  defp categorize(status, %{"error" => message}) when is_binary(message),
    do: Adapter.categorize_error(status, %{"message" => message})

  defp categorize(status, message) when is_binary(message),
    do: Adapter.categorize_error(status, %{"message" => message})

  defp categorize(status, body) when is_map(body), do: Adapter.categorize_error(status, body)
  defp categorize(status, _), do: Adapter.categorize_error(status)

  defp success(body, meta, timing) do
    usage = ResponsesAPI.convert_usage(body["usage"] || %{})
    normalized = Adapter.extract_usage(%{"usage" => usage})
    {:ok, Map.put(body, "_meta", timing), Map.put(meta, :usage, normalized)}
  end

  defp receive_stream(%{body: %{ref: ref}} = resp, sink, state) do
    receive do
      {^ref, _} = message ->
        case Req.parse_message(resp, message) do
          {:ok, [data: ""]} ->
            receive_stream(resp, sink, state)

          {:ok, [data: data]} ->
            timing = Map.update!(state.timing, "ttfb_ms", &(&1 || elapsed(state.started)))
            state = %{state | timing: timing}

            case sink.({:native_responses, data}) do
              {:error, _} ->
                Req.cancel_async_response(resp)
                failure(state, :client_disconnected, 499)

              _ ->
                receive_stream(resp, sink, consume(state, data))
            end

          {:ok, [trailers: _]} ->
            receive_stream(resp, sink, state)

          {:ok, [:done]} ->
            finish(consume(state, "\n\n"))

          {:error, reason} ->
            failure(state, reason_for(reason), 502)

          _ ->
            failure(state, :server_error, 502)
        end
    after
      Adapter.receive_timeout() ->
        Req.cancel_async_response(resp)
        failure(state, :timeout, 504)
    end
  end

  defp consume(state, data) do
    [tail | frames] =
      :binary.split(state.buffer <> data, ["\r\n\r\n", "\n\n"], [:global]) |> Enum.reverse()

    Enum.reduce(Enum.reverse(frames), %{state | buffer: tail}, &consume_frame/2)
  end

  defp consume_frame(frame, state) do
    lines = :binary.split(frame, ["\r\n", "\n"], [:global])
    payload = for <<"data:", data::binary>> <- lines, do: data

    case Jason.decode(Enum.join(payload, "\n")) do
      {:ok, %{} = event} ->
        state =
          if event["type"] in ~w(response.completed response.incomplete response.failed error response.error),
            do: %{state | terminal: event},
            else: state

        if state.budget >= byte_size(frame) do
          %{state | events: [event | state.events], budget: state.budget - byte_size(frame)}
        else
          %{state | budget: -1}
        end

      _ ->
        state
    end
  end

  defp finish(%{terminal: %{"type" => type, "response" => response}} = state)
       when type in ~w(response.completed response.incomplete) and is_map(response) do
    success(with_events(response, state), state.meta, state.timing)
  end

  defp finish(state), do: failure(state, :server_error, 502)

  defp with_events(response, state) do
    body = Map.put(response, "dodo_stream_events", Enum.reverse(state.events))
    if state.budget < 0, do: Map.put(body, "dodo_stream_events_truncated", true), else: body
  end

  defp failure(state, reason, status) do
    delivered = state.timing["ttfb_ms"] != nil
    body = state.terminal || %{"error" => %{"message" => "xAI stream ended before completion"}}
    response = if is_map(body["response"]), do: body["response"], else: body

    {:error, reason,
     Map.merge(state.meta, %{
       status: status,
       body: body,
       native_response: with_events(response, state),
       native_responses_started: delivered,
       chunks_sent: delivered,
       partial_content: if(delivered, do: ""),
       latency_ms: elapsed(state.started)
     })}
  end

  defp reason_for(%Req.TransportError{reason: :timeout}), do: :timeout
  defp reason_for(_), do: :unknown
  defp elapsed(start), do: System.monotonic_time(:millisecond) - start
end
