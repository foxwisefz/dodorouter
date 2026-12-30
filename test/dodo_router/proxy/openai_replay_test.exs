defmodule DodoRouter.Proxy.OpenAIReplayTest do
  use DodoRouter.DataCase, async: false
  @behaviour WebSock
  alias DodoRouter.Proxy.OpenAIReplay

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    LogsFixtures,
    Logs.VoiceClip,
    MCP.Tools,
    ProvidersFixtures,
    RoutersFixtures
  }

  setup do
    parent = self()

    plug = fn conn, _ ->
      send(parent, {:key, conn.query_string, Plug.Conn.get_req_header(conn, "authorization")})
      WebSockAdapter.upgrade(conn, __MODULE__, parent, [])
    end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    for k <- [:duplex_url, :gpt_live_url] do
      previous = Application.fetch_env(:dodo_router, k)
      Application.put_env(:dodo_router, k, "ws://127.0.0.1:#{port}/#{k}")

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:dodo_router, k, value)
          :error -> Application.delete_env(:dodo_router, k)
        end
      end)
    end

    old = Application.get_env(:dodo_router, :openai_realtime_url)
    Application.put_env(:dodo_router, :openai_realtime_url, "ws://127.0.0.1:#{port}/live")

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :openai_realtime_url, old),
        else: Application.delete_env(:dodo_router, :openai_realtime_url)
    end)
  end

  @model "gpt-realtime"
  @setup %{"type" => "realtime", "audio" => %{"input" => %{"turn_detection" => nil}}}
  @history %{
    "type" => "message",
    "role" => "user",
    "content" => [%{"type" => "input_text", "text" => "Earlier"}]
  }
  @pcm :binary.copy(<<0::little-signed-16, 300::little-signed-16>>, 800)
  @call %{"id" => "new", "name" => "lookup", "args" => %{"id" => 3}}
  @answer %{"id" => "new", "name" => "lookup", "response" => %{"ok" => true}}
  test "seeds history, resamples and paces PCM, runs tools and sums usage across responses" do
    assert {:ok, result} =
             OpenAIReplay.run("example", @model, @setup, [@history], @pcm, fn [@call] ->
               {:ok, [@answer]}
             end)

    assert_received {:key, "model=gpt-realtime", ["Bearer example"]}
    assert_received %{"type" => "session.update", "session" => @setup}
    assert_received %{"type" => "conversation.item.create", "item" => @history}
    assert_received %{"type" => "input_audio_buffer.append", "audio" => first}
    assert_received %{"type" => "input_audio_buffer.append", "audio" => second}
    assert_received %{"type" => "input_audio_buffer.append", "audio" => third}
    pcm = Enum.map_join([first, second, third], &Base.decode64!/1)
    assert byte_size(pcm) == 4800
    assert <<0::little-signed-16, 200::little-signed-16, 200::little-signed-16, _::binary>> = pcm
    assert_received %{"type" => "input_audio_buffer.commit"}

    assert_received %{
      "type" => "conversation.item.create",
      "item" => %{"type" => "function_call_output", "call_id" => "new", "output" => json}
    }

    assert Jason.decode!(json) == %{"ok" => true}
    assert result.transcript == %{"input" => "question", "output" => "answer"}
    assert result.usage["total_tokens"] == 16
    assert result.usage["input_token_details"]["audio_tokens"] == 6
    assert length(result.usage_segments) == 2
    assert result.latency_ms >= result.ttfb_ms and result.ttfb_ms >= 100

    assert {%{"output" => "saved"}, [%{wav: <<"RIFF", _::binary-size(40), 1, 2>>}]} =
             result.capture

    assert Enum.map(result.timeline, & &1["type"]) ==
             ~w(input_transcript tool_call tool_response first_reply_audio output_transcript turn_completed)
  end

  test "MCP replays an owned Gemini recording through the OpenAI socket and retrieves its WAV" do
    replay_through_socket("openai", "test-api-key")
  end

  test "Codex OAuth sends only the access token to Realtime and keeps the connection identity" do
    replay_through_socket("openai-codex", "codex-access")
  end

  defp continuous_fixture(slug \\ "openai") do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: slug})

    p =
      Principal.from_oauth(
        %{scope: ~w(logs:read logs:read_bodies logs:read_audio evals:write)},
        user
      )

    args = %{"session_id" => "continuous", "model" => @model, "provider_key_id" => key.id}

    for missing <- p.scopes do
      assert {:denied, _} =
               Tools.call(
                 %{p | scopes: Enum.reject(p.scopes, &(&1 == missing))},
                 "replay_voice_session",
                 args
               )
    end

    ids =
      for offset <- [0, 600] do
        log =
          LogsFixtures.log_with_session(router, "continuous", %{
            call_type: "realtime",
            final_provider: "google",
            final_model: "gemini-4-live",
            request_body:
              Jason.encode!(%{setup: %{tools: [%{functionDeclarations: [%{name: "lookup"}]}]}}),
            response_body: Jason.encode!(%{audio_capture: %{input: "saved"}})
          })

        size = byte_size(@pcm)

        wav =
          <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
            16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data",
            size::little-32, @pcm::binary>>

        Repo.insert!(%VoiceClip{
          log_id: log.id,
          side: "input",
          duration_ms: 100,
          started_at_ms: 1_700_000_000_000 + offset,
          wav: wav
        })

        log.id
      end

    {p, args, ids}
  end

  test "continuous GPT-Live requires an explicit backend and reports final seconds once" do
    {p, args, _} = continuous_fixture()
    args = Map.put(args, "model", "gpt-live-1.2")
    assert {:error, message} = Tools.call(p, "replay_voice_session", args)
    assert message =~ "gpt_live_backend"
    refute_received {:key, _, _}
    args = Map.put(args, "gpt_live_backend", "writer")
    result = full_duplex(p, args)
    assert result.usage["seconds"] == 4
    assert result.cost_usd == nil

    assert_received %{
      "type" => "session.start",
      "session" => %{"delegation" => %{"responses" => %{"model" => "writer"}}}
    }

    assert_received %{"type" => "response.item.create", "item" => %{"call_id" => "search"}}
    assert_received %{"type" => "session.close"}
  end

  test "GPT-Live replay prices the final seconds and delegated tokens including cached input" do
    DodoRouter.Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "openai",
      model_id: "writer",
      display_name: "Writer",
      input_price_per_million: Decimal.new("1"),
      output_price_per_million: Decimal.new("2"),
      cache_read_price_per_million: Decimal.new("0.1")
    })

    {p, args, _} = continuous_fixture()

    result =
      full_duplex(
        p,
        Map.merge(args, %{"model" => "gpt-live-1.2", "gpt_live_backend" => "writer"})
      )

    assert result.usage["backend_tokens"]["cached_tokens"] == 500
    assert_in_delta result.cost_usd, 4 / 1200 + 0.00075, 0.00000001
  end

  test "Duplex simulation ignores silent output and keeps playing audio during tools" do
    {p, args, [_, repeat]} = continuous_fixture("google")

    args =
      Map.merge(args, %{
        "model" => "gemini-live-duplex-1",
        "mode" => "counterfactual",
        "listener" => %{"steps" => [%{"patience_ms" => 200, "if_waiting" => repeat}]}
      })

    result = full_duplex(p, args)
    assert result.usage["seconds"] == 5
    assert Enum.any?(result.timeline, &(&1["type"] == "microphone" and &1["log_id"] == repeat))
    assert_received %{"event_type" => "function_result", "call_id" => "search"}
    assert_received %{"event_type" => "interaction.complete"}
  end

  defp full_duplex(p, args) do
    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_session", args)
    run = wait_for(p, id, &(&1.status == "waiting_for_tools"))
    Process.sleep(400)

    assert {:ok, _, _} =
             Tools.call(p, "submit_voice_tool_results", %{
               "replay_id" => id,
               "round_id" => run.round_id,
               "results" => [%{"id" => "search", "response" => %{"value" => 1}}]
             })

    result = wait_for(p, id, &(&1.status == "completed"))
    assert result.audio == "saved"
    assert result.transcript["output"] == "answer"
    assert result.ttfb_ms >= 400
    assert Enum.any?(result.timeline, &(&1["type"] == "turn_completed"))
    result
  end

  test "counterfactual selects silence or a repeat from actual response timing" do
    {p, args, [first, repeat]} = continuous_fixture()

    args =
      Map.merge(args, %{
        "mode" => "counterfactual",
        "system_prompt" => "simulate",
        "tool_mode" => "disabled"
      })

    step = %{"patience_ms" => 600, "if_waiting" => repeat}

    for listener <- [
          %{"steps" => [Map.put(step, "after_tool", "missing")]},
          nil,
          %{"steps" => []},
          %{"steps" => [%{step | "if_waiting" => Ecto.UUID.generate()}]},
          %{"steps" => [step], "delay" => 1}
        ] do
      assert {:error, _} =
               Tools.call(p, "replay_voice_session", Map.put(args, "listener", listener))
    end

    refute_received {:key, _, _}

    for {delay, branch, expected} <- [
          {0, "if_answered", [first]},
          {800, "if_waiting", [first, repeat]}
        ] do
      listener = %{"steps" => [step], "playback_delay_ms" => delay, "minimum_audio_ms" => 100}

      assert {:ok, %{replay_id: id}, _} =
               Tools.call(p, "replay_voice_session", Map.put(args, "listener", listener))

      result = wait_for(p, id, &(&1.status == "completed"))
      assert result.mode == "counterfactual"
      assert result.listener == listener

      assert for(%{"type" => "microphone", "log_id" => log} <- result.timeline, do: log) ==
               expected

      assert [%{"branch" => ^branch, "offset_ms" => 700, "evidence" => "simulated"}] =
               Enum.filter(result.timeline, &(&1["type"] == "listener_decision"))

      assert_received :input
      if delay == 0, do: refute_received(:input), else: assert_received(:input)
    end
  end

  test "MCP accepts simulated app playback during a pending search, scoped to this run" do
    {p, args, [_, repeat]} = continuous_fixture()

    listener = %{
      "steps" => [%{"patience_ms" => 1400, "if_waiting" => repeat}],
      "playback_source" => "application"
    }

    args = Map.merge(args, %{"listener" => listener, "mode" => "counterfactual"})
    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_session", args)
    run = wait_for(p, id, &(&1.status == "waiting_for_tools" and &1.playback_window != nil))
    assert %{step: 1, deadline_ms: 1500} = run.playback_window

    report = %{
      "replay_id" => id,
      "step" => 1,
      "name" => "playback.started",
      "audio_id" => "sentence-1"
    }

    name = "report_voice_playback"
    assert {:denied, _} = Tools.call(%{p | scopes: p.scopes -- ["evals:write"]}, name, report)
    assert {:error, _} = Tools.call(%{p | all_routers: false, router_ids: []}, name, report)
    assert {:error, _} = Tools.call(p, name, %{report | "step" => 2})
    assert {:ok, %{replay_id: ^id, offset_ms: at}, _} = Tools.call(p, name, report)
    assert {:error, _} = Tools.call(p, name, report)

    assert {:ok, _, _} =
             Tools.call(p, "submit_voice_tool_results", %{
               "replay_id" => id,
               "round_id" => run.round_id,
               "results" => [%{"id" => "stale", "response" => %{"ok" => true}}]
             })

    result = wait_for(p, id, &(&1.status == "completed"))

    assert Enum.any?(
             result.timeline,
             &match?(
               %{
                 "type" => "playback.started",
                 "audio_id" => "sentence-1",
                 "evidence" => "simulated",
                 "offset_ms" => ^at
               },
               &1
             )
           )

    assert [
             %{
               "branch" => "if_answered",
               "simulated_audio_ms" => duration,
               "playback_source" => "application"
             }
           ] = Enum.filter(result.timeline, &(&1["type"] == "listener_decision"))

    assert duration == 1500 - at
    assert {:error, _} = Tools.call(p, name, report)
  end

  test "continuous replay keeps streaming through a pending search and discards an interrupted round" do
    {p, args, _} = continuous_fixture()
    assert {:ok, %{replay_id: id}, _} = Tools.call(p, "replay_voice_session", args)
    first = wait_for(p, id, fn r -> r.status == "waiting_for_tools" end)
    assert [%{"id" => "stale"}] = first.calls

    second =
      wait_for(p, id, fn r -> r.status == "waiting_for_tools" and r.round_id != first.round_id end)

    submit = fn r, call ->
      Tools.call(p, "submit_voice_tool_results", %{
        "replay_id" => id,
        "round_id" => r.round_id,
        "results" => [%{"id" => call, "response" => %{"ok" => true}}]
      })
    end

    assert {:error, _} = submit.(first, "stale")
    assert {:ok, _, _} = submit.(second, "fresh")
    result = wait_for(p, id, &(&1.status == "completed"))
    assert result.transcript["output"] == "answer"
    assert result.audio == "saved"
    assert result.usage["total_tokens"] == 24

    assert_received %{
      "type" => "conversation.item.truncate",
      "item_id" => "saying",
      "audio_end_ms" => ms
    }

    assert ms >= 0 and ms < 1000
    assert Enum.any?(result.timeline, &(&1["type"] == "interrupted"))
    assert Enum.any?(result.timeline, &(&1["type"] == "tool_cancelled"))
    assert_received %{"type" => "conversation.item.create", "item" => %{"call_id" => "fresh"}}
    refute_received %{"type" => "conversation.item.create", "item" => %{"call_id" => "stale"}}
    refute_received %{"type" => "input_audio_buffer.commit"}

    refute_received %{
      "type" => "session.update",
      "session" => %{"audio" => %{"input" => %{"turn_detection" => nil}}}
    }
  end

  defp wait_for(p, id, check) do
    Enum.find_value(1..300, fn _ ->
      {:ok, r, _} = Tools.call(p, "get_voice_replay", %{"replay_id" => id})
      refute r.status == "failed", inspect(r.error)

      if check.(r),
        do: r,
        else:
          (
            Process.sleep(20)
            nil
          )
    end) || flunk("timed out")
  end

  defp replay_through_socket(slug, bearer) do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: slug})

    if slug == "openai-codex" do
      credentials =
        DodoRouter.OpenAICodexOAuth.encode_credentials(%{
          "access_token" => bearer,
          "refresh_token" => "never-send-refresh"
        })

      ProvidersFixtures.seed_secrets_cache(user.id, key.key_ref, credentials)
    end

    principal =
      Principal.from_oauth(
        %{scope: ~w(logs:read logs:read_bodies logs:read_audio evals:write)},
        user
      )

    attrs = %{call_type: "realtime", final_provider: "google", final_model: "gemini-4-live"}

    prior =
      LogsFixtures.log_with_session(
        router,
        "walk",
        Map.put(
          attrs,
          :response_body,
          Jason.encode!(%{transcript: %{input: "Earlier", output: "OK"}})
        )
      )

    Repo.update_all(from(l in DodoRouter.Logs.RequestLog, where: l.id == ^prior.id),
      set: [inserted_at: DateTime.add(prior.inserted_at, -10, :second)]
    )

    setup = %{tools: [%{functionDeclarations: [%{name: "lookup"}]}]}

    timeline = [
      %{type: "tool_call", name: "lookup", id: "original", args: @call["args"]},
      %{type: "tool_response", name: "lookup", id: "original", response: %{ok: true}}
    ]

    log =
      LogsFixtures.log_with_session(
        router,
        "walk",
        Map.merge(attrs, %{
          request_body: Jason.encode!(%{setup: setup}),
          response_body: Jason.encode!(%{audio_capture: %{input: "saved"}, timeline: timeline})
        })
      )

    size = byte_size(@pcm)

    wav =
      <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data", size::little-32,
        @pcm::binary>>

    Repo.insert!(%VoiceClip{
      log_id: log.id,
      side: "input",
      duration_ms: 100,
      started_at_ms: System.system_time(:millisecond),
      wav: wav
    })

    DodoRouter.Logs.subscribe_to_logs(router.id)

    assert {:ok, %{replay_id: id}, _} =
             Tools.call(principal, "replay_voice_turn", %{
               "session_id" => "walk",
               "log_id" => log.id,
               "model" => @model,
               "provider_key_id" => key.id
             })

    assert_receive {:log_created, %{request_id: ^id, final_provider: "openai"}}, 3000
    expected = "Bearer " <> bearer
    assert_received {:key, "model=gpt-realtime", [^expected]}
    assert_received %{"type" => "conversation.item.create", "item" => @history}

    assert_received %{
      "type" => "conversation.item.create",
      "item" => %{"type" => "function_call_output", "call_id" => "new"}
    }

    result =
      Enum.find_value(1..100, fn _ ->
        {:ok, result, _} = Tools.call(principal, "get_voice_replay", %{"replay_id" => id})

        if result.status == "completed",
          do: result,
          else:
            (
              Process.sleep(10)
              nil
            )
      end)

    saved = Repo.get!(DodoRouter.Logs.RequestLog, result.log_id)
    assert hd(saved.attempted_steps)["provider_key_slug"] == slug
    refute saved.request_body =~ "never-send-refresh"
    if slug == "openai-codex", do: assert(result.cost_usd == 0)
    assert result.usage["total_tokens"] == 16
    assert result.transcript["output"] == "answer"

    assert {:ok, {:audio, <<"RIFF", _::binary-size(40), 1, 2>>, _}, _} =
             Tools.call(principal, "get_audio", %{"id" => result.log_id, "side" => "output"})
  end

  test "a failed tool ends the replay without a second generation" do
    assert {:error, "missing"} =
             OpenAIReplay.run("example", @model, @setup, [], @pcm, fn [@call] ->
               {:error, "missing"}
             end)

    assert_received %{"type" => "response.create"}
    refute_received %{"type" => "response.create"}
  end

  test "provider errors are sanitized" do
    assert {:error, reason} =
             OpenAIReplay.run("example", @model, %{"instructions" => "reject"}, [], @pcm, fn _ ->
               flunk()
             end)

    refute reason =~ "secret"
    refute_received %{"type" => "input_audio_buffer.append"}
  end

  @impl true
  def init(parent), do: {:ok, parent}
  @impl true
  def handle_in({raw, _}, parent) do
    msg = Jason.decode!(raw)
    send(parent, msg)

    case msg do
      %{"type" => "session.start"} ->
        push(parent, [
          %{type: "session.started"},
          %{type: "session.output_audio.delta", delta: "AAAAAA=="},
          %{
            type: "response.event",
            event: %{
              type: "response.output_item.done",
              item: %{type: "function_call", name: "lookup", call_id: "search", arguments: "{}"}
            }
          }
        ])

      %{"type" => "response.item.create"} ->
        push(parent, [
          %{
            type: "response.event",
            event: %{
              type: "response.completed",
              response: %{
                usage: %{
                  input_tokens: 1000,
                  input_tokens_details: %{cached_tokens: 500},
                  output_tokens: 100
                }
              }
            }
          },
          %{type: "session.output_transcript.delta", delta: "answer"},
          %{type: "session.output_audio.delta", delta: "AAE="}
        ])

      %{"type" => "session.close"} ->
        push(parent, [%{type: "session.closed", usage: %{seconds: 4}}])

      %{"type" => "session.input_audio.append"} ->
        {:ok, parent}

      %{"event_type" => "interaction.create"} ->
        push(parent, [
          %{event_type: "interaction.created", interaction_id: "i"},
          %{
            event_type: "output.audio.append",
            data: Base.encode64(:binary.copy(<<9, 0>>, 24000))
          },
          %{event_type: "function_call", call_id: "search", name: "lookup", arguments: %{}}
        ])

      %{"event_type" => "function_result"} ->
        push(parent, [
          %{event_type: "output.transcript.delta", source: "model", text: "answer"},
          %{event_type: "output.audio.append", data: "AAE="}
        ])

      %{"event_type" => "interaction.complete"} ->
        push(parent, [%{event_type: "interaction.completed", usage: %{seconds: 5}}])

      %{"event_type" => "input.audio.append"} ->
        {:ok, parent}

      %{"type" => "session.update", "session" => %{"instructions" => "reject"}} ->
        push(parent, [%{type: "error", error: %{message: "secret"}}])

      %{"type" => "session.update", "session" => %{"instructions" => "simulate"}} ->
        Process.put(:simulate, true)
        push(parent, [%{type: "session.updated"}])

      %{
        "type" => "session.update",
        "session" => %{"audio" => %{"input" => %{"turn_detection" => %{}}}}
      } ->
        Process.put(:continuous, true)
        Process.put(:called, true)
        push(parent, [%{type: "session.updated"}])

      %{"type" => "input_audio_buffer.append", "audio" => audio} ->
        if Process.get(:simulate) && :binary.match(Base.decode64!(audio), <<200, 0>>) != :nomatch do
          n = Process.get(:speech, 0) + 1
          Process.put(:speech, n)

          if n in [1, 4] do
            send(parent, :input)
            Process.send_after(self(), :simulate_reply, 160)
          end
        end

        if Process.get(:continuous) &&
             :binary.match(Base.decode64!(audio), <<200, 0>>) != :nomatch do
          n = Process.get(:speech, 0) + 1
          Process.put(:speech, n)

          call = fn id ->
            done([%{type: "function_call", call_id: id, name: "lookup", arguments: "{}"}])
          end

          case n do
            1 ->
              push(parent, [call.("stale")])

            4 ->
              push(parent, [
                %{
                  type: "response.output_audio.delta",
                  item_id: "saying",
                  delta: Base.encode64(:binary.copy(<<0>>, 48000))
                },
                %{type: "input_audio_buffer.speech_started"},
                call.("fresh")
              ])

            _ ->
              {:ok, parent}
          end
        else
          {:ok, parent}
        end

      %{"type" => "session.update"} ->
        push(parent, [%{type: "session.updated"}])

      %{"type" => "input_audio_buffer.commit"} ->
        push(parent, [
          %{type: "conversation.item.input_audio_transcription.completed", transcript: "question"}
        ])

      %{"type" => "response.create"} ->
        if Process.put(:called, true) do
          push(parent, [
            %{type: "response.output_audio.delta", delta: "AQI="},
            %{type: "response.output_audio_transcript.delta", delta: "answer"},
            %{type: "response.output_audio_transcript.done", transcript: "answer"},
            done([])
          ])
        else
          push(parent, [
            done([
              %{
                type: "function_call",
                call_id: "new",
                name: "lookup",
                arguments: Jason.encode!(@call["args"])
              }
            ])
          ])
        end

      _ ->
        {:ok, parent}
    end
  end

  defp done(output),
    do: %{
      type: "response.done",
      response: %{
        status: "completed",
        output: output,
        usage: %{total_tokens: 8, input_token_details: %{audio_tokens: 3}}
      }
    }

  defp push(parent, events), do: {:push, Enum.map(events, &{:text, Jason.encode!(&1)}), parent}
  @impl true
  def handle_info(:simulate_reply, parent),
    do:
      push(parent, [
        %{type: "response.output_audio.delta", delta: Base.encode64(:binary.copy(<<0>>, 9600))},
        done([])
      ])

  def handle_info(_, parent), do: {:ok, parent}
end
