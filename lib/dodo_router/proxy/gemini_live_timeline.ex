defmodule DodoRouter.Proxy.GeminiLiveTimeline do
  @moduledoc "Bounded, ordered observations of a Gemini Live turn at the router."

  @max_text_bytes 64 * 1024
  @max_text_events 128
  defstruct events: [],
            start_ms: nil,
            bytes: 0,
            text_events: 0,
            truncated?: false,
            audio?: false,
            reasoning?: false,
            separate_output?: false

  def clock, do: {System.monotonic_time(:millisecond), System.system_time(:millisecond)}

  def forwarded(timeline, %{"toolResponse" => response}), do: tool_responses(timeline, response)
  def forwarded(timeline, %{"tool_response" => response}), do: tool_responses(timeline, response)

  def forwarded(timeline, message) do
    content = message["clientContent"] || message["client_content"]
    input = message["realtimeInput"] || message["realtime_input"]

    case {content, input} do
      {%{"turns" => turns}, _} when is_list(turns) ->
        fields = %{"source" => "clientContent"}
        complete = Map.get(content, "turnComplete", content["turn_complete"])

        fields =
          if is_boolean(complete), do: Map.put(fields, "turn_complete", complete), else: fields

        at = clock()

        for %{"parts" => parts} <- turns,
            is_list(parts),
            %{"text" => text} <- parts,
            reduce: timeline do
          current -> append_text(current, "text_forwarded", text, fields, at)
        end

      {_, %{"text" => text}} ->
        append_text(timeline, "text_forwarded", text, %{"source" => "realtimeInput"}, clock())

      _ ->
        timeline
    end
  end

  defp tool_responses(timeline, response) when is_map(response) do
    entries = response["functionResponses"] || response["function_responses"]
    observe_tools(timeline, entries, "tool_response", clock())
  end

  defp tool_responses(timeline, _), do: timeline

  def received_tools(timeline, message, at) do
    case {message["toolCall"] || message["tool_call"],
          message["toolCallCancellation"] || message["tool_call_cancellation"]} do
      {call, _} when is_map(call) ->
        observe_tools(timeline, call["functionCalls"] || call["function_calls"], "tool_call", at)

      {_, %{"ids" => ids}} ->
        observe_tools(timeline, ids, "tool_call_cancellation", at)

      _ ->
        timeline
    end
  end

  defp observe_tools(timeline, entries, type, at) when is_list(entries) do
    Enum.reduce_while(entries, timeline, fn
      _, %{truncated?: true} = current ->
        {:halt, current}

      entry, current ->
        fields = tool_fields(type, entry)
        {:cont, append_tool(current, type, fields, at)}
    end)
  end

  defp observe_tools(timeline, _, _, _), do: timeline

  defp tool_fields("tool_call", call) when is_map(call), do: Map.take(call, ~w(id name args))

  defp tool_fields("tool_response", result) when is_map(result) do
    Map.take(result, ~w(id name response willContinue will_continue scheduling))
  end

  defp tool_fields("tool_call_cancellation", id) when is_binary(id), do: %{"id" => id}
  defp tool_fields(_, _), do: %{}

  defp append_tool(timeline, _, fields, _) when map_size(fields) == 0, do: timeline

  defp append_tool(timeline, type, fields, at) do
    encoded = Jason.encode_to_iodata!(fields)
    bytes = timeline.bytes + IO.iodata_length(encoded)

    if timeline.text_events < @max_text_events and bytes <= @max_text_bytes do
      # Detach the retained strings from the frame, which may also contain media.
      fields = encoded |> IO.iodata_to_binary() |> Jason.decode!()
      add(%{timeline | bytes: bytes, text_events: timeline.text_events + 1}, type, fields, at)
    else
      %{timeline | truncated?: true}
    end
  end

  # With Gemini 4 background reasoning, an utterance can end while the
  # interaction continues. Older models only send turnComplete.
  def interaction(timeline, content, output) do
    status = content["interactionStatus"] || content["interaction_status"]
    ended = (content["turnComplete"] || content["turn_complete"]) == true
    active = status == "IN_PROGRESS" or (is_nil(status) and Map.get(timeline, :reasoning?, false))
    complete = !active and (ended or (status == "IDLE" and Map.get(timeline, :reasoning?, false)))
    separate = Map.get(timeline, :separate_output?, false)
    spoken = is_binary(output) and output != ""

    output =
      if separate and spoken and String.trim_leading(output) == output,
        do: " " <> output,
        else: output

    gap = (separate and not spoken) or (active and ended and (spoken or timeline.audio?))
    {Map.merge(timeline, %{reasoning?: active, separate_output?: gap}), complete, output}
  end

  def received(timeline, content, input, output, at) do
    timeline = append_text(timeline, "input_transcript", input, %{}, at)
    model_turn = content["modelTurn"] || content["model_turn"]

    timeline =
      if !timeline.audio? and reply_audio?(model_turn) do
        add(%{timeline | audio?: true}, "first_reply_audio", %{}, at)
      else
        timeline
      end

    append_text(timeline, "output_transcript", output, %{}, at)
  end

  def finish(timeline, at) do
    timeline = add(timeline, "turn_completed", %{}, at)

    events =
      Enum.reverse(timeline.events)
      |> Enum.map(fn
        %{"text" => chunks} = event ->
          Map.put(event, "text", chunks |> Enum.reverse() |> IO.iodata_to_binary())

        marker ->
          marker
      end)

    {events, if(timeline.truncated?, do: ["timeline_truncated"], else: [])}
  end

  defp reply_audio?(%{"parts" => parts}) when is_list(parts) do
    Enum.any?(parts, fn
      part when is_map(part) ->
        case part["inlineData"] || part["inline_data"] do
          %{"data" => bytes} = blob when is_binary(bytes) and bytes != "" ->
            match?("audio/" <> _, blob["mimeType"] || blob["mime_type"])

          _ ->
            false
        end

      _ ->
        false
    end)
  end

  defp reply_audio?(_), do: false

  defp append_text(timeline, _, text, _, _) when not is_binary(text) or text == "", do: timeline
  defp append_text(%{truncated?: true} = timeline, _, _, _, _), do: timeline

  defp append_text(timeline, type, text, fields, at) do
    remaining = @max_text_bytes - timeline.bytes
    clipped? = byte_size(text) > remaining
    text = if clipped?, do: String.byte_slice(text, 0, remaining), else: text
    # Sub-binaries of decoded frames can otherwise keep the adjacent audio alive.
    chunk = :binary.copy(text)
    timeline = %{timeline | bytes: timeline.bytes + byte_size(chunk), truncated?: clipped?}

    case timeline.events do
      [%{"type" => ^type, "text" => chunks} = head | rest] when type != "text_forwarded" ->
        %{timeline | events: [%{head | "text" => [chunk | chunks]} | rest]}

      _ when timeline.text_events >= @max_text_events or chunk == "" ->
        %{timeline | truncated?: true}

      _ ->
        fields = Map.put(fields, "text", [chunk])
        add(%{timeline | text_events: timeline.text_events + 1}, type, fields, at)
    end
  end

  defp add(timeline, type, fields, {mono_ms, utc_ms}) do
    start_ms = timeline.start_ms || mono_ms

    event =
      Map.merge(fields, %{
        "type" => type,
        "at" => utc_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "offset_ms" => mono_ms - start_ms
      })

    %{timeline | events: [event | timeline.events], start_ms: start_ms}
  end
end
