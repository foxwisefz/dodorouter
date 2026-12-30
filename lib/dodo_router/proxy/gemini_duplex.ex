defmodule DodoRouter.Proxy.GeminiDuplex do
  @moduledoc "Translate the Live audio contract to Google's full-duplex Live Interactions socket."
  alias DodoRouter.Proxy.VoiceGap

  defstruct allowed: [],
            pending: %{},
            speakers: %{},
            timer: nil,
            usage: nil,
            closed: false,
            end_result: nil

  defp tools(%{"tool_choice" => "none"}), do: []
  defp tools(session), do: session["tools"]

  def new(session), do: %__MODULE__{allowed: Enum.map(tools(session), & &1["name"])}

  def setup(session) do
    %{
      "event_type" => "interaction.create",
      "model" => "gemini-live-duplex-1",
      "store" => false,
      "system_instruction" => session["instructions"] || "",
      "generation_config" => %{"audio_config" => %{"input_stream" => "audio/pcm;rate=16000"}},
      "tools" => Enum.map(tools(session), &Map.take(&1, ~w(type name description parameters)))
    }
  end

  defp ok(s, writes \\ [], messages \\ []), do: {:ok, s, writes, messages}

  def client(s, msg) when is_map(msg) and map_size(msg) == 1 do
    input = msg["realtimeInput"] || msg["realtime_input"]
    tool = msg["toolResponse"] || msg["tool_response"]

    cond do
      is_map(input) and map_size(input) == 1 ->
        case input["audio"] || input["mediaChunks"] || input["media_chunks"] do
          [chunk] -> audio(s, chunk)
          chunk -> audio(s, chunk)
        end

      is_map(tool) ->
        results(s, tool["functionResponses"] || tool["function_responses"])

      true ->
        :error
    end
  end

  def client(_, _), do: :error

  defp audio(s, %{"data" => data} = chunk) when is_binary(data) do
    with "audio/pcm;rate=16000" <- chunk["mimeType"] || chunk["mime_type"],
         {:ok, pcm} when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 <- Base.decode64(data) do
      ok(s, [%{"event_type" => "input.audio.append", "data" => data}])
    else
      _ -> :error
    end
  end

  defp audio(_, _), do: :error

  defp results(s, items) when is_list(items) and items != [] do
    Enum.reduce_while(items, {s, []}, fn
      %{"id" => id, "response" => result} = item, {s, writes} when is_map(result) ->
        case Map.pop(s.pending, id) do
          {nil, _} ->
            {:halt, :error}

          {name, left} ->
            if item["name"] in [nil, name] do
              write = %{
                "event_type" => "function_result",
                "name" => name,
                "call_id" => id,
                "result" => result,
                "is_error" => Map.has_key?(result, "error")
              }

              {:cont, {%{s | pending: left}, [write | writes]}}
            else
              {:halt, :error}
            end
        end

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      :error -> :error
      {next, writes} -> ok(next, Enum.reverse(writes))
    end
  end

  defp results(_, _), do: :error

  def server(s, %{"event_type" => "function_call", "call_id" => id, "name" => name} = event)
      when is_binary(id) do
    args = event["arguments"] || %{}

    if name in s.allowed and is_map(args) and not Map.has_key?(s.pending, id) and
         map_size(s.pending) < 128 do
      call = %{"id" => id, "name" => name, "args" => args}

      ok(%{s | pending: Map.put(s.pending, id, name)}, [], [
        %{"toolCall" => %{"functionCalls" => [call]}}
      ])
    else
      :error
    end
  end

  def server(s, %{
        "event_type" => "output.transcript.start",
        "transcript_id" => id,
        "source" => source
      })
      when source in ["user", "model"] and map_size(s.speakers) < 64 do
    ok(%{s | speakers: Map.put(s.speakers, id, source)})
  end

  def server(s, %{"event_type" => "output.transcript.stop", "transcript_id" => id}) do
    ok(%{s | speakers: Map.delete(s.speakers, id)})
  end

  def server(s, %{"event_type" => "output.transcript.delta", "transcription_type" => "interim"}),
    do: ok(s)

  def server(s, %{"event_type" => "output.transcript.delta", "text" => text} = event)
      when is_binary(text) do
    case s.speakers[event["transcript_id"]] || event["source"] do
      "user" ->
        content(s, %{"inputTranscription" => %{"text" => text}})

      "model" ->
        content(VoiceGap.arm(s, :duplex_gap), %{"outputTranscription" => %{"text" => text}})

      _ ->
        ok(s)
    end
  end

  def server(s, %{"event_type" => "output.audio.append", "data" => data}) when is_binary(data) do
    VoiceGap.audio(s, data, :duplex_gap)
  end

  def server(s, %{"event_type" => "interaction.requires_reconnection"}),
    do: ok(s, [], [%{"goAway" => %{"timeLeft" => "0s"}}])

  def server(s, %{"event_type" => type} = event)
      when type in ["interaction.status_update", "interaction.completed", "interaction.cancelled"] do
    usage =
      if is_map(event["usage"]), do: Map.merge(s.usage || %{}, event["usage"]), else: s.usage

    state = %{s | usage: usage}

    if type == "interaction.status_update" do
      ok(state)
    else
      outcome = if type == "interaction.cancelled", do: "cancelled", else: "completed"
      final = is_map(event["usage"]) && event["usage"]["total_audio_seconds"]

      result = %{
        "outcome" => outcome,
        "usage" => if(is_number(final) and final >= 0, do: "final", else: usage_status(state))
      }

      ok(Map.put(%{state | closed: true}, :end_result, result))
    end
  end

  def server(_, %{"event_type" => "error"}), do: :error
  def server(s, _), do: ok(s)

  defp content(s, fields), do: ok(s, [], [%{"serverContent" => fields}])

  def usage_status(%{usage: %{"total_audio_seconds" => n}}) when is_number(n) and n >= 0,
    do: "provisional"

  def usage_status(_), do: "unavailable"

  def boundary(s, reason) do
    usage = %{"boundary" => reason, "cumulativeUsage" => s.usage}
    {%{s | timer: nil}, %{"serverContent" => %{"turnComplete" => true}, "usageMetadata" => usage}}
  end
end
