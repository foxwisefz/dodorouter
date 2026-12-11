defmodule DodoRouter.Proxy.AudioLoggingTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{Logs, Models, Proxy, Recordings, Replays, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Models.{AudioCost, Sync}
  alias DodoRouter.Proxy.RealtimeLog

  test "sync reads both directions and distinct audio prices from the catalog" do
    attrs =
      Sync.parse_model("openai", "voice", %{
        "modalities" => %{"input" => ["text"], "output" => ["text", "audio/pcm"]},
        "cost" => %{"audio" => %{"input" => %{"price" => 32}, "output" => %{"price" => 64}}}
      })

    {:ok, model} = Models.upsert_model(attrs)
    refute model.supports_audio_input
    assert model.supports_audio_output
    assert Decimal.equal?(model.audio_input_price_per_million, 32)
    assert Decimal.equal?(model.audio_output_price_per_million, 64)
  end

  test "large chat audio is truncated only in stored copies and cannot be replayed" do
    audio = String.duplicate("QUJD", 1_000)
    part = %{"type" => "input_audio", "input_audio" => %{"format" => "wav", "data" => audio}}
    request = %{"messages" => [%{"role" => "user", "content" => [part]}]}
    {stored, flags} = Proxy.truncate_body(request)
    assert "request_base64_truncated" in flags
    refute Jason.encode!(stored) =~ audio
    assert :truncated == Replays.replay_blocker(%RequestLog{request_body: Jason.encode!(stored)})
    # Unknown top-level fields can arrive from OpenAI-compatible clients.
    {also_stored, _} = Proxy.truncate_body(Map.put(request, "choices", []))
    refute Jason.encode!(also_stored) =~ audio

    message = %{"audio" => %{"data" => audio, "transcript" => "Hello"}}

    {stored, flags} =
      Proxy.build_log_response_body(%{"choices" => [%{"message" => message}]}, nil)

    assert "response_base64_truncated" in flags
    assert stored["_truncation_flags"] == flags
    refute Jason.encode!(stored) =~ audio
    assert get_in(hd(stored["choices"]), ["message", "audio", "transcript"]) == "Hello"
  end

  test "a realtime turn records provider usage and cost without retaining speech" do
    {router, _} = RoutersFixtures.router_fixture()
    model = audio_model()

    context = %{
      router_id: router.id,
      final_model: model.model_id,
      final_provider: "openai",
      session_id: "call-1"
    }

    usage = %{
      "input_tokens" => 100,
      "output_tokens" => 20,
      "total_tokens" => 120,
      "input_token_details" => %{
        "audio_tokens" => 60,
        "cached_tokens" => 10,
        "cached_tokens_details" => %{"audio_tokens" => 0}
      },
      "output_token_details" => %{"audio_tokens" => 15}
    }

    response = %{
      "id" => "resp_1",
      "status" => "completed",
      "usage" => usage,
      "output" => [%{"transcript" => "private words"}]
    }

    {:ok, recording} = Recordings.start_recording(router)
    RealtimeLog.record_response(context, response)
    [row] = Logs.list_logs(router)
    assert row.status == "success"
    assert row.call_type == "realtime"
    assert row.total_tokens == 120
    assert row.cache_read_tokens == 10
    assert row.session_id == "call-1"
    assert row.recording_id == recording.id
    assert Decimal.equal?(row.estimated_cost_usd, "0.003124")
    assert Decimal.equal?(row.list_cost_usd, row.estimated_cost_usd)
    assert Jason.decode!(row.response_body)["usage"] == usage
    refute row.response_body =~ "private words"
    assert Replays.replay_blocker(row) == :realtime_session
    {:ok, _} = Recordings.stop_recording(recording)
    RealtimeLog.record_response(context, Map.put(response, "id", "resp_2"))
    [later, _] = Logs.list_logs(router)
    assert is_nil(later.recording_id)
  end

  test "chat uses the audio rates and returns unknown when the breakdown is missing" do
    model = audio_model()

    usage = %{
      "prompt_tokens" => 10,
      "completion_tokens" => 4,
      "prompt_tokens_details" => %{"audio_tokens" => 8},
      "completion_tokens_details" => %{"audio_tokens" => 3}
    }

    assert Decimal.equal?(AudioCost.estimate(model, :chat, usage), "0.00048")
    assert is_nil(AudioCost.estimate(model, :chat, Map.delete(usage, "prompt_tokens_details")))
    assert is_nil(AudioCost.estimate(%{model | audio_input_price_per_million: nil}, :chat, usage))
  end

  defp audio_model do
    {:ok, model} =
      Models.create_model(%{
        provider_slug: "openai",
        model_id: "gpt-realtime-2.1",
        display_name: "Voice",
        input_price_per_million: 4,
        output_price_per_million: 24,
        cache_read_price_per_million: "0.4",
        audio_input_price_per_million: 32,
        audio_output_price_per_million: 64
      })

    model
  end
end
