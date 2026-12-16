defmodule DodoRouter.Traces.OpenAIVoiceConfig do
  @moduledoc "Translate a saved Gemini Live question into an OpenAI Realtime session and prior items."

  @voices ~w(alloy ash ballad coral echo sage shimmer verse marin cedar)
  @pcm %{"type" => "audio/pcm", "rate" => 24_000}

  def build(source, args) do
    voice = Map.get(args, "voice", "marin")
    mode = Map.get(args, "tool_mode", "recorded")
    prompt = Map.get_lazy(args, "system_prompt", fn -> instructions(source.setup) end)

    cond do
      Map.get(args, "setup", %{}) != %{} or not is_nil(args["thinking_level"]) ->
        {:error, "Omit Gemini setup and thinking_level when replaying on OpenAI Realtime."}

      voice not in @voices ->
        {:error, "Choose an OpenAI Realtime voice such as marin or cedar."}

      mode not in ~w(recorded live disabled) ->
        {:error, "Choose recorded, live or disabled tools."}

      not is_binary(prompt) or byte_size(prompt) > 65_536 ->
        {:error, "Supply system_prompt as text up to 64 KiB."}

      true ->
        session = %{
          "type" => "realtime",
          "instructions" => prompt,
          "output_modalities" => ["audio"],
          "audio" => %{
            "input" => %{"format" => @pcm, "turn_detection" => nil},
            "output" => %{"format" => @pcm, "voice" => voice}
          },
          "tools" => functions(source.setup, mode)
        }

        warnings = [
          "Gemini generation settings, tool policies and built-in tools do not transfer to OpenAI."
        ]

        {:ok, session, mode, history(source.history), warnings}
    end
  end

  defp instructions(setup) do
    for %{"text" => text} when is_binary(text) <-
          List.wrap(get_in(setup, ["systemInstruction", "parts"])) do
      text
    end
    |> Enum.join("\n")
  end

  defp functions(_, "disabled"), do: []

  defp functions(setup, _) do
    for group when is_map(group) <- List.wrap(setup["tools"]),
        declarations = group["functionDeclarations"] || group["function_declarations"],
        is_list(declarations),
        %{"name" => name} = declaration when is_binary(name) <- declarations do
      params =
        declaration["parametersJsonSchema"] || declaration["parameters_json_schema"] ||
          declaration["parameters"] || %{"type" => "object", "properties" => %{}}

      declaration
      |> Map.take(~w(name description))
      |> Map.put("type", "function")
      |> Map.put("parameters", schema(params))
    end
  end

  # Gemini's typed schema can use uppercase enum names (OBJECT, STRING).
  # Never lowercase argument names, defaults, enum values or example payloads.
  defp schema(map) when is_map(map) do
    Map.new(map, fn
      {"type", type} when is_binary(type) ->
        {"type", String.downcase(type)}

      {key, props} when key in ["properties", "$defs", "definitions"] and is_map(props) ->
        {key, Map.new(props, fn {name, value} -> {name, schema(value)} end)}

      {key, value} when key in ~w(items additionalProperties not) ->
        {key, schema(value)}

      {key, values} when key in ~w(anyOf allOf oneOf) and is_list(values) ->
        {key, Enum.map(values, &schema/1)}

      pair ->
        pair
    end)
  end

  defp schema(value), do: value

  # VoiceSource emits each complete call immediately followed by its result.
  defp history(turns) do
    turns
    |> Enum.with_index()
    |> Enum.map(fn
      {%{"parts" => [%{"functionCall" => call}]}, n} ->
        %{
          "type" => "function_call",
          "name" => call["name"],
          "call_id" => "call_history_#{n}",
          "arguments" => Jason.encode!(call["args"])
        }

      {%{"parts" => [%{"functionResponse" => result}]}, n} ->
        %{
          "type" => "function_call_output",
          "call_id" => "call_history_#{n - 1}",
          "output" => Jason.encode!(result["response"])
        }

      {%{"role" => role, "parts" => [%{"text" => text}]}, _} ->
        {role, type} =
          if role == "model", do: {"assistant", "output_text"}, else: {"user", "input_text"}

        %{"type" => "message", "role" => role, "content" => [%{"type" => type, "text" => text}]}
    end)
  end
end
