defmodule DodoRouter.Proxy.LiveSetupTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.LiveSetup

  test "maps a Gemini setup to the GA session allowlist" do
    setup = %{
      "model" => "models/gemini-4-live",
      "systemInstruction" => %{"parts" => [%{"text" => "First"}, %{"text" => "Second"}]},
      "generationConfig" => %{
        "responseModalities" => ["AUDIO"],
        "speechConfig" => %{"voiceConfig" => %{"prebuiltVoiceConfig" => %{"voiceName" => "Kore"}}}
      },
      "sessionResumption" => %{"handle" => "secret"},
      "inputAudioTranscription" => %{},
      "realtimeInputConfig" => %{
        "activityHandling" => "NO_INTERRUPTION",
        "automaticActivityDetection" => %{"silenceDurationMs" => 750, "prefixPaddingMs" => 120}
      }
    }

    assert {:ok, session} = LiveSetup.convert(setup)
    assert session["type"] == "realtime"
    assert session["instructions"] == "First\nSecond"
    assert session["output_modalities"] == ["audio"]
    assert session["audio"]["output"]["voice"] == "marin"
    input = session["audio"]["input"]
    assert input["transcription"] == %{"model" => "gpt-transcribe"}

    assert input["turn_detection"] == %{
             "type" => "server_vad",
             "interrupt_response" => false,
             "create_response" => true,
             "prefix_padding_ms" => 120,
             "silence_duration_ms" => 750
           }

    refute Map.has_key?(session, "model")
    refute Map.has_key?(session, "sessionResumption")
  end

  test "manual speech boundaries, tool selection and exact schema names survive snake case" do
    setup = %{
      "system_instruction" => %{"parts" => [%{"text" => "Read"}]},
      "generation_config" => %{
        "speech_config" => %{
          "voice_config" => %{"prebuilt_voice_config" => %{"voice_name" => "cedar"}}
        }
      },
      "realtime_input_config" => %{"automatic_activity_detection" => %{"disabled" => true}},
      "tools" => [
        %{
          "function_declarations" => [
            %{"name" => "ignore"},
            %{
              "name" => "tell_story",
              "parameters_json_schema" => %{
                "type" => "OBJECT",
                "properties" => %{"StoryId" => %{"type" => "STRING", "enum" => ["US"]}}
              }
            }
          ]
        }
      ],
      "tool_config" => %{
        "function_calling_config" => %{
          "mode" => "ANY",
          "allowed_function_names" => ["tell_story"]
        }
      }
    }

    assert {:ok, session} = LiveSetup.convert(setup)
    assert session["instructions"] == "Read"
    assert session["audio"]["output"]["voice"] == "cedar"
    assert %{"turn_detection" => nil} = session["audio"]["input"]
    refute Map.has_key?(session["audio"]["input"], "transcription")
    assert session["tool_choice"] == "required"
    assert [%{"name" => "tell_story", "parameters" => params}] = session["tools"]
    assert params["properties"]["StoryId"] == %{"type" => "string", "enum" => ["US"]}
  end

  test "automatic speech detection and interruption are enabled by default" do
    assert {:ok, session} = LiveSetup.convert(%{})

    assert %{"type" => "server_vad", "interrupt_response" => true} =
             session["audio"]["input"]["turn_detection"]
  end

  test "fails closed for unsupported modalities, built-in tools and invalid setup" do
    for invalid <- [
          nil,
          %{"systemInstruction" => 2},
          %{"tools" => [%{"googleSearch" => %{}}]},
          %{"generationConfig" => %{"responseModalities" => ["TEXT"]}},
          %{"realtimeInputConfig" => true},
          %{
            "realtimeInputConfig" => %{
              "automaticActivityDetection" => %{"disabled" => true},
              "activityHandling" => "NO_INTERRUPTION"
            }
          },
          %{"tools" => [nil]},
          %{"toolConfig" => %{"functionCallingConfig" => %{"mode" => "ANY"}}}
        ] do
      assert :error = LiveSetup.convert(invalid)
    end
  end
end
