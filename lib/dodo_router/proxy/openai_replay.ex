defmodule DodoRouter.Proxy.OpenAIReplay do
  @moduledoc "Replay a single microphone question over a fresh OpenAI Realtime connection."
  alias DodoRouter.Proxy.{GeminiAudio, GeminiLiveTimeline, RealtimeConnection, VoiceTranscript}
  require Mint.HTTP

  @endpoint "wss://api.openai.com/v1/realtime"
  @closed "OpenAI Realtime disconnected before completing the turn."
  @max_rounds 16

  def run(key, model, setup, history, pcm, on_calls)
      when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 do
    endpoint = Application.get_env(:dodo_router, :openai_realtime_url, @endpoint)
    url = endpoint <> "?" <> URI.encode_query(%{"model" => model})

    case RealtimeConnection.connect(url, [{"authorization", "Bearer " <> key}]) do
      {:ok, conn} ->
        try do
          with {:ok, conn} <- write(conn, %{type: "session.update", session: setup}) do
            frames(conn, [], %{
              deadline: now() + 10_000,
              started: nil,
              history: history,
              pcm: pcm,
              sent: 0,
              on_calls: on_calls,
              usage: [],
              transcript: %{},
              audio: GeminiAudio.new("output"),
              timeline: %GeminiLiveTimeline{},
              ttfb: nil,
              latency: nil,
              transcribing: is_map(get_in(setup, ["audio", "input", "transcription"]))
            })
          end
        after
          RealtimeConnection.close(conn)
        end

      _ ->
        {:error, "Could not connect to OpenAI Realtime."}
    end
  end

  def run(_, _, _, _, _, _), do: {:error, "Expected signed 16-bit microphone audio."}

  defp write(conn, event) do
    case RealtimeConnection.send_frame(conn, {:text, Jason.encode!(event)}) do
      {:ok, next} -> {:ok, next}
      _ -> {:error, @closed}
    end
  end

  defp items(conn, items) do
    Enum.reduce_while(items, {:ok, conn}, fn item, {:ok, c} ->
      case write(c, %{type: "conversation.item.create", item: item}) do
        {:ok, _} = ok -> {:cont, ok}
        error -> {:halt, error}
      end
    end)
  end

  defp frames(%{ref: ref, http: http} = conn, [], s) do
    at = now()
    due = if s.started && s.pcm, do: s.started + div(s.sent, 32), else: s.deadline

    cond do
      at >= s.deadline && s.latency ->
        finish(s)

      at >= s.deadline ->
        {:error, "OpenAI Realtime replay timed out."}

      at >= due ->
        input(conn, s)

      true ->
        receive do
          {:realtime_initial_data, ^ref, _} = msg -> read(conn, msg, s)
          msg when Mint.HTTP.is_connection_message(http, msg) -> read(conn, msg, s)
        after
          min(due, s.deadline) - at -> frames(conn, [], s)
        end
    end
  end

  defp frames(conn, [{:ping, data} | rest], s) do
    case RealtimeConnection.send_frame(conn, {:pong, data}) do
      {:ok, next} -> frames(next, rest, s)
      _ -> {:error, @closed}
    end
  end

  defp frames(conn, [{:pong, _} | rest], s), do: frames(conn, rest, s)

  defp frames(conn, [{op, data} | rest], s) when op in [:text, :binary] do
    case Jason.decode(data, strings: :copy) do
      {:ok, %{"type" => type} = event} -> event(type, event, conn, rest, s)
      _ -> {:error, "Invalid OpenAI Realtime event."}
    end
  end

  defp frames(_, _, _), do: {:error, @closed}

  defp read(conn, msg, s) do
    case RealtimeConnection.stream(conn, msg) do
      {:ok, next, events} -> frames(next, events, s)
      _ -> {:error, @closed}
    end
  end

  defp input(conn, %{pcm: ""} = s) do
    with {:ok, conn} <- write(conn, %{type: "input_audio_buffer.commit"}),
         {:ok, conn} <- write(conn, %{type: "response.create"}) do
      frames(conn, [], %{s | pcm: nil})
    end
  end

  defp input(conn, s) do
    # 40 ms at 16 kHz. Look ahead one sample so interpolation spans chunk boundaries.
    n = min(byte_size(s.pcm), 1280)
    <<chunk::binary-size(n), rest::binary>> = s.pcm
    audio = resample(chunk, rest, <<>>) |> Base.encode64()

    with {:ok, conn} <- write(conn, %{type: "input_audio_buffer.append", audio: audio}) do
      frames(conn, [], %{s | pcm: rest, sent: s.sent + n})
    end
  end

  # Linear PCM16 16 -> 24 kHz. Output samples fall at 0, 2/3 and 4/3
  # in each pair of input samples. Hold the final value at the boundary.
  defp resample(<<a::little-signed-16, b::little-signed-16, tail::binary>>, rest, acc) do
    c =
      case if(tail == "", do: rest, else: tail) do
        <<c::little-signed-16, _::binary>> -> c
        "" -> b
      end

    resample(
      tail,
      rest,
      <<acc::binary, a::little-signed-16, div(a + 2 * b, 3)::little-signed-16,
        div(2 * b + c, 3)::little-signed-16>>
    )
  end

  defp resample(<<x::binary-size(2)>>, _, acc), do: <<acc::binary, x::binary, x::binary>>
  defp resample("", _, acc), do: acc

  defp event("session.updated", _, conn, rest, %{started: nil} = s) do
    with {:ok, conn} <- items(conn, s.history) do
      start = now()
      frames(conn, rest, %{s | started: start, deadline: start + 90_000, history: []})
    end
  end

  defp event("error", _, _, _, _),
    do: {:error, "OpenAI Realtime rejected the replay. Check model and session settings."}

  defp event("response.output_audio.delta", %{"delta" => data}, conn, rest, s) do
    content = %{
      "modelTurn" => %{
        "parts" => [%{"inlineData" => %{"data" => data, "mimeType" => "audio/pcm;rate=24000"}}]
      }
    }

    at = GeminiLiveTimeline.clock()
    timeline = GeminiLiveTimeline.received(s.timeline, content, nil, nil, at)

    frames(conn, rest, %{
      s
      | timeline: timeline,
        audio: GeminiAudio.received(s.audio, content),
        ttfb: s.ttfb || elem(at, 0) - s.started
    })
  end

  defp event("response.output_audio_transcript.done", %{"transcript" => text}, conn, rest, s)
       when is_binary(text) do
    output = if s.transcript["output"], do: " " <> text, else: text
    frames(conn, rest, transcribe(s, nil, output))
  end

  defp event(
         "conversation.item.input_audio_transcription.completed",
         %{"transcript" => text},
         conn,
         rest,
         s
       ) do
    s = transcribe(s, text, nil)
    if s.latency, do: finish(s), else: frames(conn, rest, %{s | transcribing: false})
  end

  defp event("conversation.item.input_audio_transcription.failed", _, conn, rest, s) do
    if s.latency, do: finish(s), else: frames(conn, rest, %{s | transcribing: false})
  end

  defp event(
         "response.done",
         %{"response" => %{"status" => "completed"} = response},
         conn,
         rest,
         s
       ) do
    s = %{s | usage: [response["usage"] || %{} | s.usage]}
    calls = for %{"type" => "function_call"} = item <- response["output"] || [], do: call(item)

    cond do
      calls == [] ->
        s = %{s | latency: now() - s.started}
        # Input ASR is independent of generation and can arrive after response.done.
        if s.transcribing,
          do: frames(conn, rest, %{s | deadline: min(s.deadline, now() + 2000)}),
          else: finish(s)

      :invalid in calls ->
        {:error, "OpenAI Realtime returned invalid tool arguments."}

      length(s.usage) >= @max_rounds ->
        {:error, "OpenAI Realtime exceeded the tool round limit."}

      true ->
        tools(conn, rest, s, calls)
    end
  end

  defp event("response.done", _, _, _, _),
    do: {:error, "OpenAI Realtime did not complete the response."}

  defp event(_, _, conn, rest, s), do: frames(conn, rest, s)

  defp transcribe(s, input, output) do
    timeline =
      GeminiLiveTimeline.received(s.timeline, %{}, input, output, GeminiLiveTimeline.clock())

    transcript =
      s.transcript
      |> VoiceTranscript.append("input", input)
      |> VoiceTranscript.append("output", output)

    %{s | timeline: timeline, transcript: transcript}
  end

  defp call(%{"name" => name, "call_id" => id, "arguments" => json})
       when is_binary(name) and is_binary(id) and is_binary(json) do
    case Jason.decode(json) do
      {:ok, args} when is_map(args) -> %{"id" => id, "name" => name, "args" => args}
      _ -> :invalid
    end
  end

  defp call(_), do: :invalid

  defp tools(conn, rest, s, calls) do
    timeline =
      GeminiLiveTimeline.received_tools(
        s.timeline,
        %{"toolCall" => %{"functionCalls" => calls}},
        GeminiLiveTimeline.clock()
      )

    with {:ok, responses} <- s.on_calls.(calls),
         outputs =
           Enum.map(responses, fn r ->
             %{
               type: "function_call_output",
               call_id: r["id"],
               output: Jason.encode!(r["response"])
             }
           end),
         {:ok, conn} <- items(conn, outputs),
         {:ok, conn} <- write(conn, %{type: "response.create"}) do
      timeline =
        GeminiLiveTimeline.forwarded(timeline, %{
          "toolResponse" => %{"functionResponses" => responses}
        })

      frames(conn, rest, %{s | timeline: timeline})
    end
  end

  defp finish(s) do
    {events, flags} = GeminiLiveTimeline.finish(s.timeline, GeminiLiveTimeline.clock())
    {transcript, more} = VoiceTranscript.finish(s.transcript)
    segments = Enum.reverse(s.usage)

    {:ok,
     %{
       usage: Enum.reduce(segments, &sum_usage/2),
       usage_segments: segments,
       timeline: events,
       transcript: transcript,
       capture: GeminiAudio.finish(s.audio),
       latency_ms: s.latency,
       ttfb_ms: s.ttfb,
       status: "completed",
       truncation_flags: flags ++ more
     }}
  end

  defp sum_usage(next, acc) do
    Map.merge(acc, next, fn
      _, a, b when is_integer(a) and is_integer(b) -> a + b
      _, a, b when is_map(a) and is_map(b) -> sum_usage(b, a)
      _, _, b -> b
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
