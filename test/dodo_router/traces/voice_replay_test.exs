defmodule DodoRouter.Traces.VoiceReplayTest do
  use DodoRouter.DataCase, async: false

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    LogsFixtures,
    MCP.Tools,
    ProvidersFixtures,
    RoutersFixtures,
    Logs.VoiceClip
  }

  @scopes ~w(logs:read logs:read_bodies logs:read_audio evals:write)
  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "google"})

    log =
      LogsFixtures.log_with_session(router, "kids", %{
        call_type: "realtime",
        final_provider: "google",
        final_model: "gemini-3.1-flash-live-preview",
        request_body:
          Jason.encode!(%{
            setup: %{
              tools: [%{functionDeclarations: [%{name: "lookup"}]}],
              generationConfig: %{temperature: 0.2}
            }
          }),
        response_body:
          Jason.encode!(%{
            status: "completed",
            audio_capture: %{input: "saved"},
            timeline: [
              %{type: "tool_call", id: "old", name: "lookup", args: %{q: "moon"}},
              %{type: "tool_response", id: "old", name: "lookup", response: %{found: true}}
            ]
          })
      })

    wav =
      <<"RIFF", 356::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data", 320::little-32,
        0::size(2560)>>

    Repo.insert!(%VoiceClip{
      log_id: log.id,
      side: "input",
      duration_ms: 10,
      started_at_ms: System.system_time(:millisecond),
      wav: wav
    })

    args = %{
      "session_id" => "kids",
      "log_id" => log.id,
      "provider_key_id" => key.id,
      "model" => log.final_model,
      "system_prompt" => "Short",
      "thinking_level" => "minimal"
    }

    principal = Principal.from_oauth(%{scope: @scopes}, user)
    old = Application.get_env(:dodo_router, :voice_replay_driver)
    owner = self()

    Application.put_env(:dodo_router, :voice_replay_driver, fn _,
                                                               _,
                                                               setup,
                                                               history,
                                                               pcm,
                                                               on_calls ->
      send(owner, {:started, setup, history, byte_size(pcm)})

      with {:ok, responses} <-
             on_calls.([%{"name" => "lookup", "args" => %{"q" => "moon"}, "id" => "new"}]) do
        send(owner, {:responses, responses})

        {:ok,
         %{
           status: "completed",
           usage: %{
             "totalTokenCount" => 12,
             "promptTokenCount" => 10,
             "responseTokenCount" => 2,
             "promptTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 10}],
             "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 2}]
           },
           transcript: %{"output" => "Yes"},
           latency_ms: 100,
           ttfb_ms: 25,
           timeline: [],
           capture:
             {%{"output" => "saved"},
              [%{side: "output", duration_ms: 10, wav: wav, started_at_ms: 100}]}
         }}
      end
    end)

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :voice_replay_driver, old),
        else: Application.delete_env(:dodo_router, :voice_replay_driver)
    end)

    %{args: args, p: principal, wav: wav, user: user}
  end

  defp poll(p, id, status, n \\ 150)
  defp poll(_, _, _, 0), do: flunk("voice run did not reach expected state")

  defp poll(p, id, status, n) do
    assert {:ok, result, _} = Tools.call(p, "get_voice_replay", %{"replay_id" => id})

    if result.status == status,
      do: result,
      else:
        (
          Process.sleep(20)
          poll(p, id, status, n - 1)
        )
  end

  test "recorded tools are rebound to new IDs and results are accessible through MCP", %{
    p: p,
    args: args,
    wav: wav
  } do
    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_turn", args)
    assert_receive {:started, setup, [], 320}, 2000
    assert setup["generationConfig"]["thinkingConfig"]["thinkingLevel"] == "MINIMAL"
    assert setup["generationConfig"]["temperature"] == 0.2
    assert setup["systemInstruction"]["parts"] == [%{"text" => "Short"}]

    assert_receive {:responses,
                    [%{"id" => "new", "name" => "lookup", "response" => %{"found" => true}}]},
                   2000

    result = poll(p, id, "completed")
    assert result.transcript["output"] == "Yes"
    assert result.ttfb_ms == 25 and result.latency_ms == 100 and is_nil(result.cost_usd)

    assert {:ok, {:audio, ^wav, _}, _} =
             Tools.call(p, "get_audio", %{"id" => result.log_id, "side" => "output"})

    assert {:error, _} =
             Tools.call(%{p | all_routers: false, router_ids: []}, "get_voice_replay", %{
               "replay_id" => id
             })
  end

  test "bridge accepts one complete batch for the outstanding round only", %{p: p, args: args} do
    assert {:ok, %{replay_id: id}, _} =
             Tools.call(p, "replay_voice_turn", Map.put(args, "tool_mode", "live"))

    waiting = poll(p, id, "waiting_for_tools")
    assert [%{"id" => "new"}] = waiting.calls

    submit = %{
      "replay_id" => id,
      "round_id" => waiting.round_id,
      "results" => [%{"id" => "new", "response" => %{"found" => false}}]
    }

    assert {:error, _} =
             Tools.call(p, "submit_voice_tool_results", Map.put(submit, "results", []))

    assert {:ok, _, _} = Tools.call(p, "submit_voice_tool_results", submit)
    assert {:error, _} = Tools.call(p, "submit_voice_tool_results", submit)

    assert_receive {:responses,
                    [%{"id" => "new", "name" => "lookup", "response" => %{"found" => false}}]},
                   2000

    assert poll(p, id, "completed").usage["totalTokenCount"] == 12
  end

  test "rejects unsupported thinking levels before a paid call", %{args: args, p: p} do
    for model <- ["gemini-3.8-live", "gemini-3.8-live-extended-thinking"] do
      assert {:error, reason} = Tools.call(p, "replay_voice_turn", Map.put(args, "model", model))
      assert reason =~ "thinking"
    end

    refute_received {:started, _, _, _}
  end

  test "guards scope, source and overrides before dispatch", %{args: args, p: p} do
    for scope <- @scopes do
      assert {:denied, _} =
               Tools.call(%{p | scopes: @scopes -- [scope]}, "replay_voice_turn", args)
    end

    for override <- [
          %{"setup" => %{"sessionResumption" => %{}}},
          %{"setup" => %{"tools" => [%{"mcpServers" => []}]}},
          %{"session_id" => "different"},
          %{"model" => "chat"},
          %{"thinking_level" => "weird"}
        ] do
      assert {:error, _} = Tools.call(p, "replay_voice_turn", Map.merge(args, override))
    end

    refute_received {:started, _, _, _}
  end

  test "a stale tool round cannot accept late results", %{args: args, p: p} do
    run =
      Repo.insert!(%DodoRouter.Traces.VoiceReplay{
        source_log_id: args["log_id"],
        status: "waiting_for_tools",
        model: args["model"],
        tool_mode: "live",
        warnings: [],
        calls: [%{"id" => "x", "name" => "lookup"}],
        round_id: Ecto.UUID.generate(),
        updated_at: DateTime.add(DateTime.utc_now(), -31, :second)
      })

    assert {:error, _} =
             Tools.call(p, "submit_voice_tool_results", %{
               "replay_id" => run.id,
               "round_id" => run.round_id,
               "results" => [%{"id" => "x", "response" => %{}}]
             })
  end

  test "a recorded result cannot be spent twice", %{args: args, p: p} do
    Application.put_env(:dodo_router, :voice_replay_driver, fn _, _, _, _, _, on_calls ->
      call = %{"name" => "lookup", "args" => %{"q" => "moon"}, "id" => "first"}
      {:ok, [_]} = on_calls.([call])
      on_calls.([Map.put(call, "id", "second")])
    end)

    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_turn", args)
    assert poll(p, id, "failed").error =~ "No unused recorded result"
  end

  test "priced audio counts reach the MCP result", %{args: args, p: p} do
    Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "google",
      model_id: args["model"],
      display_name: "Live",
      audio_input_price_per_million: Decimal.new(1),
      audio_output_price_per_million: Decimal.new(2)
    })

    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_turn", args)
    assert poll(p, id, "completed").cost_usd == 0.000014
  end

  test "tool-only usage contributes to cost and flags unitemized tokens", %{args: args, p: p} do
    model = "gemini-3.8-live"

    Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "google",
      model_id: model,
      display_name: "Live",
      audio_input_price_per_million: Decimal.new(1),
      audio_output_price_per_million: Decimal.new(2),
      output_price_per_million: Decimal.new(3)
    })

    driver = Application.fetch_env!(:dodo_router, :voice_replay_driver)

    Application.put_env(:dodo_router, :voice_replay_driver, fn a, b, c, d, e, f ->
      {:ok, result} = driver.(a, b, c, d, e, f)

      tool =
        result.usage |> Map.delete("responseTokensDetails") |> Map.put("thoughtsTokenCount", 5)

      {:ok, Map.put(result, :usage_segments, [tool, result.usage])}
    end)

    args = args |> Map.delete("thinking_level") |> Map.put("model", model)
    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_turn", args)
    result = poll(p, id, "completed")
    assert result.cost_usd == 0.000039
    assert hd(result.usage_segments)["responseTokenCount"] == 2
    assert Enum.any?(result.warnings, &String.contains?(&1, "2 tool output tokens"))
  end

  test "replays Gemini audio on OpenAI and stores its provider, WAV, usage and cost", %{
    args: args,
    p: p,
    user: user,
    wav: wav
  } do
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    model = "gpt-realtime-2.1"

    args =
      args
      |> Map.delete("thinking_level")
      |> Map.merge(%{"provider_key_id" => key.id, "model" => model, "voice" => "cedar"})

    Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "openai",
      model_id: model,
      display_name: "Realtime",
      audio_input_price_per_million: Decimal.new(1),
      audio_output_price_per_million: Decimal.new(2)
    })

    driver = Application.fetch_env!(:dodo_router, :voice_replay_driver)

    Application.put_env(:dodo_router, :voice_replay_driver, fn a, b, c, d, e, f ->
      {:ok, result} = driver.(a, b, c, d, e, f)

      usage = %{
        "input_tokens" => 10,
        "output_tokens" => 2,
        "total_tokens" => 12,
        "input_token_details" => %{"audio_tokens" => 10},
        "output_token_details" => %{"audio_tokens" => 2}
      }

      {:ok, %{result | usage: usage}}
    end)

    assert {:error, _} =
             Tools.call(p, "replay_voice_turn", Map.put(args, "model", "gemini-4-live"))

    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_turn", args)
    assert_receive {:started, setup, [], 320}, 1500
    assert setup["instructions"] == "Short"
    assert get_in(setup, ["audio", "output", "voice"]) == "cedar"
    assert_receive {:responses, [%{"id" => "new", "response" => %{"found" => true}}]}, 1500
    result = poll(p, id, "completed")
    assert result.provider == "openai"
    assert result.usage["total_tokens"] == 12
    assert result.cost_usd == 0.000014
    log = Repo.get!(DodoRouter.Logs.RequestLog, result.log_id)
    assert log.final_provider == "openai"
    assert log.replayed_from_id == args["log_id"]
    assert {log.prompt_tokens, log.completion_tokens, log.total_tokens} == {10, 2, 12}

    assert {:ok, {:audio, ^wav, _}, _} =
             Tools.call(p, "get_audio", %{"id" => result.log_id, "side" => "output"})
  end

  test "invalid Codex credentials are never forwarded as bearer tokens", %{
    args: args,
    p: p,
    user: user
  } do
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai-codex"})

    args =
      args
      |> Map.delete("thinking_level")
      |> Map.merge(%{"provider_key_id" => key.id, "model" => "gpt-realtime-2.1"})

    assert {:error, reason} = Tools.call(p, "replay_voice_turn", args)
    assert reason =~ "Reconnect"
    refute_received {:started, _, _, _}
  end
end
