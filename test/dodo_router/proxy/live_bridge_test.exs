defmodule DodoRouter.Proxy.LiveBridgeTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.LiveBridge

  defp new(vad \\ %{"type" => "server_vad"}) do
    LiveBridge.new(%{"audio" => %{"input" => %{"turn_detection" => vad}}})
  end

  defp input(s, value), do: LiveBridge.client(s, %{"realtimeInput" => value})
  defp audio, do: %{"audio" => %{"data" => "AAAAAA==", "mimeType" => "audio/pcm;rate=16000"}}
  defp event(s, type, data \\ %{}), do: LiveBridge.server(s, Map.put(data, "type", type))

  defp start(s, id) do
    {:ok, s, [], []} = event(s, "response.created", %{"response" => %{"id" => id}})
    s
  end

  defp finish(s, output, status \\ "completed") do
    usage = %{
      "input_tokens" => 3,
      "input_token_details" => %{"audio_tokens" => 2},
      "output_tokens" => 1,
      "total_tokens" => 4
    }

    event(s, "response.done", %{
      "response" => %{"status" => status, "output" => output, "usage" => usage}
    })
  end

  defp call(id),
    do: %{
      "type" => "function_call",
      "call_id" => id,
      "name" => "search",
      "arguments" => ~s({"q":"red"})
    }

  defp reply(s, id),
    do:
      LiveBridge.client(s, %{
        "tool_response" => %{
          "function_responses" => [%{"id" => id, "response" => %{"result" => 3}}]
        }
      })

  test "server VAD, streaming audio, transcription and barge-in suppress cancelled audio" do
    assert {:ok, s, [%{"type" => "input_audio_buffer.append", "audio" => "AAAAAA=="}], []} =
             input(new(), audio())

    assert {:ok, s, [], []} = event(s, "input_audio_buffer.speech_started")
    s = start(s, "r1")

    assert {:ok, s, [],
            [
              %{
                "serverContent" => %{
                  "modelTurn" => %{"parts" => [%{"inlineData" => %{"data" => "AQI="}}]}
                }
              }
            ]} = event(s, "response.output_audio.delta", %{"delta" => "AQI="})

    assert {:ok, s, [], [%{"serverContent" => %{"outputTranscription" => %{"text" => "hi"}}}]} =
             event(s, "response.output_audio_transcript.delta", %{"delta" => "hi"})

    assert {:ok, s, [], []} =
             event(s, "response.output_audio_transcript.done", %{"transcript" => "hi"})

    assert {:ok, s, [], [%{"serverContent" => %{"interrupted" => true}}]} =
             event(s, "input_audio_buffer.speech_started")

    assert {:ok, s, [], []} = event(s, "response.output_audio.delta", %{"delta" => "AQI="})

    assert {:ok, s, [], [%{"serverContent" => %{"turnComplete" => true}}]} =
             finish(s, [call("discard")], "cancelled")

    s = start(s, "r2")

    assert {:ok, _, [], []} =
             event(s, "response.output_audio.delta", %{"response_id" => "r1", "delta" => "AQI="})
  end

  test "manual speech commits once and cancels an active generation" do
    assert {:ok, s, [], []} = input(new(nil), %{"activityStart" => %{}})
    {:ok, s, _, []} = input(s, audio())

    assert {:ok, s,
            [
              %{"type" => "input_audio_buffer.append"},
              %{"type" => "input_audio_buffer.commit"},
              %{"type" => "response.create"}
            ], []} = input(s, %{"activityEnd" => %{}})

    assert {:ok, _, [%{"type" => "response.cancel"}], [_]} =
             input(start(s, "r1"), %{"activityStart" => %{}})
  end

  test "parallel tool returns trigger one continuation and account for both generations" do
    assert {:ok, s, [],
            [
              %{
                "toolCall" => %{"functionCalls" => [%{"id" => "a", "args" => %{"q" => "red"}}, _]}
              }
            ]} = finish(start(new(), "r"), [call("a"), call("b")])

    assert {:ok, s, [%{"item" => %{"call_id" => "b"}}], []} = reply(s, "b")

    assert {:ok, s, [%{"item" => %{"call_id" => "a"}}, %{"type" => "response.create"}], []} =
             reply(s, "a")

    assert {:ok, _, [],
            [
              %{
                "usageMetadata" => %{"totalTokenCount" => 8},
                "_openai_usage" => %{"input_token_details" => %{"audio_tokens" => 4}}
              }
            ]} = finish(start(s, "next"), [])
  end

  test "speech cancels pending tools and late results do not trigger responses" do
    {:ok, s, _, _} = finish(start(new(), "r"), [call("a")])

    assert {:ok, s, [],
            [
              %{"toolCallCancellation" => %{"ids" => ["a"]}},
              %{"serverContent" => %{"interrupted" => true, "turnComplete" => true}}
            ]} = event(s, "input_audio_buffer.speech_started")

    assert {:ok, _, [], []} = reply(s, "a")
  end

  test "history retains speaker and turn boundary, and refuses invalid PCM" do
    content = %{
      "turns" => [%{"role" => "model", "parts" => [%{"text" => "hello"}]}],
      "turn_complete" => false
    }

    assert {:ok, s, [%{"item" => %{"role" => "assistant"}}], []} =
             LiveBridge.client(new(), %{"client_content" => content})

    assert {:ok, _, [%{"item" => %{"role" => "user"}}, %{"type" => "response.create"}], []} =
             input(s, %{"text" => "continue"})

    assert :error = input(s, put_in(audio(), ["audio", "data"], "AA=="))
  end

  test "malformed tool outputs fail explicitly instead of leaving an active call waiting" do
    {:ok, s, _, _} = finish(start(new(), "r"), [call("a")])

    assert :error =
             LiveBridge.client(s, %{"toolResponse" => %{"functionResponses" => [%{"id" => "a"}]}})
  end

  test "automatic VAD configured without interruptions keeps the active response" do
    s = start(new(%{"type" => "server_vad", "interrupt_response" => false}), "r")
    assert {:ok, ^s, [], []} = event(s, "input_audio_buffer.speech_started")

    assert {:ok, _, [], [%{"serverContent" => %{"outputTranscription" => %{"text" => "end"}}}]} =
             event(s, "response.output_audio_transcript.done", %{"transcript" => "end"})
  end

  test "Walkbot receives microphone boundaries even while external narration plays" do
    assert {:ok, s, [],
            [%{"voiceActivity" => %{"type" => "ACTIVITY_START", "audioOffset" => "1.230s"}}]} =
             event(new(), "input_audio_buffer.speech_started", %{"audio_start_ms" => 1230})

    assert {:ok, s, [],
            [%{"voiceActivity" => %{"type" => "ACTIVITY_END", "audioOffset" => "3.450s"}}]} =
             event(s, "input_audio_buffer.speech_stopped", %{"audio_end_ms" => 3450})

    assert {:ok, _, [],
            [
              %{"voiceActivity" => %{"audioOffset" => "3.450s"}},
              %{"serverContent" => %{"interrupted" => true}}
            ]} =
             event(start(s, "r"), "input_audio_buffer.speech_started", %{"audio_start_ms" => 3440})
  end

  test "incremental ASR text is delivered only once, independently per microphone item" do
    {:ok, s, [], [%{"serverContent" => %{"inputTranscription" => %{"text" => " hi"}}}]} =
      event(new(), "conversation.item.input_audio_transcription.delta", %{
        "item_id" => "i",
        "delta" => " hi"
      })

    {:ok, s, [], [_]} =
      event(s, "conversation.item.input_audio_transcription.completed", %{
        "item_id" => "j",
        "transcript" => "hello"
      })

    assert {:ok, _, [], []} =
             event(s, "conversation.item.input_audio_transcription.completed", %{
               "item_id" => "i",
               "transcript" => " hi"
             })
  end

  test "continuous audio is independent of microphone packet boundaries" do
    send_pcm = fn s, bytes ->
      {:ok, s, [msg], []} = input(s, put_in(audio(), ["audio", "data"], Base.encode64(bytes)))
      {s, Base.decode64!(msg["audio"])}
    end

    {s, a} = send_pcm.(new(), <<0, 0, 30, 0>>)
    {_, b} = send_pcm.(s, <<90, 0, 120, 0>>)
    {_, all} = send_pcm.(new(), <<0, 0, 30, 0, 90, 0, 120, 0>>)
    assert a <> b == all
  end

  test "intermediate results retain the call, silent completion never speaks or reopens" do
    {:ok, s, _, _} = finish(start(new(), "r"), [call("a")])

    result = fn s, more ->
      LiveBridge.client(s, %{
        "toolResponse" => %{
          "functionResponses" => [
            %{
              "id" => "a",
              "response" => %{"ok" => true},
              "scheduling" => "SILENT",
              "willContinue" => more
            }
          ]
        }
      })
    end

    assert {:ok, s, [], []} = result.(s, true)

    assert {:ok, s, [%{"item" => %{"call_id" => "a"}}],
            [%{"serverContent" => %{"turnComplete" => true}}]} = result.(s, false)

    assert {:ok, _, [], []} = result.(s, false)
  end
end
