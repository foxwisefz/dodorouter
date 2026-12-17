defmodule DodoRouter.Proxy.LiveSetup do
  @moduledoc "Build an OpenAI Realtime session from a Gemini Live audio setup."
  alias DodoRouter.Traces.OpenAIVoiceConfig

  def convert(setup) when is_map(setup) do
    generation = field(setup, "generationConfig", %{})
    instruction = field(setup, "systemInstruction", %{})
    tools = Map.get(setup, "tools", [])
    source = %{history: [], setup: %{"systemInstruction" => instruction, "tools" => tools}}

    with true <-
           is_map(generation) and field(generation, "responseModalities", ["AUDIO"]) == ["AUDIO"],
         true <- valid_instruction?(instruction),
         true <- is_list(tools) and Enum.all?(tools, &functions?/1),
         {:ok, session} <- build(source, generation),
         {:ok, session} <- tool_policy(session, field(setup, "toolConfig", %{})),
         {:ok, vad} <- detection(field(setup, "realtimeInputConfig", %{})),
         session = put_in(session, ["audio", "input", "turn_detection"], vad) do
      case field(setup, "inputAudioTranscription") do
        nil ->
          {:ok, session}

        config when is_map(config) ->
          {:ok,
           put_in(session, ["audio", "input", "transcription"], %{"model" => "gpt-transcribe"})}

        _ ->
          :error
      end
    else
      _ -> :error
    end
  end

  def convert(_), do: :error

  # Read just the protocol keys. Do not change case inside JSON schemas.
  defp field(map, name, default \\ nil)

  defp field(map, name, default) when is_map(map),
    do: Map.get(map, name, Map.get(map, Macro.underscore(name), default))

  defp field(_, _, _), do: nil

  defp valid_instruction?(%{} = instruction) do
    parts = Map.get(instruction, "parts", [])
    is_list(parts) and Enum.all?(parts, &match?(%{"text" => text} when is_binary(text), &1))
  end

  defp valid_instruction?(_), do: false

  defp functions?(group) do
    declarations = field(group, "functionDeclarations")

    is_list(declarations) and map_size(group) == 1 and
      Enum.all?(declarations, &match?(%{"name" => name} when is_binary(name) and name != "", &1))
  end

  defp build(source, generation) do
    voice =
      generation
      |> field("speechConfig")
      |> field("voiceConfig")
      |> field("prebuiltVoiceConfig")
      |> field("voiceName")

    # Gemini names have no direct equivalent. Let the shared converter apply
    # its default when the requested voice isn't in the Realtime catalogue.
    args = %{"tool_mode" => "live"}

    result =
      case OpenAIVoiceConfig.build(source, Map.put(args, "voice", voice || "marin")) do
        {:error, _} -> OpenAIVoiceConfig.build(source, args)
        accepted -> accepted
      end

    case result do
      {:ok, session, "live", [], _} -> {:ok, session}
      _ -> :error
    end
  end

  defp tool_policy(session, config) do
    policy = field(config, "functionCallingConfig", %{})
    names = field(policy, "allowedFunctionNames", [])
    mode = field(policy, "mode", "AUTO")

    if is_list(names) do
      tools = Enum.filter(session["tools"], &(names == [] or &1["name"] in names))
      session = Map.put(session, "tools", tools)

      case mode do
        "NONE" -> {:ok, Map.put(session, "tool_choice", "none")}
        "ANY" when tools != [] -> {:ok, Map.put(session, "tool_choice", "required")}
        mode when mode in ["AUTO", "MODE_UNSPECIFIED"] -> {:ok, session}
        _ -> :error
      end
    else
      :error
    end
  end

  defp detection(config) do
    activity = field(config, "automaticActivityDetection", %{})

    interrupt = field(config, "activityHandling") != "NO_INTERRUPTION"

    case field(activity, "disabled", false) do
      true when not interrupt ->
        :error

      true ->
        {:ok, nil}

      false ->
        vad = %{
          "type" => "server_vad",
          "create_response" => true,
          "interrupt_response" => interrupt
        }

        settings =
          for key <- ["prefixPaddingMs", "silenceDurationMs"],
              value = field(activity, key),
              is_integer(value) and value >= 0,
              into: vad,
              do: {Macro.underscore(key), value}

        {:ok, settings}

      _ ->
        :error
    end
  end
end
