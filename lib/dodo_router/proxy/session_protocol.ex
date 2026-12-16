defmodule DodoRouter.Proxy.SessionProtocol do
  @moduledoc "Wire messages and ordered events for one continuous, provider-owned conversation."
  alias DodoRouter.Proxy.{OpenAIReplay, GeminiReplay}

  def setup("openai", session) do
    put_in(session, ["audio", "input", "turn_detection"], %{
      "type" => "server_vad",
      "create_response" => true,
      "interrupt_response" => true
    })
  end

  def setup("google", setup) do
    config = setup["realtimeInputConfig"] || %{}
    vad = config["automaticActivityDetection"] || %{}

    setup
    |> Map.drop(
      ~w(historyConfig history_config sessionResumption session_resumption realtime_input_config)
    )
    |> Map.put(
      "realtimeInputConfig",
      config
      |> Map.put("activityHandling", "START_OF_ACTIVITY_INTERRUPTS")
      |> Map.put("automaticActivityDetection", Map.put(vad, "disabled", false))
    )
  end

  def audio("openai", pcm, rest) do
    data = OpenAIReplay.resample(pcm, rest, <<>>) |> Base.encode64()
    %{"type" => "input_audio_buffer.append", "audio" => data}
  end

  def audio("google", pcm, _) do
    %{
      "realtimeInput" => %{
        "audio" => %{"data" => Base.encode64(pcm), "mimeType" => "audio/pcm;rate=16000"}
      }
    }
  end

  def finish("openai"), do: []
  def finish("google"), do: [%{"realtimeInput" => %{"audioStreamEnd" => true}}]

  def replies("google", results), do: [%{"toolResponse" => %{"functionResponses" => results}}]

  def replies("openai", results) do
    items =
      for result <- results do
        item = %{
          "type" => "function_call_output",
          "call_id" => result["id"],
          "output" => Jason.encode!(result["response"])
        }

        %{"type" => "conversation.item.create", "item" => item}
      end

    items ++ [%{"type" => "response.create"}]
  end

  def events(_, %{"error" => _}), do: [{:error, "The provider rejected the voice replay."}]
  def events("openai", %{"type" => "error"}), do: [{:error, "OpenAI rejected the voice replay."}]
  def events("openai", %{"type" => "session.updated"}), do: [:ready]
  def events("openai", %{"type" => "input_audio_buffer.speech_started"}), do: [:interrupted]
  def events("openai", %{"type" => "response.created"}), do: [:responding]

  def events("openai", %{"type" => "response.output_audio.delta", "delta" => data}),
    do: [decode(data)]

  def events("openai", %{"type" => "response.output_audio_transcript.done", "transcript" => text}),
      do: transcript("output", text)

  def events("openai", %{
        "type" => "conversation.item.input_audio_transcription.completed",
        "transcript" => text
      }),
      do: transcript("input", text)

  # Ignore partial function arguments on cancelled responses. Only response.done
  # contains the complete set of calls that share one continuation.
  def events("openai", %{
        "type" => "response.done",
        "response" => %{"status" => status} = response
      })
      when status in ["completed", "cancelled"] do
    calls =
      for %{"type" => "function_call"} = item <- response["output"] || [],
          status == "completed",
          do: OpenAIReplay.call(item)

    case calls(calls) do
      [{:error, _}] = error -> error
      batch -> [{:usage, response["usage"] || %{}}, :done] ++ batch
    end
  end

  def events("openai", %{"type" => "response.done"}),
    do: [{:error, "OpenAI did not complete the response."}]

  def events("openai", _), do: []

  def events("google", msg) do
    content = msg["serverContent"] || msg["server_content"] || %{}
    model = content["modelTurn"] || content["model_turn"] || %{}
    call = msg["toolCall"] || msg["tool_call"] || %{}
    cancel = msg["toolCallCancellation"] || msg["tool_call_cancellation"] || %{}
    usage = msg["usageMetadata"] || msg["usage_metadata"]
    input = content["inputTranscription"] || content["input_transcription"]
    output = content["outputTranscription"] || content["output_transcription"]
    status = content["interactionStatus"] || content["interaction_status"]
    ended = content["turnComplete"] || content["turn_complete"]
    done = status == "IDLE" or (status != "IN_PROGRESS" and ended == true)

    audio =
      for part <- model["parts"] || [],
          blob = part["inlineData"] || part["inline_data"],
          is_map(blob) do
        case blob["mimeType"] || blob["mime_type"] do
          "audio/pcm;rate=24000" -> decode(blob["data"])
          _ -> {:error, "Expected 24 kHz PCM audio from Gemini Live."}
        end
      end

    List.flatten([
      if(content["interrupted"], do: [:interrupted], else: []),
      if(status == "IN_PROGRESS", do: [:responding], else: []),
      if(is_list(cancel["ids"]), do: [{:cancel, cancel["ids"]}], else: []),
      transcript("input", input["text"]),
      transcript("output", output["text"]),
      audio,
      if(is_map(usage), do: [{:usage, GeminiReplay.normalize_usage(usage)}], else: []),
      if(done, do: [:done], else: []),
      calls(call["functionCalls"] || call["function_calls"] || [])
    ])
  end

  defp transcript(side, text) when is_binary(text) and text != "", do: [{:transcript, side, text}]
  defp transcript(_, _), do: []

  defp decode(data) do
    with true <- is_binary(data),
         {:ok, pcm} when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 <-
           Base.decode64(data, padding: false) do
      {:audio, pcm}
    else
      _ -> {:error, "Invalid voice replay audio."}
    end
  end

  defp calls([]), do: []

  defp calls(batch) do
    valid =
      for %{"name" => name, "id" => id} = call <- List.wrap(batch),
          is_binary(name) and name != "" and is_binary(id) and id != "",
          args = Map.get(call, "args", %{}),
          is_map(args),
          do: %{"name" => name, "id" => id, "args" => args}

    if is_list(batch) and length(Enum.uniq_by(valid, & &1["id"])) == length(batch),
      do: [{:calls, valid}],
      else: [{:error, "Invalid voice replay tool calls."}]
  end
end
