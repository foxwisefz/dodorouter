defmodule DodoRouter.Proxy.GeminiLiveTimeline do
  @moduledoc "Bounded, ordered observations of a Gemini Live turn at the router."

  @max_text_bytes 64 * 1024
  @max_text_events 128
  defstruct events: [], start_ms: nil, bytes: 0, text_events: 0, truncated?: false, audio?: false

  def clock, do: {System.monotonic_time(:millisecond), System.system_time(:millisecond)}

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
