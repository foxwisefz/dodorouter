defmodule DodoRouter.Traces.VoiceConfig do
  @moduledoc "Validate a single-turn setup before opening a paid Gemini Live connection."
  alias DodoRouter.Proxy.GeminiLiveSetup

  def build(source, args) do
    overrides = Map.get(args, "setup", %{})
    prompt = args["system_prompt"]
    level = args["thinking_level"]
    mode = Map.get(args, "tool_mode", "recorded")

    with true <- mode in ~w(recorded live disabled),
         true <- is_nil(level) or level in ~w(minimal low medium high),
         true <- is_nil(prompt) or (is_binary(prompt) and byte_size(prompt) <= 65_536),
         true <- is_map(overrides) and byte_size(Jason.encode!(overrides)) <= 65_536,
         true <- valid_setup?(overrides),
         setup = merge(source.setup, overrides),
         true <- get_in(setup, ["generationConfig", "responseModalities"]) in [nil, ["AUDIO"]] do
      setup =
        setup
        |> Map.drop(~w(sessionResumption historyConfig))
        |> Map.put("inputAudioTranscription", %{})
        |> Map.put("outputAudioTranscription", %{})
        |> Map.update(
          "generationConfig",
          %{"responseModalities" => ["AUDIO"]},
          &Map.put(&1, "responseModalities", ["AUDIO"])
        )
        |> instruction(prompt)
        |> thinking(level)
        |> functions(mode)

      {_, flags} = GeminiLiveSetup.capture(setup)

      thinking = get_in(setup, ["generationConfig", "thinkingConfig", "thinkingLevel"])

      cond do
        flags != [] ->
          {:error, "Replay setup exceeds capture limits."}

        args["model"] == "gemini-3.8-live" and not is_nil(thinking) ->
          {:error,
           "Gemini 3.8 Live does not accept a thinking level. Omit the level or choose a model with configurable thinking."}

        args["model"] == "gemini-3.8-live-extended-thinking" and
            thinking in ["MINIMAL", "minimal"] ->
          {:error, "Choose low, medium or high thinking for Gemini 3.8 Live Extended Thinking."}

        true ->
          {:ok, setup, mode}
      end
    else
      _ ->
        {:error,
         "Check Gemini Live setup fields, audio modality, thinking level and tool mode. Use camelCase and function declarations only."}
    end
  end

  defp valid_setup?(map) do
    {json, flags} = GeminiLiveSetup.capture(map)
    tools = Map.get(map, "tools", [])

    flags == [] and Jason.decode!(json)["setup"] == map and
      is_list(tools) and
      Enum.all?(tools, fn
        %{"functionDeclarations" => f} = group ->
          map_size(group) == 1 and is_list(f) and Enum.all?(f, &is_map/1)

        _ ->
          false
      end)
  end

  defp merge(left, right) when is_map(left) and is_map(right),
    do: Map.merge(left, right, fn _, a, b -> merge(a, b) end)

  defp merge(_, right), do: right

  defp instruction(setup, nil), do: setup
  defp instruction(setup, ""), do: Map.delete(setup, "systemInstruction")

  defp instruction(setup, text),
    do: Map.put(setup, "systemInstruction", %{"parts" => [%{"text" => text}]})

  defp thinking(setup, nil), do: setup

  defp thinking(setup, level) do
    update_in(setup, ["generationConfig", "thinkingConfig"], fn config ->
      (config || %{})
      |> Map.delete("thinkingBudget")
      |> Map.put("thinkingLevel", String.upcase(level))
    end)
  end

  # Never reconnect recorded remote transports or enable provider-side effects.
  defp functions(setup, "disabled"), do: Map.drop(setup, ~w(tools toolConfig))

  defp functions(setup, _) do
    tools =
      for group when is_map(group) <- List.wrap(setup["tools"]),
          declarations = group["functionDeclarations"] || group["function_declarations"],
          is_list(declarations) and declarations != [],
          do: %{"functionDeclarations" => declarations}

    if tools == [],
      do: Map.drop(setup, ~w(tools toolConfig)),
      else: Map.put(setup, "tools", tools)
  end
end
