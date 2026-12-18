defmodule DodoRouter.Proxy.Speech do
  @moduledoc "A dedicated ElevenLabs audio stream. No chat adapter or chat fallback."
  alias DodoRouter.{Logs, Providers}

  alias DodoRouter.Proxy.SpeechRequest
  @preview_limit 2 * 1024 * 1024
  @timeout 30_000

  def prepare(router, body, query \\ %{}) do
    with {:ok, request} <- SpeechRequest.parse(body, query), do: connect(router, request)
  end

  defp connect(router, request) do
    with id when is_binary(id) <- router.speech_provider_key_id,
         %{provider_slug: "elevenlabs"} = key <- Providers.get_provider_key(router.user, id),
         secret when is_binary(secret) and secret != "" <- Providers.resolve_api_key(key) do
      {:ok, Map.merge(request, %{key: key, secret: secret})}
    else
      _ -> {:error, "Assign an ElevenLabs connection in Edit Router."}
    end
  end

  def stream(%{params: params, secret: secret} = speech, sink, initial, capture?, topic \\ nil) do
    opts = [
      url: "https://api.elevenlabs.io/v1/text-to-speech/#{params["voice"]}/stream",
      params: speech.query,
      headers: [{"xi-api-key", secret}],
      json: speech.json,
      retry: false,
      redirect: false,
      decode_body: false,
      into: :self,
      receive_timeout: @timeout
    ]

    state = %{
      started: System.monotonic_time(:millisecond),
      first: nil,
      at: nil,
      chunks: 0,
      bytes: 0,
      format: speech.format,
      characters: String.length(params["input"]),
      provider_request_id: nil,
      saved: if(capture? and speech.format == "pcm_24000", do: []),
      target: initial,
      character_cost: nil
    }

    if topic do
      cancellable(topic, opts, state, sink)
    else
      request(opts, state, sink, nil)
    end
  end

  # Req.post waits for response headers even with into: :self. A linked task
  # owns that wait and the upstream socket. Only the Plug owner writes audio.
  defp cancellable(topic, opts, state, sink) do
    :ok = Phoenix.PubSub.subscribe(DodoRouter.PubSub, topic)
    owner = self()
    upstream = %{state | target: nil}

    task =
      Task.async(fn ->
        request(
          opts,
          upstream,
          fn _, data, info ->
            send(
              owner,
              {self(), :chunk, data,
               Map.take(info, [:format, :characters, :character_cost, :provider_request_id])}
            )

            receive do
              :written -> {:ok, nil}
              :cancel_synthesis -> {:error, nil}
            end
          end,
          owner
        )
      end)

    try do
      relay(task, topic, sink, state, :opening)
    after
      Phoenix.PubSub.unsubscribe(DodoRouter.PubSub, topic)
    end
  end

  defp relay(%Task{pid: pid, ref: ref} = task, topic, sink, state, phase) do
    receive do
      {:cancel_speech, ^topic} when phase == :opening ->
        Task.shutdown(task, :brutal_kill)
        finish(state, "cancelled", 499)

      {:cancel_speech, ^topic} ->
        send(pid, :cancel_synthesis)
        relay(task, topic, sink, state, :stopping)

      {^pid, :ready} ->
        relay(task, topic, sink, state, :streaming)

      {^pid, :chunk, _, _} when phase == :stopping ->
        relay(task, topic, sink, state, phase)

      {^pid, :chunk, data, info} ->
        {status, target} = sink.(state.target, data, info)
        send(pid, if(status == :ok, do: :written, else: :cancel_synthesis))
        relay(task, topic, sink, %{state | target: target}, phase)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        %{result | target: state.target}
    after
      @timeout + 1000 ->
        Task.shutdown(task, :brutal_kill)
        finish(state, "failed", 504)
    end
  end

  defp request(opts, state, sink, owner) do
    case Req.post(Keyword.merge(opts, Application.get_env(:dodo_router, :speech_req_options, []))) do
      {:ok, %Req.Response{status: 200} = resp} ->
        if owner, do: send(owner, {self(), :ready})
        cost = Req.Response.get_header(resp, "character-cost") |> List.first() |> cost_units()

        request_id =
          case Req.Response.get_header(resp, "request-id") do
            [id] -> if Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, id), do: id
            _ -> nil
          end

        state = %{state | character_cost: cost, provider_request_id: request_id}

        case Req.Response.get_header(resp, "content-type") do
          ["audio/" <> _] ->
            consume(resp, sink, state)

          ["application/octet-stream" <> _] ->
            consume(resp, sink, state)

          _ ->
            stop(resp, state, "failed", 502)
        end

      {:ok, resp} ->
        stop(
          resp,
          state,
          "failed",
          if(resp.status in [400, 422, 429], do: resp.status, else: 502)
        )

      {:error, _} ->
        finish(state, "failed", 502)
    end
  end

  defp cost_units(n) when is_binary(n) and byte_size(n) <= 10 do
    cond do
      Regex.match?(~r/\A[0-9]+\z/, n) -> String.to_integer(n)
      Regex.match?(~r/\A[0-9]+\.[0-9]+\z/, n) -> String.to_float(n)
      true -> nil
    end
  end

  defp cost_units(_), do: nil

  # Only consume messages for this stream. Stop upstream at the first failed
  # client write, including when there is already queued audio in the mailbox.
  defp consume(%{body: %{ref: ref}} = response, sink, state) do
    receive do
      :cancel_synthesis ->
        stop(response, state, "cancelled", 499)

      {^ref, _} = msg ->
        case Req.parse_message(response, msg) do
          {:ok, [data: ""]} ->
            consume(response, sink, state)

          {:ok, [data: data]} ->
            state = observe(state, data)

            case sink.(state.target, data, state) do
              {:ok, next} -> consume(response, sink, %{state | target: next})
              {:error, closed} -> stop(response, %{state | target: closed}, "cancelled", 499)
            end

          {:ok, [trailers: _]} ->
            consume(response, sink, state)

          {:ok, [:done]} when state.bytes > 0 ->
            if String.starts_with?(state.format, "pcm_") and rem(state.bytes, 2) != 0,
              do: finish(state, "failed", 502),
              else: finish(state, "completed", 200)

          _ ->
            stop(response, state, "failed", 502)
        end
    after
      @timeout -> stop(response, state, "failed", 504)
    end
  end

  defp stop(response, state, status, code) do
    Req.cancel_async_response(response)
    finish(state, status, code)
  end

  defp observe(state, data) do
    saved =
      if state.saved && state.bytes < @preview_limit do
        size = min(byte_size(data), @preview_limit - state.bytes)
        [:binary.copy(binary_part(data, 0, size)) | state.saved]
      else
        state.saved
      end

    %{
      state
      | first: state.first || elapsed(state),
        at: state.at || System.system_time(:millisecond),
        chunks: state.chunks + 1,
        bytes: state.bytes + byte_size(data),
        saved: saved
    }
  end

  defp elapsed(state), do: System.monotonic_time(:millisecond) - state.started

  defp finish(state, status, code),
    do: Map.merge(state, %{status: status, http: code, latency: elapsed(state)})

  def log(speech, result, attrs) do
    %{"voice" => voice, "model" => model} = speech.params
    status = if result.status == "completed", do: "success", else: "error"
    price = if status == "success", do: list_price(model, result.characters)

    summary = %{
      status: result.status,
      voice: voice,
      bytes: result.bytes,
      chunks: result.chunks,
      duration_ms: SpeechRequest.duration(result.format, result.bytes),
      output_format: result.format,
      provider_request_id: result.provider_request_id,
      characters: result.characters,
      character_cost: result.character_cost,
      first_audio_ms: result.first
    }

    attempt = %{
      position: 0,
      provider: "elevenlabs",
      model: model,
      provider_key_id: speech.key.id,
      status: status,
      http_status: result.http,
      latency_ms: result.latency
    }

    log =
      Map.merge(attrs, %{
        status: status,
        http_status: result.http,
        call_type: "speech",
        final_provider: "elevenlabs",
        final_model: model,
        attempted_steps: [attempt],
        latency_ms: result.latency,
        ttfb_ms: result.first,
        request_body: Jason.encode!(speech.params),
        response_body: Jason.encode!(summary),
        list_cost_usd: price,
        truncation_flags: []
      })

    {info, clips} = clips(result)
    Logs.create_voice_log(log, info, clips)
  end

  # Published API list rates in USD per input character, separate from
  # subscription-specific credits or the owner's actual bill.
  @doc "List price in USD for a character count, or nil when the model is unpriced."
  def list_price(model, n) do
    cond do
      model in ~w(eleven_flash_v2_5 eleven_turbo_v2_5 eleven_flash_v2 eleven_turbo_v2) ->
        Decimal.mult(Decimal.new("0.00004"), n)

      model in ~w(eleven_multilingual_v2 eleven_v3 eleven_v4) ->
        Decimal.mult(Decimal.new("0.00008"), n)

      true ->
        nil
    end
  end

  @rate 24_000
  defp clips(%{saved: nil}), do: {%{}, []}
  defp clips(%{bytes: bytes}) when bytes < 2, do: {%{"output" => "unavailable"}, []}

  defp clips(result) do
    size = min(result.bytes - rem(result.bytes, 2), @preview_limit)
    pcm = result.saved |> Enum.reverse() |> IO.iodata_to_binary() |> binary_part(0, size)

    wav =
      <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        @rate::little-32, @rate * 2::little-32, 2::little-16, 16::little-16, "data",
        size::little-32, pcm::binary>>

    status =
      if result.status == "completed" and size == result.bytes, do: "saved", else: "partial"

    {%{"output" => status},
     [
       %{
         side: "output",
         started_at_ms: result.at,
         duration_ms: round(size * 500 / @rate),
         wav: wav
       }
     ]}
  end
end
