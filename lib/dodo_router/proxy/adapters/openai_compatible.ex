defmodule DodoRouter.Proxy.Adapters.OpenAICompatible do
  @moduledoc """
  Shared implementation for OpenAI-compatible APIs.

  Providers like Groq, Mistral, xAI, DeepSeek, and Cohere all use the same
  OpenAI-style API format with different base URLs.
  """

  require Logger

  alias DodoRouter.Proxy.Adapter
  alias DodoRouter.Proxy.FinchTelemetry
  alias DodoRouter.Routers.RoutingStep

  def call(request, %RoutingStep{} = step, api_key, base_url, opts \\ []) do
    url = base_url <> "/chat/completions"
    body = build_request_body(request, step, opts)

    headers = build_headers(api_key, opts)
    payload_size_bytes = Adapter.record_outbound_body(body)
    start_time = FinchTelemetry.mark_request_start()

    case Req.post(url, headers: headers, json: body, receive_timeout: Adapter.receive_timeout()) do
      {:ok, %{status: 200, body: response_body, headers: resp_headers}} ->
        total_ms = latency(start_time)
        upload_ms = FinchTelemetry.get_upload_ms(start_time)
        provider_processing_ms = FinchTelemetry.extract_provider_processing_ms(resp_headers)

        meta = %{
          "ttfb_ms" => total_ms,
          "upload_ms" => upload_ms,
          "payload_size_bytes" => payload_size_bytes,
          "provider_processing_ms" => provider_processing_ms
        }

        {:ok, Map.put(response_body, "_meta", meta), %{headers: resp_headers}}

      {:ok, %{status: status, body: response_body, headers: resp_headers}} ->
        provider = Keyword.get(opts, :provider, "unknown")

        Logger.error(
          "[#{provider}] Non-200 response: status=#{status} body=#{inspect(response_body)}"
        )

        reason = Adapter.categorize_error(status, response_body)

        {:error, reason,
         %{
           status: status,
           body: response_body,
           latency_ms: latency(start_time),
           headers: resp_headers
         }}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout, %{latency_ms: latency(start_time)}}

      {:error, reason} ->
        {:error, :unknown, %{reason: reason, latency_ms: latency(start_time)}}
    end
  end

  def stream(request, %RoutingStep{} = step, api_key, send_chunk, base_url, opts \\ []) do
    url = base_url <> "/chat/completions"

    stream_opts =
      if Keyword.get(opts, :supports_stream_options, true) do
        %{"include_usage" => true}
      else
        nil
      end

    body =
      build_request_body(request, step, opts)
      |> Map.put("stream", true)

    body =
      if stream_opts,
        do: Map.put(body, "stream_options", stream_opts),
        else: body

    headers = build_headers(api_key, opts)
    payload_size_bytes = Adapter.record_outbound_body(body)
    start_time = FinchTelemetry.mark_request_start()

    into_fun = fn
      {:data, data}, {req, resp} when resp.status != 200 ->
        Adapter.capture_streamed_error({:data, data}, {req, resp})

      {:data, data}, {req, resp} ->
        resp =
          if resp.private[:stream_acc] == nil do
            ttfb = System.monotonic_time(:millisecond) - start_time

            initial_acc = %{
              content: "",
              tool_calls: %{},
              usage: nil,
              finish_reason: nil,
              first_chunk_time: ttfb,
              sse_buffer: ""
            }

            Req.Response.put_private(resp, :stream_acc, initial_acc)
          else
            resp
          end

        acc = resp.private.stream_acc

        case Adapter.parse_sse_chunk(data, acc.sse_buffer) do
          {{:chunks, chunks}, buffer} ->
            acc = forward_chunks(chunks, send_chunk, acc)
            acc = %{acc | sse_buffer: buffer}
            {:cont, {req, Req.Response.put_private(resp, :stream_acc, acc)}}

          {{:chunks_then_done, chunks}, _buffer} ->
            acc = forward_chunks(chunks, send_chunk, acc)
            send_chunk.("data: [DONE]\n\n")
            acc = %{acc | sse_buffer: ""}
            {:halt, {req, Req.Response.put_private(resp, :stream_acc, acc)}}

          {:done, _buffer} ->
            send_chunk.("data: [DONE]\n\n")
            {:halt, {req, resp}}

          {:skip, buffer} ->
            acc = %{acc | sse_buffer: buffer}
            {:cont, {req, Req.Response.put_private(resp, :stream_acc, acc)}}
        end
    end

    result =
      Req.post(url,
        headers: headers,
        json: body,
        receive_timeout: Adapter.receive_timeout(),
        into: into_fun
      )

    case result do
      {:ok, %Req.Response{status: 200} = resp} ->
        acc =
          resp.private[:stream_acc] ||
            %{content: "", tool_calls: %{}, usage: nil, finish_reason: nil, first_chunk_time: nil}

        upload_ms = calculate_upload_ms(start_time)
        response_headers = FinchTelemetry.get_response_headers(start_time)
        provider_processing_ms = FinchTelemetry.extract_provider_processing_ms(response_headers)

        timing_meta = %{
          payload_size_bytes: payload_size_bytes,
          upload_ms: upload_ms,
          provider_processing_ms: provider_processing_ms
        }

        {:ok, build_final_response(acc, timing_meta), %{headers: resp.headers}}

      {:ok, %Req.Response{status: status, headers: resp_headers} = resp} ->
        error_body = Adapter.streamed_error_body(resp)
        reason = Adapter.categorize_error(status, error_body)

        {:error, reason,
         %{
           status: status,
           body: error_body,
           latency_ms: latency(start_time),
           headers: resp_headers
         }}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout, %{latency_ms: latency(start_time)}}

      {:error, reason} ->
        {:error, :unknown, %{reason: reason, latency_ms: latency(start_time)}}
    end
  end

  @doc false
  def build_request_body(request, step, opts) do
    format = Keyword.get(opts, :reasoning_format, :none)

    request
    |> Adapter.sanitize_request()
    |> Map.put("model", step.model)
    |> Adapter.inject_reasoning_effort(step.reasoning_effort, format)
  end

  @doc """
  Upstream headers: the proxy's credentials plus the client's forwardable
  headers, per the request-fidelity policy in `Adapter.build_forwarded_headers/2`.

  Delegating adapters (Groq, Mistral, xAI, DeepSeek, …) pass the client's
  headers through as the `:client_headers` opt. Reading that key here is what
  makes the policy reach them — for a while they all passed it and this
  function ignored it, so every OpenAI-family step silently forwarded nothing.
  """
  def build_headers(api_key, opts) do
    base = [
      {"Authorization", "Bearer #{api_key}"},
      {"Content-Type", "application/json"}
    ]

    extra = Keyword.get(opts, :extra_headers, [])
    client_headers = Keyword.get(opts, :client_headers, [])

    Adapter.build_forwarded_headers(client_headers, base ++ extra)
  end

  defp latency(start_time), do: System.monotonic_time(:millisecond) - start_time

  defp calculate_upload_ms(start_time) do
    FinchTelemetry.get_upload_ms(start_time)
  end

  # Feed each egress a complete SSE event. A large base64 payload may span
  # many HTTP reads, and the final read contains only the tail of the event.
  defp forward_chunks(chunks, send_chunk, acc) do
    Enum.reduce(chunks, acc, fn chunk, acc ->
      send_chunk.("data: " <> Jason.encode!(chunk) <> "\n\n")
      accumulate_chunk(acc, chunk)
    end)
  end

  defp accumulate_chunk(acc, chunk) do
    delta = get_in(chunk, ["choices", Access.at(0), "delta"]) || %{}
    finish = get_in(chunk, ["choices", Access.at(0), "finish_reason"])
    usage = chunk["usage"]

    acc
    |> update_content(delta)
    |> update_audio(delta)
    |> update_tool_calls(delta)
    |> maybe_set_finish(finish)
    |> maybe_set_usage(usage)
  end

  defp update_content(acc, %{"content" => content}) when is_binary(content) do
    %{acc | content: acc.content <> content}
  end

  defp update_content(acc, _), do: acc

  defp update_audio(acc, %{"audio" => delta}) when is_map(delta) do
    audio =
      Enum.reduce(delta, Map.get(acc, :audio, %{}), fn
        {k, part}, audio when k in ["data", "transcript"] and is_binary(part) ->
          Map.update(audio, k, [part], &[part | &1])

        {k, value}, audio when is_nil(value) or k in ["data", "transcript"] ->
          audio

        {k, value}, audio ->
          Map.put(audio, k, value)
      end)

    Map.put(acc, :audio, audio)
  end

  defp update_audio(acc, _delta), do: acc

  defp attach_audio(message, %{audio: audio}) do
    audio =
      Map.new(audio, fn
        {"data", parts} -> {"data", join_audio_data(Enum.reverse(parts))}
        {"transcript", parts} -> {"transcript", parts |> Enum.reverse() |> IO.iodata_to_binary()}
        metadata -> metadata
      end)

    Map.put(message, "audio", audio)
  end

  defp attach_audio(message, _acc), do: message

  defp join_audio_data(parts) do
    # Each delta encodes its own bytes and can carry trailing padding.
    decoded = Enum.map(parts, &Base.decode64(&1, padding: false))

    if :error in decoded do
      IO.iodata_to_binary(parts)
    else
      decoded
      |> Enum.map(fn {:ok, bytes} -> bytes end)
      |> IO.iodata_to_binary()
      |> Base.encode64()
    end
  end

  defp update_tool_calls(acc, %{"tool_calls" => tool_calls}) when is_list(tool_calls) do
    updated =
      Enum.reduce(tool_calls, acc.tool_calls, fn tc, tools ->
        idx = tc["index"]

        existing =
          Map.get(tools, idx, %{
            "id" => nil,
            "type" => "function",
            "function" => %{"name" => "", "arguments" => ""}
          })

        merged = %{
          "id" => tc["id"] || existing["id"],
          "type" => tc["type"] || existing["type"],
          "function" => %{
            "name" =>
              get_in(tc, ["function", "name"]) || get_in(existing, ["function", "name"]) || "",
            "arguments" =>
              (get_in(existing, ["function", "arguments"]) || "") <>
                (get_in(tc, ["function", "arguments"]) || "")
          }
        }

        Map.put(tools, idx, merged)
      end)

    %{acc | tool_calls: updated}
  end

  defp update_tool_calls(acc, _), do: acc

  defp maybe_set_finish(acc, nil), do: acc
  defp maybe_set_finish(acc, reason), do: %{acc | finish_reason: reason}

  defp maybe_set_usage(acc, nil), do: acc
  defp maybe_set_usage(acc, usage), do: %{acc | usage: usage}

  defp build_final_response(acc, timing_meta) do
    tool_calls_list =
      acc.tool_calls
      |> Enum.sort_by(fn {idx, _} -> idx end)
      |> Enum.map(fn {_, tc} -> tc end)

    message =
      %{"role" => "assistant", "content" => acc.content}
      |> attach_audio(acc)
      |> then(fn m ->
        if tool_calls_list != [], do: Map.put(m, "tool_calls", tool_calls_list), else: m
      end)

    meta = %{
      "ttfb_ms" => acc.first_chunk_time,
      "upload_ms" => timing_meta.upload_ms,
      "payload_size_bytes" => timing_meta.payload_size_bytes,
      "provider_processing_ms" => timing_meta.provider_processing_ms
    }

    response = %{
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => acc.finish_reason
        }
      ],
      "_meta" => meta
    }

    if acc.usage do
      Map.put(response, "usage", acc.usage)
    else
      response
    end
  end
end
