defmodule DodoRouter.Proxy.GeminiLiveSetup do
  @moduledoc "The system prompt and tool configuration retained with accepted Gemini Live turns."

  @max_bytes 64 * 1024
  @max_parts 128

  # Keep only replayable fields. Never copy arbitrary transport settings,
  # connection handles, or remote backend credentials into a new connection.
  @settings %{
    "generationConfig" => %{
      "temperature" => :scalar,
      "topP" => :scalar,
      "topK" => :scalar,
      "maxOutputTokens" => :scalar,
      "responseModalities" => :strings,
      "seed" => :scalar,
      "enableAffectiveDialog" => :scalar,
      "thinkingConfig" => %{
        "thinkingLevel" => :scalar,
        "thinkingBudget" => :scalar,
        "includeThoughts" => :scalar
      },
      "speechConfig" => %{
        "languageCode" => :scalar,
        "voiceConfig" => %{"prebuiltVoiceConfig" => %{"voiceName" => :scalar}}
      }
    },
    "realtimeInputConfig" => %{
      "automaticActivityDetection" => %{
        "disabled" => :scalar,
        "startOfSpeechSensitivity" => :scalar,
        "endOfSpeechSensitivity" => :scalar,
        "prefixPaddingMs" => :scalar,
        "silenceDurationMs" => :scalar
      },
      "activityHandling" => :scalar,
      "turnCoverage" => :scalar
    },
    "inputAudioTranscription" => %{},
    "outputAudioTranscription" => %{},
    "proactivity" => %{"proactiveAudio" => :scalar},
    "contextWindowCompression" => %{
      "triggerTokens" => :scalar,
      "slidingWindow" => %{"targetTokens" => :scalar}
    }
  }

  def capture(setup) do
    instruction = setup["systemInstruction"] || setup["system_instruction"]

    {parts, _bytes_left, _parts_left, flags} =
      case instruction do
        %{"parts" => parts} when is_list(parts) ->
          Enum.reduce_while(parts, {[], @max_bytes, @max_parts, []}, &capture_part/2)

        _ ->
          {[], @max_bytes, @max_parts, []}
      end

    captured_setup =
      case parts do
        [] -> %{}
        _ -> %{"systemInstruction" => %{"parts" => Enum.reverse(parts)}}
      end

    {tool_fields, tool_flags} = capture_tools(setup)
    captured = Map.merge(captured_setup, tool_fields)
    settings = select(setup, @settings)

    if encoded_size(settings) <= @max_bytes do
      {Jason.encode!(%{"setup" => Map.merge(captured, settings)}), flags ++ tool_flags}
    else
      {Jason.encode!(%{"setup" => captured}), ["gemini_settings_truncated" | flags ++ tool_flags]}
    end
  end

  defp select(value, schema) when is_map(value) and is_map(schema) do
    for {key, type} <- schema,
        selected <- [select(Map.get(value, key, value[Macro.underscore(key)]), type)],
        not is_nil(selected),
        into: %{},
        do: {key, selected}
  end

  defp select(value, :scalar) when is_boolean(value) or is_number(value) or is_binary(value),
    do: value

  defp select(value, :strings) when is_list(value),
    do: if(Enum.all?(value, &is_binary/1), do: value)

  defp select(_, _), do: nil

  defp capture_tools(setup) do
    config = setup["toolConfig"] || setup["tool_config"]
    fields = if is_map(config), do: %{"toolConfig" => config}, else: %{}

    fields = if is_list(setup["tools"]), do: Map.put(fields, "tools", []), else: fields

    {fields, flags} =
      if encoded_size(fields) > @max_bytes,
        do: {Map.delete(fields, "toolConfig"), ["gemini_tools_truncated"]},
        else: {fields, []}

    case setup["tools"] do
      tools when is_list(tools) ->
        remaining = @max_bytes - encoded_size(fields)

        {groups, _, flags} =
          Enum.reduce_while(tools, {[], remaining, flags}, fn group, {groups, left, flags} ->
            group = capture_tool_group(group)
            size = encoded_size(group) + if(groups == [], do: 0, else: 1)

            if size <= left do
              {:cont, {[group | groups], left - size, flags}}
            else
              {:halt, {groups, left, ["gemini_tools_truncated"]}}
            end
          end)

        {Map.put(fields, "tools", Enum.reverse(groups)), flags}

      _ ->
        {fields, flags}
    end
  end

  defp capture_tool_group(group) when is_map(group) do
    Map.new(group, fn
      {key, servers} when key in ["mcpServers", "mcp_servers"] ->
        {key, for(server <- List.wrap(servers), is_map(server), do: capture_mcp_server(server))}

      field ->
        field
    end)
  end

  defp capture_tool_group(group), do: group

  # Transport URLs and arbitrary HTTP headers can carry credentials.
  defp capture_mcp_server(server) do
    for {key, options} <- Map.take(server, ~w(streamableHttpTransport streamable_http_transport)),
        is_map(options),
        into: Map.take(server, ["name"]) do
      {key,
       Map.take(
         options,
         ~w(timeout sseReadTimeout sse_read_timeout terminateOnClose terminate_on_close)
       )}
    end
  end

  defp encoded_size(value) do
    value |> Jason.encode_to_iodata!() |> IO.iodata_length()
  end

  defp capture_part(%{"text" => text}, {parts, bytes_left, parts_left, []})
       when is_binary(text) and text != "" do
    cond do
      parts_left == 0 or bytes_left == 0 ->
        {:halt, {parts, bytes_left, parts_left, ["gemini_system_instruction_truncated"]}}

      byte_size(text) > bytes_left ->
        prefix = String.byte_slice(text, 0, bytes_left)
        parts = if prefix == "", do: parts, else: [%{"text" => prefix} | parts]
        {:halt, {parts, 0, parts_left - 1, ["gemini_system_instruction_truncated"]}}

      true ->
        {:cont, {[%{"text" => text} | parts], bytes_left - byte_size(text), parts_left - 1, []}}
    end
  end

  defp capture_part(_part, acc), do: {:cont, acc}
end
