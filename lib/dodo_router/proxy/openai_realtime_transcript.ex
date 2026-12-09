defmodule DodoRouter.Proxy.OpenAIRealtimeTranscript do
  @moduledoc false
  alias DodoRouter.Proxy.VoiceTranscript

  # A session can last for many turns. Keep a rolling window of item links,
  # bounded transcript parts and log IDs for input ASR that completes late.
  @window 64
  @item_events ~w(conversation.item.added conversation.item.created conversation.item.done)
  @output_done ~w(response.output_audio_transcript.done response.audio_transcript.done)
  @output_delta ~w(response.output_audio_transcript.delta response.audio_transcript.delta)
  @input_done "conversation.item.input_audio_transcription.completed"
  @observed @item_events ++ @output_done ++ @output_delta ++ [@input_done, "response.done", "\\"]

  defguardp valid_id(id) when is_binary(id) and byte_size(id) in 1..1024

  def observe(state, data) do
    # Audio deltas are the high-volume path. An escaped key or event name still
    # takes the full parser path. Copy decoded strings so no retained ID pins
    # its frame's media payload in memory.
    with true <- String.contains?(data, @observed),
         {:ok, event} <- Jason.decode(data, strings: :copy) do
      process(state, event)
    else
      _ -> {state, []}
    end
  end

  defp process(state, %{
         "type" => type,
         "item" => %{"role" => "user", "id" => id, "content" => parts}
       })
       when type in @item_events and valid_id(id) and is_list(parts) do
    case audio_parts(parts, "input_audio", "input") do
      [] -> {state, []}
      captures -> update_input(state, id, captures)
    end
  end

  defp process(state, %{"type" => type, "item" => %{"id" => id}, "previous_item_id" => previous})
       when type in @item_events and valid_id(id) and valid_id(previous) do
    {put(state, {:previous, id}, previous), []}
  end

  defp process(state, %{
         "type" => @input_done,
         "item_id" => id,
         "content_index" => index,
         "transcript" => text
       })
       when valid_id(id) and is_integer(index) and index >= 0 and is_binary(text) and text != "" do
    update_input(state, id, [{index, VoiceTranscript.append(%{}, "input", text)}])
  end

  defp process(
         state,
         %{
           "type" => type,
           "response_id" => id,
           "output_index" => output,
           "content_index" => part
         } = event
       )
       when (type in @output_done or type in @output_delta) and valid_id(id) and
              is_integer(output) and output >= 0 and is_integer(part) and part >= 0 do
    key = {"output", id, {output, part}}
    # The terminal transcript replaces earlier deltas for the same audio part.
    {buffer, text} =
      if type in @output_done,
        do: {%{}, event["transcript"]},
        else: {get(state, key, %{}), event["delta"]}

    if is_binary(text) and (text != "" or type in @output_done),
      do: {put(state, key, VoiceTranscript.append(buffer, "output", text)), []},
      else: {state, []}
  end

  defp process(state, %{"type" => "response.done", "response" => response})
       when is_map(response) do
    if get(state, {:response, response["id"]}),
      do: {state, []},
      else: finish_response(state, response)
  end

  defp process(state, _event), do: {state, []}

  defp finish_response(state, response) do
    id = response["id"]
    output = if is_list(response["output"]), do: response["output"], else: []

    # conversation.item.added identifies the item immediately preceding the
    # first output of this response. Out-of-band responses have no such link.
    input_id =
      case {response, output} do
        {%{"conversation_id" => nil}, _} -> nil
        {_, [%{"id" => first} | _]} -> get(state, {:previous, first})
        _ -> nil
      end

    finals =
      for {%{"type" => "message", "role" => "assistant", "content" => parts}, i} <-
            Enum.with_index(output),
          is_list(parts),
          {j, capture} <- audio_parts(parts, ["audio", "output_audio"], "output"),
          do: {{i, j}, capture}

    {input, input_flags} = assemble(state, "input", input_id)
    {reply, output_flags} = assemble(state, "output", id, finals)
    log_id = Ecto.UUID.generate()

    report = %{
      response: Map.take(response, ["id", "usage", "status"]),
      capture: {Map.merge(input, reply), input_flags ++ output_flags},
      log_id: log_id
    }

    state = Enum.reject(state, &match?({{"output", ^id, _}, _}, &1))
    state = if valid_id(id), do: put(state, {:response, id}, {input_id, log_id}), else: state
    {state, [{:response_done, report}]}
  end

  defp audio_parts(parts, types, speaker) do
    for {%{"type" => type, "transcript" => text}, i} <- Enum.with_index(parts),
        type in List.wrap(types) and is_binary(text) and (speaker == "output" or text != ""),
        do: {i, VoiceTranscript.append(%{}, speaker, text)}
  end

  defp update_input(state, item_id, parts) do
    state =
      Enum.reduce(parts, state, fn {i, part}, acc -> put(acc, {"input", item_id, i}, part) end)

    reports =
      for {{:response, _}, {^item_id, log_id}} <- state do
        {%{"input" => text}, flags} = assemble(state, "input", item_id)
        {:input_transcript, %{log_id: log_id, text: text, flags: flags}}
      end

    {state, reports}
  end

  # A response.done can contain the same final text as a transcript event.
  # Prefer each terminal content part, then join distinct parts in wire index order.
  defp assemble(state, speaker, id, finals \\ []) do
    streamed = for {{^speaker, ^id, index}, part} <- state, into: %{}, do: {index, part}

    {buffer, flags} =
      streamed
      |> Map.merge(Map.new(finals))
      |> Enum.reject(fn {_, capture} -> capture == %{} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({%{}, []}, fn {_index, part}, {buffer, flags} ->
        {text, part_flags} = VoiceTranscript.finish(part)
        buffer = if buffer == %{}, do: buffer, else: VoiceTranscript.append(buffer, speaker, "\n")
        {VoiceTranscript.append(buffer, speaker, text[speaker]), part_flags ++ flags}
      end)

    {text, joined_flags} = VoiceTranscript.finish(buffer)
    {text, Enum.uniq(joined_flags ++ flags)}
  end

  defp put(state, key, value) do
    [{key, value} | List.keydelete(state, key, 0)] |> Enum.take(@window)
  end

  defp get(state, key, default \\ nil) do
    case List.keyfind(state, key, 0) do
      {^key, value} -> value
      nil -> default
    end
  end
end
