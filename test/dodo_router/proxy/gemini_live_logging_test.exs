defmodule DodoRouter.Proxy.GeminiLiveLoggingTest do
  use DodoRouter.DataCase, async: false

  alias DodoRouter.{Logs, Models, Recordings, Replays, RoutersFixtures}
  alias DodoRouter.Models.AudioCost
  alias DodoRouter.Proxy.RealtimeLog

  setup do
    {router, _} = RoutersFixtures.router_fixture()

    {:ok, model} =
      Models.create_model(%{
        provider_slug: "google",
        model_id: "gemini-3.8-live",
        display_name: "Gemini Live",
        input_price_per_million: 2,
        output_price_per_million: 10,
        audio_input_price_per_million: 5,
        audio_output_price_per_million: 20,
        cache_read_price_per_million: 1
      })

    context = %{
      router_id: router.id,
      final_model: model.model_id,
      final_provider: "google",
      session_id: "music-lesson",
      end_user_id: "student"
    }

    %{router: router, model: model, context: context}
  end

  @usage %{
    "promptTokenCount" => 20,
    "responseTokenCount" => 10,
    "totalTokenCount" => 30,
    "cachedContentTokenCount" => 2,
    "promptTokensDetails" => [
      %{"modality" => "AUDIO", "tokenCount" => 15},
      %{"modality" => "TEXT", "tokenCount" => 5}
    ],
    "cacheTokensDetails" => [%{"modality" => "TEXT", "tokenCount" => 2}],
    "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 10}]
  }

  test "persists a native usage snapshot with audio pricing and capture attribution", ctx do
    {:ok, recording} = Recordings.start_recording(ctx.router)
    RealtimeLog.record_gemini_turn(ctx.context, @usage, "completed")
    [log] = Logs.list_logs(ctx.router)

    assert {log.call_type, log.final_provider, log.final_model} ==
             {"realtime", "google", ctx.model.model_id}

    assert {log.session_id, log.end_user_id, log.recording_id} ==
             {"music-lesson", "student", recording.id}

    assert {log.prompt_tokens, log.completion_tokens, log.cache_read_tokens, log.total_tokens} ==
             {20, 10, 2, 30}

    assert Decimal.equal?(log.estimated_cost_usd, "0.000283")
    assert Decimal.equal?(log.list_cost_usd, log.estimated_cost_usd)

    assert Jason.decode!(log.response_body) == %{
             "status" => "completed",
             "usageMetadata" => @usage
           }

    assert Replays.replay_blocker(log) == :realtime_session
  end

  test "indexes the names of tools called in a realtime turn", ctx do
    finish = RealtimeLog.gemini_reporter(ctx.context, %{})

    timeline = [
      %{"type" => "tool_call", "name" => "weather"},
      %{"type" => "tool_response", "name" => "weather"},
      %{"type" => "tool_call", "name" => "weather"},
      %{"type" => "tool_call", "name" => "forecast"}
    ]

    finish.(@usage, "completed", {%{}, []}, {timeline, []})
    [log] = Logs.list_logs(ctx.router)
    assert log.call_type == "realtime"
    assert log.tools_invoked == ["weather", "forecast"]
  end

  test "interrupted turns with no reported usage keep unknown counts and costs", ctx do
    RealtimeLog.record_gemini_turn(ctx.context, nil, "interrupted")
    [log] = Logs.list_logs(ctx.router)
    assert Jason.decode!(log.response_body)["status"] == "interrupted"
    assert is_nil(log.total_tokens)
    assert is_nil(log.estimated_cost_usd)
  end

  test "an unpriced modality, unitemized tokens or extra usage cannot be priced as text", ctx do
    image = %{"modality" => "IMAGE", "tokenCount" => 20}

    for usage <- [
          Map.put(@usage, "promptTokensDetails", [image]),
          Map.delete(@usage, "promptTokensDetails"),
          Map.put(@usage, "promptTokensDetails", []),
          Map.put(@usage, "promptTokenCount", 19),
          Map.put(@usage, "responseTokenCount", 12),
          Map.put(@usage, "toolUsePromptTokenCount", 1),
          Map.delete(@usage, "cacheTokensDetails")
        ] do
      assert is_nil(AudioCost.estimate(ctx.model, :gemini_live, usage))
    end
  end

  test "prices reported transcript text as output once regardless of the captured text", ctx do
    usage =
      Map.put(@usage, "responseTokensDetails", [
        %{"modality" => "AUDIO", "tokenCount" => 7},
        %{"modality" => "TEXT", "tokenCount" => 3}
      ])

    transcript = %{"input" => "What time is it?", "output" => "Three o'clock."}
    RealtimeLog.record_gemini_turn(ctx.context, usage, "completed", {transcript, []})
    [log] = Logs.list_logs(ctx.router)
    assert Decimal.equal?(log.estimated_cost_usd, "0.000253")
  end

  test "Gemini 3.8 Live prices separately reported thoughts at the text output rate", ctx do
    usage = Map.put(@usage, "thoughtsTokenCount", 2)
    assert Decimal.equal?(AudioCost.estimate(ctx.model, :gemini_live, usage), "0.000303")
  end

  test "Gemini 3.8 Live prices the reported modalities and thoughts once across total formats",
       ctx do
    usage = %{
      "promptTokenCount" => 774,
      "promptTokensDetails" => [
        %{"modality" => "TEXT", "tokenCount" => 484},
        %{"modality" => "AUDIO", "tokenCount" => 215}
      ],
      "responseTokenCount" => 226,
      "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 226}],
      "thoughtsTokenCount" => 45
    }

    for total <- [1_045, 1_000] do
      RealtimeLog.record_gemini_turn(
        ctx.context,
        Map.put(usage, "totalTokenCount", total),
        "completed"
      )
    end

    logs = Logs.list_logs(ctx.router)
    assert Enum.sort(Enum.map(logs, & &1.total_tokens)) == [1_000, 1_045]
    assert Enum.all?(logs, &Decimal.equal?(&1.estimated_cost_usd, "0.007013"))
  end

  test "Gemini 4 Live uses reported modalities and charges thoughts once", ctx do
    usage = %{
      "promptTokenCount" => 3746,
      "responseTokenCount" => 105,
      "thoughtsTokenCount" => 123,
      "totalTokenCount" => 3974,
      "promptTokensDetails" => [
        %{"modality" => "TEXT", "tokenCount" => 3455},
        %{"modality" => "AUDIO", "tokenCount" => 187}
      ],
      "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 105}]
    }

    model = %{ctx.model | model_id: "gemini-4-live"}
    assert Decimal.equal?(AudioCost.estimate(model, :gemini_live, usage), "0.011175")
  end
end
