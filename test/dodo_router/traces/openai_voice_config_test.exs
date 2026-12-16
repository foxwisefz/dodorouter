defmodule DodoRouter.Traces.OpenAIVoiceConfigTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Traces.OpenAIVoiceConfig

  @lookup %{
    "name" => "lookup",
    "description" => "Lookup",
    "parameters" => %{
      "type" => "OBJECT",
      "properties" => %{
        "type" => %{"type" => "ARRAY", "items" => %{"type" => "STRING", "enum" => ["US"]}}
      },
      "required" => ["type"]
    }
  }
  @source %{
    setup: %{
      "systemInstruction" => %{"parts" => [%{"text" => "First"}, %{"text" => "Second"}]},
      "generationConfig" => %{"temperature" => 0.3},
      "tools" => [
        %{"functionDeclarations" => [@lookup]},
        %{"mcpServers" => [%{"name" => "private"}]}
      ]
    },
    history: [
      %{"role" => "user", "parts" => [%{"text" => "Question"}]},
      %{
        "role" => "model",
        "parts" => [%{"functionCall" => %{"name" => "lookup", "args" => %{"type" => ["US"]}}}]
      },
      %{
        "role" => "user",
        "parts" => [%{"functionResponse" => %{"name" => "lookup", "response" => %{"ok" => true}}}]
      },
      %{"role" => "model", "parts" => [%{"text" => "Answer"}]}
    ]
  }

  test "translates only captured instructions and functions, normalizing Gemini schema types" do
    assert {:ok, session, "recorded", _, warnings} = OpenAIVoiceConfig.build(@source, %{})
    assert session["type"] == "realtime"
    assert session["output_modalities"] == ["audio"]
    assert session["instructions"] == "First\nSecond"
    format = %{"type" => "audio/pcm", "rate" => 24_000}
    assert session["audio"]["input"] == %{"format" => format, "turn_detection" => nil}
    assert session["audio"]["output"] == %{"format" => format, "voice" => "marin"}

    assert [%{"name" => "lookup", "type" => "function", "parameters" => params}] =
             session["tools"]

    assert params["type"] == "object"

    assert params["properties"]["type"] == %{
             "type" => "array",
             "items" => %{"type" => "string", "enum" => ["US"]}
           }

    refute Jason.encode!(session) =~ "private"
    refute Map.has_key?(session, "generationConfig")
    assert Enum.any?(warnings, &String.contains?(&1, "Gemini"))
  end

  test "pairs repeated tool history by position, using native text roles and JSON strings" do
    source = %{@source | history: @source.history ++ @source.history}
    assert {:ok, _, "live", items, _} = OpenAIVoiceConfig.build(source, %{"tool_mode" => "live"})
    assert [user, call, response, assistant, _, second, second_response, _] = items

    assert %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "Question"}]} =
             user

    assert %{"role" => "assistant", "content" => [%{"type" => "output_text", "text" => "Answer"}]} =
             assistant

    assert %{"type" => "function_call", "name" => "lookup", "call_id" => id} = call
    assert %{"type" => "function_call_output", "call_id" => ^id} = response
    assert Jason.decode!(call["arguments"]) == %{"type" => ["US"]}
    assert Jason.decode!(response["output"]) == %{"ok" => true}
    refute second["call_id"] == id
    assert second_response["call_id"] == second["call_id"]
  end

  test "can change voice and instructions or clear instructions and disable functions" do
    assert {:ok, session, _, _, _} =
             OpenAIVoiceConfig.build(@source, %{"system_prompt" => "New", "voice" => "cedar"})

    assert session["audio"]["output"]["voice"] == "cedar"
    assert session["instructions"] == "New"

    assert {:ok, session, "disabled", _, _} =
             OpenAIVoiceConfig.build(@source, %{"system_prompt" => "", "tool_mode" => "disabled"})

    assert session["instructions"] == ""
    assert session["tools"] == []
  end

  test "rejects unsupported overrides before a paid request" do
    for args <- [
          %{"system_prompt" => false},
          %{"setup" => %{"tools" => []}},
          %{"thinking_level" => "low"},
          %{"voice" => "unknown"},
          %{"tool_mode" => "remote"},
          %{"system_prompt" => String.duplicate("z", 65_537)}
        ] do
      assert {:error, reason} = OpenAIVoiceConfig.build(@source, args)
      assert is_binary(reason)
    end
  end
end
