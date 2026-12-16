defmodule DodoRouter.Proxy.GeminiReplay do
  @moduledoc "One fresh Gemini Live session, seeded with context and driven by a single 16 kHz PCM question."
  alias DodoRouter.Proxy.{GeminiAudio, GeminiLiveTimeline, RealtimeConnection, VoiceTranscript}
  require Mint.HTTP

  @url "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  @chunk_bytes 1280
  @timeout 90_000
  @closed "Gemini Live disconnected before completing the turn."

  def run(api_key, model, setup, history, pcm, on_calls)
      when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 do
    url = Application.get_env(:dodo_router, :gemini_live_url, @url)
    # History mode seals the initial context without triggering generation.
    setup = Map.drop(setup, ~w(historyConfig history_config sessionResumption session_resumption))

    setup =
      if history == [],
        do: setup,
        else: Map.put(setup, "historyConfig", %{"initialHistoryInClientContent" => true})

    with {:ok, conn} <- RealtimeConnection.connect(url, [{"x-goog-api-key", api_key}]),
         {:ok, conn, [_setup_ack | rest]} <-
           DodoRouterWeb.GeminiLiveSocket.setup(conn, model, setup, :text) do
      try do
        manual =
          get_in(setup, ["realtimeInputConfig", "automaticActivityDetection", "disabled"]) == true

        with {:ok, conn} <- seed(conn, history),
             {:ok, conn} <-
               if(manual,
                 do: write(conn, %{realtimeInput: %{activityStart: %{}}}),
                 else: {:ok, conn}
               ) do
          started = now()

          state = %{
            started: started,
            deadline: started + @timeout,
            pcm: pcm,
            sent: 0,
            manual: manual,
            on_calls: on_calls,
            split_tools: model in ~w(gemini-3.8-live gemini-3.8-live-extended-thinking),
            pending_tool: false,
            prior_usage: [],
            usage: %{},
            transcript: %{},
            audio: GeminiAudio.new("output"),
            timeline: %GeminiLiveTimeline{},
            ttfb: nil,
            status: "completed"
          }

          frames(conn, rest, state)
        end
      after
        RealtimeConnection.close(conn)
      end
    else
      {:error, :setup_rejected} ->
        {:error, "Gemini Live rejected replay setup. Check the model and configuration."}

      _ ->
        {:error, "Could not connect to Gemini Live."}
    end
  end

  def run(_, _, _, _, _, _), do: {:error, "Expected signed 16-bit microphone audio."}

  defp seed(conn, []), do: {:ok, conn}

  defp seed(conn, history),
    do: write(conn, %{clientContent: %{turns: history, turnComplete: true}})

  defp write(conn, msg) do
    case RealtimeConnection.send_frame(conn, {:text, Jason.encode!(msg)}) do
      {:ok, next} -> {:ok, next}
      :error -> {:error, @closed}
    end
  end

  # Interleave socket reads and paced writes. Never consume unrelated caller
  # messages, including tool responses destined for the replay controller.
  defp frames(%{ref: ref, http: http} = conn, [], state) do
    at = now()
    due = if state.pcm, do: state.started + div(state.sent, 32), else: state.deadline

    cond do
      at >= state.deadline ->
        {:error, "Gemini Live replay timed out."}

      at >= due ->
        input(conn, state)

      true ->
        receive do
          {:realtime_initial_data, ^ref, _} = msg -> read(conn, msg, state)
          msg when Mint.HTTP.is_connection_message(http, msg) -> read(conn, msg, state)
        after
          due - at -> frames(conn, [], state)
        end
    end
  end

  defp frames(conn, [{:ping, ping} | rest], state) do
    case RealtimeConnection.send_frame(conn, {:pong, ping}) do
      {:ok, next} -> frames(next, rest, state)
      _ -> {:error, @closed}
    end
  end

  defp frames(conn, [{:pong, _} | rest], state), do: frames(conn, rest, state)

  defp frames(conn, [{type, data} | rest], state) when type in [:text, :binary] do
    case Jason.decode(data) do
      {:ok, msg} when is_map(msg) -> event(conn, rest, state, msg)
      _ -> {:error, "Invalid Gemini Live frame."}
    end
  end

  defp frames(_, _, _), do: {:error, @closed}

  defp read(conn, msg, state) do
    case RealtimeConnection.stream(conn, msg) do
      {:ok, next, events} -> frames(next, events, state)
      _ -> {:error, @closed}
    end
  end

  defp input(conn, %{pcm: ""} = state) do
    ending = if state.manual, do: %{activityEnd: %{}}, else: %{audioStreamEnd: true}

    with {:ok, next} <- write(conn, %{realtimeInput: ending}),
         do: frames(next, [], %{state | pcm: nil})
  end

  defp input(conn, state) do
    n = min(byte_size(state.pcm), @chunk_bytes)
    <<chunk::binary-size(n), rest::binary>> = state.pcm
    audio = %{data: Base.encode64(chunk), mimeType: "audio/pcm;rate=16000"}

    with {:ok, next} <- write(conn, %{realtimeInput: %{audio: audio}}),
         do: frames(next, [], %{state | pcm: rest, sent: state.sent + n})
  end

  defp event(_, _, _, %{"error" => _}), do: {:error, "Gemini Live rejected the replay turn."}

  defp event(conn, rest, state, msg) do
    at = GeminiLiveTimeline.clock()
    content = msg["serverContent"] || msg["server_content"] || %{}
    input = text(content["inputTranscription"] || content["input_transcription"])
    output = text(content["outputTranscription"] || content["output_transcription"])

    transcript =
      state.transcript
      |> VoiceTranscript.append("input", input)
      |> VoiceTranscript.append("output", output)

    timeline =
      state.timeline
      |> GeminiLiveTimeline.received_tools(msg, at)
      |> GeminiLiveTimeline.received(content, input, output, at)

    state = %{
      state
      | transcript: transcript,
        timeline: timeline,
        usage: msg["usageMetadata"] || msg["usage_metadata"] || state.usage,
        audio: GeminiAudio.received(state.audio, content),
        ttfb: state.ttfb || if(timeline.audio?, do: elem(at, 0) - state.started),
        status: if(content["interrupted"], do: "interrupted", else: state.status)
    }

    call = msg["toolCall"] || msg["tool_call"] || %{}
    calls = call["functionCalls"] || call["function_calls"]

    cond do
      is_list(calls) and calls != [] ->
        with {:ok, results} <- state.on_calls.(calls),
             reply = %{"toolResponse" => %{"functionResponses" => results}},
             {:ok, next} <- write(conn, reply) do
          frames(next, rest, %{
            state
            | pending_tool: state.split_tools,
              timeline: GeminiLiveTimeline.forwarded(timeline, reply)
          })
        end

      # A completed acknowledgement can precede background reasoning and
      # a later function call within the same interaction.
      (content["interactionStatus"] || content["interaction_status"]) == "IN_PROGRESS" ->
        frames(conn, rest, state)

      # Gemini 3.8 closes a function-only turn before generating the spoken answer.
      state.pending_tool && (content["turnComplete"] || content["turn_complete"]) &&
        !timeline.audio? && !transcript["output"] && state.status != "interrupted" ->
        frames(conn, rest, %{
          state
          | pending_tool: false,
            prior_usage: [state.usage | state.prior_usage],
            usage: %{}
        })

      content["turnComplete"] || content["turn_complete"] ->
        {events, flags} = GeminiLiveTimeline.finish(timeline, at)
        {transcript, more} = VoiceTranscript.finish(transcript)

        segments = Enum.reverse([state.usage | state.prior_usage]) |> normalize()

        {:ok,
         %{
           usage: Enum.reduce(segments, &sum_usage/2),
           usage_segments: segments,
           transcript: transcript,
           timeline: events,
           capture: GeminiAudio.finish(state.audio),
           latency_ms: elem(at, 0) - state.started,
           ttfb_ms: state.ttfb,
           status: state.status,
           truncation_flags: flags ++ more
         }}

      true ->
        frames(conn, rest, state)
    end
  end

  # Each completed tool turn has its own usage. Keep the original snapshots
  # as well as the totals so an incomplete breakdown remains visible.
  defp sum_usage(next, acc) do
    Map.merge(acc, next, fn
      _, a, b when is_integer(a) and is_integer(b) -> a + b
      _, a, b when is_list(a) and is_list(b) -> a ++ b
      _, _, b -> b
    end)
  end

  defp normalize(map) when is_map(map),
    do:
      Map.new(map, fn {k, v} ->
        {Regex.replace(~r/_([a-z])/, k, fn _, char -> String.upcase(char) end), normalize(v)}
      end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(v), do: v
  defp text(%{"text" => text}), do: text
  defp text(_), do: nil
  defp now, do: System.monotonic_time(:millisecond)
end
