defmodule DodoRouter.Pipelines.Executor do
  @moduledoc """
  Dispatch an isolated pipeline stage with the owner's selected credential.
  No router lookup, fallback, proxy logging, or production configuration writes.
  All costs are comparable list USD, independent of subscription status.
  """
  alias DodoRouter.{Models, Providers, Replays}
  alias DodoRouter.Proxy.{Adapter, Speech, SpeechRequest}
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouter.Pipelines.Writer

  @unknown {:error, "Missing price. Configure the stage rates or select a priced model."}
  @invalid {:error, "Check the stage settings and provider connection."}
  @cancelled {:error, "Cancelled."}
  @bytes_per_second 48_000

  def estimate(scope, router, stage, input_bytes) do
    with {:ok, target} <- prepare(scope, router, stage) do
      {:ok, reserve(target, input_bytes)}
    end
  end

  def execute(scope, router, stage, input, cancelled?, opening \\ nil) do
    started = now()

    with {:ok, target} <- prepare(scope, router, stage),
         false <- cancelled?.(),
         secret when is_binary(secret) and secret != "" <- Providers.resolve_api_key(target.key) do
      run(target, secret, input, started, cancelled?, opening)
    else
      true -> @cancelled
      {:error, _} = err -> err
      _ -> @invalid
    end
  rescue
    _ -> {:error, "Provider call failed."}
  end

  defp prepare(%{user: %{id: id} = user}, %{user_id: id} = router, stage) do
    with {:ok, key_id} <- Ecto.UUID.cast(stage["provider_key_id"]),
         model when is_binary(model) and model != "" <- stage["model"] do
      case stage["type"] do
        "text" -> writer(user, router.id, key_id, model, stage)
        "speech" -> speaker(user, key_id, model, stage)
        _ -> @invalid
      end
    else
      _ -> @invalid
    end
  end

  defp prepare(_, _, _), do: @invalid

  defp writer(user, router_id, key_id, model, stage) do
    system = stage["system_prompt"] || ""
    limit = stage["max_tokens"] || 800

    with true <- is_binary(system) and limit in 1..65_536,
         {:ok, step} <-
           Replays.build_step(user, router_id, key_id, model, stage["reasoning_effort"]),
         adapter when not is_nil(adapter) <- Registry.adapter_for(step.provider) do
      row = Models.get_metered_model(step.provider, model)
      input = price(row && row.input_price_per_million, stage["usd_per_million_input_tokens"])
      output = price(row && row.output_price_per_million, stage["usd_per_million_output_tokens"])

      if input && output do
        {:ok,
         %{
           type: :text,
           key: step.provider_key,
           adapter: adapter,
           step: step,
           limit: limit,
           system: system,
           history: Map.get(stage, "history", []),
           input: input,
           output: output
         }}
      else
        @unknown
      end
    else
      _ -> @invalid
    end
  end

  defp price(%Decimal{} = value, _), do: Decimal.to_float(value)
  defp price(_, fallback) when is_number(fallback) and fallback > 0, do: fallback
  defp price(_, _), do: nil

  defp speaker(user, key_id, model, stage) do
    limit = stage["max_characters"] || 1200
    seconds = stage["seconds"] || 30
    voices = stage["voices"] || %{}
    params = Map.take(stage, ~w(voice model voice_settings))

    with true <- limit in 1..16_000 and seconds in 1..60 and is_map(voices),
         %{provider_slug: "elevenlabs"} = key <- Providers.get_provider_key(user, key_id),
         true <-
           Enum.all?([stage["voice"] | Map.values(voices)], fn voice ->
             match?(
               {:ok, _},
               SpeechRequest.parse(Map.merge(params, %{"input" => "test", "voice" => voice}), %{})
             )
           end) do
      rate = price(Speech.list_price(model, 1000), stage["usd_per_1000_characters"])

      if rate do
        {:ok,
         %{
           type: :speech,
           key: key,
           params: params,
           interrupt: stage["interrupt_after_ms"],
           voices: Map.new(voices, fn {name, id} -> {String.downcase(name), id} end),
           limit: limit,
           bytes: seconds * @bytes_per_second,
           rate: rate
         }}
      else
        @unknown
      end
    else
      _ -> @invalid
    end
  end

  # One token per UTF-8 byte plus overhead for chat framing. Actual costs
  # depend on provider tokenization and are reconciled with reported usage.
  defp reserve(%{type: :text} = t, bytes),
    do: cost(t, bytes + byte_size(t.system) + history_bytes(t.history) + 256, t.limit)

  defp reserve(%{type: :speech} = t, _), do: t.rate * t.limit / 1000
  defp cost(t, input, output), do: (t.input * input + t.output * output) / 1_000_000

  # The Gemini adapter's candidate count excludes thinking tokens.
  defp billable_output("google", %{
         total_tokens: total,
         prompt_tokens: input,
         completion_tokens: output
       })
       when is_integer(total) and is_integer(input) and is_integer(output),
       do: max(output, total - input)

  defp billable_output(_, usage), do: usage.completion_tokens

  defp cap(request, "openai-codex", limit),
    do: Map.put(request, Adapter.passthrough_key(), %{"max_output_tokens" => limit})

  defp cap(request, _, limit), do: Map.put(request, "max_tokens", limit)

  defp history_bytes([]), do: 0
  defp history_bytes(messages), do: byte_size(Jason.encode!(messages))

  defp run(%{type: :text} = t, secret, input, started, cancelled?, opening) do
    user = %{"role" => "user", "content" => input}

    messages =
      if(t.system == "", do: [], else: [%{"role" => "system", "content" => t.system}]) ++
        t.history ++ [user]

    request =
      %{
        "messages" => messages,
        "model" => t.step.model,
        "stream" => false
      }
      |> cap(t.step.provider, t.limit)

    response =
      if opening && Writer.supports?(t) do
        Writer.stream(t, request, secret, opening, cancelled?)
      else
        t.adapter.call(request, t.step, secret, [])
      end

    case response do
      {:ok, %{"choices" => [%{"message" => %{"content" => text}} | _]} = body, _}
      when is_binary(text) and text != "" ->
        usage = Adapter.extract_usage(body)
        output = billable_output(t.step.provider, usage)
        reported = is_integer(usage.prompt_tokens) and is_integer(output)

        amount =
          if reported,
            do: cost(t, usage.prompt_tokens, output),
            else: reserve(t, byte_size(input))

        metrics = %{
          "input_tokens" => usage.prompt_tokens,
          "output_tokens" => output,
          "cost_basis" => if(reported, do: "reported_tokens", else: "reserved"),
          "elapsed_ms" => now() - started
        }

        if cancelled?.(),
          do: @cancelled,
          else:
            {:ok,
             %{
               output: text,
               cost_usd: amount,
               wav: nil,
               metrics: Map.put(metrics, "first_sentence_ms", body["_first_sentence_ms"]),
               writer_started: body["_writer_started_ms"] || started
             }}

      {:error, _, %{status: status}} when status in 400..599 ->
        {:error, "Writer rejected the request (HTTP #{status})."}

      {:error, :timeout, _} ->
        {:error, "Writer timed out."}

      {:ok, _, _} ->
        {:error, "Writer returned no text. Check the output token limit and reasoning settings."}

      _ ->
        {:error, "Writer connection failed."}
    end
  end

  defp run(%{type: :speech} = t, secret, input, started, cancelled?, _) do
    speak(t, secret, input, started, cancelled?, nil)
    |> finish(t, started)
  end

  # A preview has a single budget, sample clock and byte limit across both
  # requests. The queue retains PCM and text, never provider credentials.
  def preview(scope, router, stage, input, cancelled?, reserved, partial, final?) do
    with {:ok, t} <- prepare(scope, router, stage),
         true <- reserve(t, 0) <= reserved,
         false <- cancelled?.(),
         secret when is_binary(secret) and secret != "" <- Providers.resolve_api_key(t.key) do
      started = if partial, do: partial.started, else: now()

      case speak(t, secret, input, started, cancelled?, partial) do
        {:error, _} = err -> err
        state when final? -> finish(state, t, started)
        state -> {:ok, state}
      end
    else
      _ -> @invalid
    end
  rescue
    _ -> {:error, "Speech synthesis failed."}
  end

  defp speak(t, secret, input, started, cancelled?, partial) do
    initial =
      partial ||
        %{
          parts: [],
          size: 0,
          first: nil,
          characters: 0,
          lines: [],
          requests: 0,
          started: started,
          starvation: 0,
          prefix: "",
          interrupt: t.interrupt,
          discarded: 0
        }

    script = input |> String.codepoints() |> Enum.take(t.limit) |> Enum.join()
    prefix = initial.prefix

    case script do
      _ when initial.size >= t.bytes ->
        initial

      <<^prefix::binary, tail::binary>> ->
        lines = String.split(tail, "\n")
        # Only the rest of the same line inherits the original speaker.
        [head | rest] = lines
        prior = prefix |> String.split("\n") |> List.last()

        first =
          if String.trim(prior) == "" do
            utterance(t, String.trim(head))
          else
            {voice, _} = utterance(t, String.trim(prior))
            {voice, String.trim(head)}
          end

        segments = [first | Enum.map(rest, &utterance(t, String.trim(&1)))]
        synthesize(segments, t, secret, started, cancelled?, %{initial | prefix: script})

      _ ->
        {:error, "Streamed opening did not match the completed script."}
    end
  end

  defp synthesize(segments, t, secret, started, cancelled?, initial) do
    segments
    |> Enum.reject(fn {_, words} -> words == "" end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.reduce_while(initial, fn group, state ->
      voice = elem(hd(group), 0)
      text = Enum.map_join(group, "\n", &elem(&1, 1))
      params = Map.merge(t.params, %{"voice" => voice, "input" => text})

      with false <- cancelled?.(),
           {:ok, request} <- SpeechRequest.parse(params, %{}) do
        sink = fn acc, bytes, _ -> collect(acc, bytes, t.bytes, started, cancelled?) end
        result = Speech.stream(Map.put(request, :secret, secret), sink, state, false)
        acc = result.target

        next = %{
          acc
          | characters: state.characters + result.characters,
            requests: state.requests + 1,
            lines: [text | state.lines]
        }

        cond do
          acc.size == t.bytes ->
            {:halt, next}

          result.status == "completed" ->
            {:cont, next}

          result.status == "cancelled" ->
            {:halt, @cancelled}

          result.http == 429 ->
            {:halt, {:error, "Speech synthesis rate limited (HTTP 429)."}}

          result.http in [400, 422] ->
            {:halt,
             {:error, "Speech provider rejected the voice or input (HTTP #{result.http})."}}

          true ->
            {:halt,
             {:error, "Speech synthesis failed. Check the speech connection and voice IDs."}}
        end
      else
        true -> {:halt, @cancelled}
        _ -> {:halt, @invalid}
      end
    end)
  end

  defp utterance(t, line) do
    case Regex.run(~r/^([a-zA-Z][a-zA-Z0-9_-]{0,39}):(?!\/\/)\s*(.*)$/u, line) do
      [_, label, text] ->
        {Map.get(t.voices, String.downcase(label), t.params["voice"]), text}

      _ ->
        {t.params["voice"], line}
    end
  end

  defp collect(state, data, limit, started, cancelled?) do
    if cancelled?.() do
      {:error, state}
    else
      n = min(limit - state.size, byte_size(data))
      size = state.size + n
      elapsed = now() - started
      first = state.first || if(size >= 2, do: elapsed)
      # At 24 kHz mono s16, every 48 bytes buys 1ms of playback.
      # Only a new complete sample can end a starvation interval.
      starvation =
        if state.first && div(size, 2) > div(state.size, 2) do
          max(state.starvation, elapsed - state.first - div(state.size, 48))
        else
          state.starvation
        end

      # Simulate immediate playback. Only samples received by the cutoff
      # contribute to the buffer that would be discarded at that instant.
      discarded =
        if state.interrupt && first && elapsed - first <= state.interrupt do
          max(0, div(size, 48) + starvation - state.interrupt)
        else
          state.discarded
        end

      acc = %{
        state
        | discarded: discarded,
          starvation: starvation,
          parts: [binary_part(data, 0, n) | state.parts],
          size: size,
          first: first
      }

      if size == limit, do: {:error, acc}, else: {:ok, acc}
    end
  end

  defp finish({:error, _} = error, _, _), do: error
  defp finish(%{size: 0}, _, _), do: {:error, "No playable audio."}

  defp finish(state, t, started) do
    pcm = state.parts |> Enum.reverse() |> IO.iodata_to_binary()
    n = byte_size(pcm)

    wav =
      <<"RIFF", n + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        24_000::little-32, 48_000::little-32, 2::little-16, 16::little-16, "data", n::little-32,
        pcm::binary>>

    metrics = %{
      "first_audio_ms" => state.first,
      "starvation_ms" => state.starvation,
      "duration_ms" => div(n * 1000, @bytes_per_second),
      "characters" => state.characters,
      "requests" => state.requests,
      "elapsed_ms" => now() - started
    }

    metrics =
      if state.interrupt do
        Map.merge(metrics, %{
          "interrupt_after_ms" => state.interrupt,
          "discarded_ms" => state.discarded
        })
      else
        metrics
      end

    {:ok,
     %{
       output: state.lines |> Enum.reverse() |> Enum.join("\n"),
       cost_usd: t.rate * state.characters / 1000,
       metrics: metrics,
       speech_started: started,
       wav: wav
     }}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
