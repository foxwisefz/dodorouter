defmodule DodoRouter.Proxy.Speech do
  @moduledoc "A dedicated ElevenLabs PCM stream. No chat adapter, chat fallback or provider header forwarding."
  alias DodoRouter.{Logs, Providers}

  @rate 24_000
  @preview_limit 2 * 1024 * 1024
  @timeout 30_000

  def prepare(router, %{"input" => text, "voice" => voice, "model" => model} = params)
      when is_binary(text) and byte_size(text) in 1..160_000 and is_binary(voice) and
             is_binary(model) do
    with [] <- Map.keys(params) -- ~w(input voice model response_format),
         "pcm" <- Map.get(params, "response_format", "pcm"),
         true <-
           valid?(voice) and valid?(model) and String.trim(text) != "" and
             not String.contains?(text, <<0>>),
         id when is_binary(id) <- router.speech_provider_key_id,
         %{provider_slug: "elevenlabs"} = key <- Providers.get_provider_key(router.user, id),
         secret when is_binary(secret) and secret != "" <- Providers.resolve_api_key(key) do
      {:ok, %{key: key, secret: secret, params: params}}
    else
      nil -> {:error, "Assign an ElevenLabs connection in Edit Router."}
      _ -> {:error, "Check voice, model, input and response_format (pcm)."}
    end
  end

  def prepare(_, _), do: {:error, "Provide input text, an ElevenLabs voice ID and model."}

  defp valid?(id), do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, id)

  def stream(%{params: params, secret: secret}, sink, initial, capture?) do
    opts = [
      url: "https://api.elevenlabs.io/v1/text-to-speech/#{params["voice"]}/stream",
      params: [output_format: "pcm_24000"],
      headers: [{"xi-api-key", secret}],
      json: %{text: params["input"], model_id: params["model"]},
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
      saved: if(capture?, do: []),
      target: initial,
      character_cost: nil
    }

    case Req.post(Keyword.merge(opts, Application.get_env(:dodo_router, :speech_req_options, []))) do
      {:ok, %Req.Response{status: 200} = resp} ->
        cost = Req.Response.get_header(resp, "character-cost") |> List.first() |> cost_units()

        case Req.Response.get_header(resp, "content-type") do
          ["audio/" <> _] ->
            consume(resp, sink, %{state | character_cost: cost})

          ["application/octet-stream" <> _] ->
            consume(resp, sink, %{state | character_cost: cost})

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
    case Integer.parse(n) do
      {cost, ""} when cost >= 0 -> cost
      _ -> nil
    end
  end

  defp cost_units(_), do: nil

  # Only consume messages for this stream. Stop upstream at the first failed
  # client write, including when there is already queued audio in the mailbox.
  defp consume(%{body: %{ref: ref}} = response, sink, state) do
    receive do
      {^ref, _} = msg ->
        case Req.parse_message(response, msg) do
          {:ok, [data: ""]} ->
            consume(response, sink, state)

          {:ok, [data: data]} ->
            state = observe(state, data)

            case sink.(state.target, data) do
              {:ok, next} -> consume(response, sink, %{state | target: next})
              {:error, closed} -> stop(response, %{state | target: closed}, "cancelled", 499)
            end

          {:ok, [trailers: _]} ->
            consume(response, sink, state)

          {:ok, [:done]} when state.bytes > 0 and rem(state.bytes, 2) == 0 ->
            finish(state, "completed", 200)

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
    %{"input" => text, "voice" => voice, "model" => model} = speech.params
    status = if result.status == "completed", do: "success", else: "error"
    length = String.length(text)
    price = if status == "success", do: list_price(model, length)

    summary = %{
      status: result.status,
      voice: voice,
      bytes: result.bytes,
      chunks: result.chunks,
      duration_ms: round(result.bytes * 500 / @rate),
      characters: length,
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
  defp list_price(model, n) do
    cond do
      model in ~w(eleven_flash_v2_5 eleven_turbo_v2_5 eleven_flash_v2 eleven_turbo_v2) ->
        Decimal.mult(Decimal.new("0.00004"), n)

      model in ~w(eleven_multilingual_v2 eleven_v3 eleven_v4) ->
        Decimal.mult(Decimal.new("0.00008"), n)

      true ->
        nil
    end
  end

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
