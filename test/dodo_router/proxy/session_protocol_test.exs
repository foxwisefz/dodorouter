defmodule DodoRouter.Proxy.SessionProtocolTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.SessionProtocol, as: Protocol
  alias DodoRouter.Traces.OpenAIVoiceConfig

  @call %{"id" => "c", "name" => "search", "args" => %{"q" => "fox"}}
  @result %{"id" => "c", "name" => "search", "response" => %{"title" => "Fox"}}

  test "OpenAI uses automatic interruptions and sends continuous resampled audio without manual commits" do
    {:ok, session, _, _, _} = OpenAIVoiceConfig.build(%{setup: %{}, history: []}, %{})
    setup = Protocol.setup("openai", session)

    assert setup["audio"]["input"]["turn_detection"] == %{
             "type" => "server_vad",
             "interrupt_response" => true,
             "create_response" => true
           }

    assert setup["audio"]["input"]["format"]["rate"] == 24000

    assert %{"type" => "input_audio_buffer.append", "audio" => encoded} =
             Protocol.audio("openai", <<0, 0, 3, 0>>, <<6, 0>>)

    assert Base.decode64!(encoded) == <<0, 0, 2, 0, 4, 0>>
    assert Protocol.finish("openai") == []
    assert [:ready] == Protocol.events("openai", %{"type" => "session.updated"})
    assert [:responding] == Protocol.events("openai", %{"type" => "response.created"})

    assert [:interrupted] ==
             Protocol.events("openai", %{"type" => "input_audio_buffer.speech_started"})
  end

  test "only completed OpenAI responses dispatch calls and each batch requests exactly one continuation" do
    item = %{
      "type" => "function_call",
      "name" => "search",
      "call_id" => "c",
      "arguments" => ~s({"q":"fox"})
    }

    response = %{
      "type" => "response.done",
      "response" => %{
        "status" => "completed",
        "usage" => %{"total_tokens" => 8},
        "output" => [item]
      }
    }

    assert [{:usage, %{"total_tokens" => 8}}, :done, {:calls, [@call]}] ==
             Protocol.events("openai", response)

    assert [{:usage, _}, :done] =
             Protocol.events("openai", put_in(response, ["response", "status"], "cancelled"))

    assert [{:error, _}] =
             Protocol.events(
               "openai",
               put_in(response, ["response", "output"], [Map.put(item, "arguments", "[]")])
             )

    assert [
             %{
               "type" => "conversation.item.create",
               "item" => %{"type" => "function_call_output", "call_id" => "c", "output" => out}
             },
             %{"type" => "response.create"}
           ] = Protocol.replies("openai", [@result])

    assert Jason.decode!(out) == @result["response"]
  end

  test "Gemini starts fresh, keeps silence settings and lets speech interrupt responses" do
    session = %{
      "historyConfig" => %{},
      "sessionResumption" => %{},
      "realtimeInputConfig" => %{
        "activityHandling" => "NO_INTERRUPTION",
        "automaticActivityDetection" => %{"disabled" => true, "silenceDurationMs" => 400}
      }
    }

    assert Protocol.setup("google", session) == %{
             "realtimeInputConfig" => %{
               "activityHandling" => "START_OF_ACTIVITY_INTERRUPTS",
               "automaticActivityDetection" => %{"disabled" => false, "silenceDurationMs" => 400}
             }
           }

    assert %{
             "realtimeInput" => %{
               "audio" => %{"data" => "AAA=", "mimeType" => "audio/pcm;rate=16000"}
             }
           } = Protocol.audio("google", <<0, 0>>, "")

    assert [%{"realtimeInput" => %{"audioStreamEnd" => true}}] == Protocol.finish("google")

    assert [{:calls, [@call]}] ==
             Protocol.events("google", %{"toolCall" => %{"functionCalls" => [@call]}})

    assert [%{"toolResponse" => %{"functionResponses" => [@result]}}] ==
             Protocol.replies("google", [@result])

    assert [{:cancel, ["c"]}] ==
             Protocol.events("google", %{"toolCallCancellation" => %{"ids" => ["c"]}})

    assert [:interrupted] ==
             Protocol.events("google", %{"serverContent" => %{"interrupted" => true}})
  end

  test "Gemini preserves compound frames, usage and final completion after background reasoning" do
    content = %{
      "model_turn" => %{
        "parts" => [
          %{"inline_data" => %{"mime_type" => "audio/pcm;rate=24000", "data" => "AAA="}}
        ]
      },
      "output_transcription" => %{"text" => "hi"},
      "turn_complete" => true,
      "interaction_status" => "IN_PROGRESS"
    }

    events =
      Protocol.events("google", %{
        "server_content" => content,
        "usage_metadata" => %{"total_token_count" => 5}
      })

    assert {:audio, <<0, 0>>} in events
    assert {:transcript, "output", "hi"} in events
    assert {:usage, %{"totalTokenCount" => 5}} in events
    assert :responding in events
    refute :done in events

    assert [:done] ==
             Protocol.events("google", %{"serverContent" => %{"interactionStatus" => "IDLE"}})
  end
end
