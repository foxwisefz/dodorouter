defmodule DodoRouter.Proxy.LiveBridge do
  @moduledoc """
  One Gemini Live client's ordered interaction with one OpenAI Realtime session.
  Each transition returns writes for OpenAI followed by messages for the client.
  A Gemini turn can include several OpenAI responses separated by tool outputs.
  """
  alias DodoRouter.Proxy.{LiveResampler, SessionProtocol}

  defstruct manual: false,
            interrupt: true,
            buffered: false,
            active: nil,
            cancelled: false,
            queued: false,
            transcript: false,
            resampler: nil,
            offset: 0,
            transcribing: [],
            speak: false,
            calls: [],
            usage: %{}

  def new(session) do
    vad = get_in(session, ["audio", "input", "turn_detection"])
    %__MODULE__{manual: is_nil(vad), interrupt: vad["interrupt_response"] != false}
  end

  defp ok(s, writes \\ [], frames \\ []), do: {:ok, s, writes, frames}
  defp content(fields), do: %{"serverContent" => fields}
  defp command(type), do: %{"type" => type}

  def client(s, msg) do
    case Map.to_list(msg) do
      [{key, value}] when key in ["realtimeInput", "realtime_input"] and is_map(value) ->
        realtime(s, value)

      [{key, value}] when key in ["clientContent", "client_content"] and is_map(value) ->
        history(s, value)

      [{key, value}] when key in ["toolResponse", "tool_response"] and is_map(value) ->
        results(s, value["functionResponses"] || value["function_responses"])

      _ ->
        :error
    end
  end

  defp realtime(s, input) do
    cond do
      is_binary(input["text"]) ->
        request(s, [message("user", [input["text"]])])

      is_map(input["activityStart"] || input["activity_start"]) ->
        barge(s)

      is_map(input["activityEnd"] || input["activity_end"]) or
        input["audioStreamEnd"] == true or input["audio_stream_end"] == true ->
        if s.manual and s.buffered do
          tail = LiveResampler.flush(s.resampler)
          writes = if tail == "", do: [], else: [append_audio(tail)]

          request(
            %{s | buffered: false, resampler: nil},
            writes ++ [command("input_audio_buffer.commit")]
          )
        else
          ok(s)
        end

      true ->
        chunks = input["mediaChunks"] || input["media_chunks"] || [input["audio"]]

        if is_list(chunks) and chunks != [], do: audio(s, chunks, []), else: :error
    end
  end

  defp append_audio(bytes),
    do: %{"type" => "input_audio_buffer.append", "audio" => Base.encode64(bytes)}

  defp audio(s, [], writes), do: ok(%{s | buffered: true}, Enum.reverse(writes))

  defp audio(s, [%{"data" => data} = blob | rest], writes) when is_binary(data) do
    with {:ok, pcm} when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 <-
           Base.decode64(data, padding: false) do
      case blob["mimeType"] || blob["mime_type"] do
        mime when mime in ["audio/pcm;rate=16000", "audio/pcm", nil] ->
          {phase, bytes} = LiveResampler.push(s.resampler, pcm)
          audio(%{s | resampler: phase}, rest, [append_audio(bytes) | writes])

        "audio/pcm;rate=24000" ->
          audio(%{s | resampler: nil}, rest, [
            append_audio(LiveResampler.flush(s.resampler) <> pcm) | writes
          ])

        _ ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp audio(_, _, _), do: :error

  defp history(s, input) do
    turns = Map.get(input, "turns", [])
    complete = Map.get(input, "turnComplete", Map.get(input, "turn_complete", true))

    with true <- is_list(turns) and is_boolean(complete),
         writes = Enum.map(turns, &turn/1),
         false <- :error in writes do
      if complete, do: request(s, writes), else: ok(s, writes)
    else
      _ -> :error
    end
  end

  defp turn(%{"parts" => [_ | _] = parts} = turn) when is_list(parts) do
    role = Map.get(turn, "role", "user")
    texts = for %{"text" => text} <- parts, is_binary(text), do: text

    if role in ["user", "model"] and length(texts) == length(parts),
      do: message(role, texts),
      else: :error
  end

  defp turn(_), do: :error

  defp message(role, texts) do
    {role, type} =
      if role == "model", do: {"assistant", "output_text"}, else: {"user", "input_text"}

    content = Enum.map(texts, &%{"type" => type, "text" => &1})

    %{
      "type" => "conversation.item.create",
      "item" => %{"type" => "message", "role" => role, "content" => content}
    }
  end

  defp request(s, writes) do
    {:ok, s, cancel, frames} = barge(s)

    if s.active || s.calls != [] do
      ok(%{s | queued: true}, cancel ++ writes, frames)
    else
      ok(%{s | active: :pending}, cancel ++ writes ++ [command("response.create")], frames)
    end
  end

  defp results(s, [_ | _] = results) when is_list(results) do
    # A cancelled tool can still complete on the application server.
    valid =
      for %{"id" => id, "response" => result} = item <- results,
          is_map(result) and id in s.calls,
          item["willContinue"] != true and item["will_continue"] != true,
          do: item

    ids = Enum.map(valid, & &1["id"])
    remaining = s.calls -- ids

    cond do
      !Enum.all?(
        results,
        &match?(%{"id" => id, "response" => result} when is_binary(id) and is_map(result), &1)
      ) ->
        :error

      ids == [] ->
        ok(s)

      Enum.uniq(ids) != ids ->
        :error

      true ->
        {items, _} = Enum.split(SessionProtocol.replies("openai", valid), -1)
        speak = s.speak or Enum.any?(valid, &(&1["scheduling"] != "SILENT"))
        s = %{s | calls: remaining, speak: speak}

        cond do
          remaining != [] ->
            ok(s, items)

          !speak and !s.queued ->
            {:ok, next, [], frames} = complete(s, false, [])
            ok(next, items, frames)

          s.active ->
            ok(%{s | queued: true}, items)

          true ->
            # ANY applies to the initial response. Let the continuation answer.
            create = %{"type" => "response.create", "response" => %{"tool_choice" => "auto"}}
            ok(%{s | active: :pending, queued: false, speak: false}, items ++ [create])
        end
    end
  end

  defp results(_, _), do: :error

  defp barge(%{interrupt: false} = s), do: ok(s)
  defp barge(%{cancelled: true} = s), do: ok(s)

  defp barge(%{calls: [_ | _]} = s) do
    cancel = %{"toolCallCancellation" => %{"ids" => s.calls}}
    complete(s, true, [cancel])
  end

  defp barge(%{active: nil} = s), do: ok(s)
  defp barge(s), do: interrupt(s, [command("response.cancel")])

  defp interrupt(s, writes) do
    ok(%{s | cancelled: true}, writes, [content(%{"interrupted" => true})])
  end

  def server(s, %{"type" => "input_audio_buffer.speech_started"} = event) do
    # The application can be playing external narration even when GPT is silent.
    {:ok, s, writes, frames} =
      if s.interrupt && s.active && !s.cancelled, do: interrupt(s, []), else: barge(s)

    activity(s, "ACTIVITY_START", event["audio_start_ms"], writes, frames)
  end

  def server(s, %{"type" => "input_audio_buffer.speech_stopped"} = event) do
    activity(s, "ACTIVITY_END", event["audio_end_ms"], [], [])
  end

  def server(s, %{
        "type" => "conversation.item.input_audio_transcription.delta",
        "item_id" => id,
        "delta" => text
      })
      when is_binary(id) and is_binary(text) and text != "" do
    ids = [id | Enum.take(List.delete(s.transcribing, id), 63)]
    ok(%{s | transcribing: ids}, [], [content(%{"inputTranscription" => %{"text" => text}})])
  end

  def server(
        s,
        %{"type" => "conversation.item.input_audio_transcription.completed", "transcript" => text} =
          event
      )
      when is_binary(text) do
    id = event["item_id"]

    if id in s.transcribing do
      ok(%{s | transcribing: List.delete(s.transcribing, id)})
    else
      ok(s, [], [content(%{"inputTranscription" => %{"text" => text}})])
    end
  end

  def server(s, %{"type" => "response.created", "response" => %{"id" => id}}) do
    ok(%{s | active: id, transcript: false})
  end

  def server(%{active: active} = s, %{"response_id" => id})
      when active != :pending and active != id, do: ok(s)

  def server(s, %{"type" => "response.done", "response" => response} = event)
      when is_map(response) do
    cond do
      is_binary(s.active) and is_binary(response["id"]) and s.active != response["id"] ->
        ok(s)

      response["status"] == "incomplete" ->
        done(s, response, [])

      true ->
        case SessionProtocol.events("openai", event) do
          [{:usage, _}, :done] -> done(s, response, [])
          [{:usage, _}, :done, {:calls, calls}] -> done(s, response, calls)
          _ -> :error
        end
    end
  end

  def server(s, %{"type" => "error", "error" => %{"code" => "response_cancel_not_active"}}),
    do: ok(s)

  def server(_, %{"type" => "error"}), do: :error
  def server(%{cancelled: true} = s, _), do: ok(s)

  def server(s, %{"type" => "response.output_audio.delta", "delta" => data})
      when is_binary(data) do
    blob = %{"mimeType" => "audio/pcm;rate=24000", "data" => data}
    ok(s, [], [content(%{"modelTurn" => %{"parts" => [%{"inlineData" => blob}]}})])
  end

  def server(s, %{"type" => "response.output_audio_transcript.delta", "delta" => text})
      when is_binary(text) and text != "", do: transcript(s, text)

  def server(%{transcript: false} = s, %{
        "type" => "response.output_audio_transcript.done",
        "transcript" => text
      })
      when is_binary(text), do: transcript(s, text)

  def server(s, %{"type" => "response.output_text.delta", "delta" => text})
      when is_binary(text) do
    ok(s, [], [content(%{"modelTurn" => %{"parts" => [%{"text" => text}]}})])
  end

  def server(s, _), do: ok(s)

  defp activity(s, type, ms, writes, frames) when is_integer(ms) and ms >= 0 do
    offset = max(s.offset, ms)
    seconds = Integer.to_string(div(offset, 1000))
    millis = String.pad_leading(Integer.to_string(rem(offset, 1000)), 3, "0")

    event = %{
      "voiceActivity" => %{"type" => type, "audioOffset" => seconds <> "." <> millis <> "s"}
    }

    ok(%{s | offset: offset}, writes, [event | frames])
  end

  defp activity(s, _, _, writes, frames), do: ok(s, writes, frames)

  defp transcript(s, text),
    do: ok(%{s | transcript: true}, [], [content(%{"outputTranscription" => %{"text" => text}})])

  defp done(s, response, calls) do
    usage = sum(s.usage, response["usage"] || %{})
    s = %{s | active: nil, usage: usage}

    cond do
      s.cancelled ->
        complete(s, false, [])

      response["status"] == "cancelled" ->
        complete(s, true, [])

      calls == [] ->
        complete(s, false, [])

      true ->
        ids = Enum.map(calls, & &1["id"])
        ok(%{s | calls: ids}, [], [%{"toolCall" => %{"functionCalls" => calls}}])
    end
  end

  defp sum(a, b) do
    Map.merge(a, b, fn
      _, x, y when is_integer(x) and is_integer(y) -> x + y
      _, x, y when is_map(x) and is_map(y) -> sum(x, y)
      _, _, y -> y
    end)
  end

  defp complete(s, interrupted, frames) do
    fields =
      if interrupted,
        do: %{"turnComplete" => true, "interrupted" => true},
        else: %{"turnComplete" => true, "generationComplete" => !s.cancelled}

    counts =
      %{
        "promptTokenCount" => s.usage["input_tokens"],
        "responseTokenCount" => s.usage["output_tokens"],
        "totalTokenCount" => s.usage["total_tokens"],
        "cachedContentTokenCount" => get_in(s.usage, ["input_token_details", "cached_tokens"])
      }
      |> Map.filter(fn {_, count} -> is_integer(count) end)

    frame = Map.merge(content(fields), %{"usageMetadata" => counts, "_openai_usage" => s.usage})
    writes = if s.queued, do: [command("response.create")], else: []

    next = %__MODULE__{
      resampler: s.resampler,
      offset: s.offset,
      transcribing: s.transcribing,
      manual: s.manual,
      interrupt: s.interrupt,
      buffered: s.buffered,
      active: if(s.queued, do: :pending)
    }

    ok(next, writes, frames ++ [frame])
  end
end
