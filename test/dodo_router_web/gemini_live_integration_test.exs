defmodule DodoRouterWeb.GeminiLiveIntegrationTest do
  use DodoRouter.DataCase, async: false
  @behaviour WebSock

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Routers, RoutersFixtures}
  alias DodoRouter.Agents.Principal
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.MCP.Tools
  alias DodoRouter.Proxy.RealtimeConnection

  @path "/v1/live"
  @primary "gemini-2.5-flash-native-audio-preview-12-2025"
  @backup "gemini-3.1-flash-live-preview"
  @setup_complete ~s({"setupComplete":{}})
  @input ~s({"realtimeInput":{"audio":{"mimeType":"audio/pcm;rate=16000","data":"AAEC/w=="}}})
  @output ~s({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AwQFBg=="}}]}}})

  setup do
    parent = self()

    provider = fn conn, _ ->
      send(parent, {:dial, conn.request_path, conn.query_string, conn.req_headers})
      WebSockAdapter.upgrade(conn, __MODULE__, parent, [])
    end

    server =
      start_supervised!({Bandit, plug: provider, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:dodo_router, :gpt_live_url, "ws://127.0.0.1:#{port}/v1/live/sessions")
    on_exit(fn -> Application.delete_env(:dodo_router, :gpt_live_url) end)

    Application.put_env(
      :dodo_router,
      :duplex_url,
      "ws://127.0.0.1:#{port}/v1beta/interactions/live"
    )

    on_exit(fn -> Application.delete_env(:dodo_router, :duplex_url) end)
    old_openai = Application.fetch_env(:dodo_router, :openai_realtime_url)
    Application.put_env(:dodo_router, :openai_realtime_url, "ws://127.0.0.1:#{port}/v1/realtime")

    on_exit(fn ->
      case old_openai do
        {:ok, value} -> Application.put_env(:dodo_router, :openai_realtime_url, value)
        :error -> Application.delete_env(:dodo_router, :openai_realtime_url)
      end
    end)

    previous = Application.fetch_env(:dodo_router, :gemini_live_url)
    Application.put_env(:dodo_router, :gemini_live_url, "ws://127.0.0.1:#{port}" <> @path)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:dodo_router, :gemini_live_url, value)
        :error -> Application.delete_env(:dodo_router, :gemini_live_url)
      end
    end)

    user = AccountsFixtures.user_fixture()
    {router, router_key} = RoutersFixtures.router_fixture(user)
    port = DodoRouterWeb.Endpoint.config(:http) |> Keyword.fetch!(:port)
    url = "ws://127.0.0.1:#{port}/r/#{router.slug}" <> @path
    principal = Principal.from_oauth(%{scope: ["logs:read", "logs:read_bodies"]}, user)
    %{user: user, principal: principal, router: router, router_key: router_key, url: url}
  end

  for {label, frame, expected} <- [
        {"closed", :close, %{"reason" => "provider_closed", "close_code" => 1008}},
        {"exhausted OpenAI credits",
         %{
           type: "error",
           error: %{
             code: "credit_balance_exhausted",
             type: "invalid_request_error",
             param: nil,
             message: "private billing details"
           }
         },
         %{
           "reason" => "provider_error",
           "provider_code" => "credit_balance_exhausted",
           "provider_type" => "invalid_request_error"
         }},
        {"full rejection",
         %{
           type: "error",
           error: %{
             code: "invalid_value",
             type: "invalid_request_error",
             status: "INVALID_ARGUMENT",
             param: "session.audio.format.rate",
             message: "private"
           }
         },
         %{
           "reason" => "provider_error",
           "provider_code" => "invalid_value",
           "provider_type" => "invalid_request_error",
           "provider_status" => "INVALID_ARGUMENT",
           "provider_param" => "session.audio.format.rate"
         }},
        {"type only",
         %{type: "error", error: %{type: "invalid_request_error", message: "private"}},
         %{
           "reason" => "provider_error",
           "provider_type" => "invalid_request_error",
           "provider_code_state" => "absent"
         }},
        {"rejected",
         %{type: "error", error: %{code: "invalid_request_error", message: "private"}},
         %{"reason" => "provider_error", "provider_code" => "invalid_request_error"}},
        {"fault", %{type: "error", error: %{code: "server_error"}},
         %{"reason" => "provider_error", "provider_code" => "server_error"}},
        {"unknown",
         %{
           type: "error",
           error: %{
             code: "private",
             message: "private",
             param: "session.private",
             type: "invalid_request_error"
           }
         },
         %{
           "reason" => "provider_error",
           "provider_type" => "invalid_request_error",
           "provider_code_state" => "unlisted"
         }}
      ] do
    test "GPT-Live before setupComplete: #{label}", ctx do
      add_step(ctx, "gpt-live-1.2", "key", "openai")
      DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

      {:ok, c} =
        RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

      c = send_json(c, %{setup: %{}})
      assert_receive {:upstream_frame, pid, :text, _}, 2000

      case unquote(Macro.escape(frame)) do
        :close -> send(pid, {:reject_setup, "private"})
        event -> reply(pid, event)
      end

      assert {_, [{:close, 1011, _}]} = receive_frames(c, :close)
      assert_receive {:log_created, log}, 2000
      failure = Map.put(unquote(Macro.escape(expected)), "stage", "provider_ack")
      assert_voice_failure(ctx, log, failure, "unavailable")
    end
  end

  for {label, event, expected} <- [
        {"model", %{type: "error", error: %{code: "model_not_found", message: "private"}},
         %{"reason" => "provider_error", "provider_code" => "model_not_found"}},
        {"provider", %{type: "error", error: %{code: "server_error"}},
         %{"reason" => "provider_error", "provider_code" => "server_error"}},
        {"delegation", %{type: "response.event", event: %{type: "response.failed"}},
         %{"reason" => "delegation_failed"}}
      ] do
    test "GPT-Live final billing preserves the #{label} failure", ctx do
      add_step(ctx, "gpt-live-1.2", "key", "openai")
      DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

      {:ok, c} =
        RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

      c = send_json(c, %{setup: %{}})
      assert_receive {:upstream_frame, pid, :text, _}, 2000
      reply(pid, %{type: "session.started"})
      {c, _} = read_json(c, "setupComplete")
      c = send_json(c, Jason.decode!(@input))
      assert_receive {:upstream_frame, ^pid, :text, _}, 2000
      reply(pid, unquote(Macro.escape(event)))
      assert_receive {:upstream_frame, ^pid, :text, close}, 2000
      assert %{"type" => "session.close"} = Jason.decode!(close)
      reply(pid, %{type: "session.closed", usage: %{seconds: 0}})
      assert {_, [{:close, 1011, _}]} = receive_frames(c, :close)
      assert_receive {:log_created, log}, 2000

      assert %{"status" => "failed", "usage" => %{"finalized" => true, "seconds" => 0}} =
               Jason.decode!(log.response_body)

      failure = Map.put(unquote(Macro.escape(expected)), "stage", "active_session")
      assert_voice_failure(ctx, log, failure, "final")
    end
  end

  test "an error during disconnected shutdown survives a later usage receipt", ctx do
    add_step(ctx, "gpt-live-1.2", "key", "openai")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    c = send_json(c, %{setup: %{}})
    assert_receive {:upstream_frame, pid, :text, _}, 2000
    reply(pid, %{type: "session.started"})
    {c, _} = read_json(c, "setupComplete")
    c = send_json(c, %{dodoEnd: true})
    assert_receive {:upstream_frame, ^pid, :text, _}, 2000
    RealtimeConnection.close(c)

    Process.send_after(
      pid,
      {:reply,
       {:text,
        Jason.encode!(%{type: "error", error: %{code: "server_error", message: "private"}})}},
      100
    )

    Process.send_after(
      pid,
      {:reply, {:text, Jason.encode!(%{type: "session.closed", usage: %{seconds: 3}})}},
      150
    )

    assert_receive {:log_created, log}, 2000

    assert_voice_failure(
      ctx,
      log,
      %{"stage" => "shutdown", "reason" => "provider_error", "provider_code" => "server_error"},
      "final"
    )

    assert Jason.decode!(log.response_body)["dodoEnded"] == %{
             "outcome" => "error",
             "usage" => "final"
           }
  end

  test "Duplex failure before the first input is recorded even with no final usage", ctx do
    add_step(ctx, "gemini-live-duplex-1", "key")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    c = send_json(c, %{setup: %{}})
    assert_receive {:upstream_frame, pid, :text, _}, 2000
    reply(pid, %{event_type: "interaction.created", interaction_id: "abc"})
    {c, _} = read_json(c, "setupComplete")
    reply(pid, %{event_type: "error", error: %{status: "RESOURCE_EXHAUSTED", message: "private"}})
    assert_receive {:upstream_frame, ^pid, :text, _}, 2000
    reply(pid, %{event_type: "interaction.completed"})
    assert {_, [{:close, 1011, _}]} = receive_frames(c, :close)
    assert_receive {:log_created, log}, 2000

    assert_voice_failure(
      ctx,
      log,
      %{
        "stage" => "active_session",
        "reason" => "provider_error",
        "provider_status" => "RESOURCE_EXHAUSTED",
        "provider_code_state" => "absent"
      },
      "unavailable"
    )
  end

  defp assert_voice_failure(ctx, log, failure, usage) do
    failure =
      if failure["provider_code"],
        do: Map.put(failure, "provider_code_state", "reported"),
        else: failure

    row = Repo.get!(RequestLog, log.id)
    assert row.status == "error"
    assert [%{"voice_failure" => ^failure, "status" => "error"}] = row.attempted_steps
    refute inspect({row.attempted_steps, row.response_body}) =~ "private"
    principal = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)

    assert {:ok, detail, %{returned_bodies: false}} =
             Tools.call(principal, "get_log", %{"id" => log.id})

    assert {:ok, %{logs: [summary]}, _} = Tools.call(principal, "list_logs", %{})
    assert detail.voice == summary.voice

    assert detail.voice == %{
             outcome: "error",
             usage: usage,
             failures: [Map.put(failure, "attempt", 1)]
           }

    assert %{withheld: _} = detail.response_body
    refute Map.has_key?(detail, :attempted_steps)
  end

  test "Duplex ignores startup noise in the timeline and records binary usage on disconnect",
       ctx do
    add_step(ctx, "gemini-live-duplex-1", "d-key")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    c = send_json(c, %{setup: %{}})
    assert_receive {:upstream_frame, pid, :text, _}, 2000
    reply(pid, %{event_type: "interaction.created", interaction_id: "abc"})
    {c, _} = read_json(c, "setupComplete")
    reply(pid, %{event_type: "output.audio.append", data: Base.encode64(<<9, 0>>)})
    reply(pid, %{event_type: "output.transcript.delta", source: "user", text: "Hi"})
    reply(pid, %{event_type: "output.audio.append", data: "AwQFBg=="})
    {c, _} = read_json(c, "turnComplete")
    assert_receive {:log_created, turn}, 2000
    RealtimeConnection.close(c)
    assert_receive {:upstream_frame, ^pid, :text, _}, 2000

    send(
      pid,
      {:reply,
       {:binary,
        Jason.encode!(%{event_type: "interaction.completed", usage: %{total_audio_seconds: 7}})}}
    )

    assert_receive {:log_created, final}, 2500
    assert [%{"type" => "session_closed"}] = Jason.decode!(final.response_body)["timeline"]

    assert Jason.decode!(final.response_body)["usageMetadata"]["cumulativeUsage"][
             "totalAudioSeconds"
           ] == 7

    assert Enum.map(Jason.decode!(turn.response_body)["timeline"], & &1["type"]) == [
             "input_transcript",
             "first_reply_audio",
             "turn_completed"
           ]
  end

  for {model, provider, setup_event, audio, complete} <- [
        {"gemini-live-duplex-1", "google",
         %{event_type: "interaction.created", interaction_id: "abc"},
         %{event_type: "output.audio.append", data: "AwQFBg=="},
         %{event_type: "interaction.completed", usage: %{total_audio_seconds: 7}}},
        {"gpt-live-1.2", "openai", %{type: "session.started"},
         %{type: "session.output_audio.delta", delta: "AwQFBg=="},
         %{type: "session.closed", usage: %{seconds: 7}}}
      ] do
    test "#{model} drains pending audio before closing on dodoEnd", ctx do
      add_step(ctx, unquote(model), "key", unquote(provider))
      DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

      {:ok, c} =
        RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

      c = send_json(c, %{setup: %{}})
      assert_receive {:upstream_frame, pid, :text, _}, 2000
      reply(pid, unquote(Macro.escape(setup_event)))
      {c, _} = read_json(c, "setupComplete")
      c = send_json(c, %{dodoEnd: true})
      assert_receive {:upstream_frame, ^pid, :text, _}, 2000
      reply(pid, unquote(Macro.escape(audio)))
      reply(pid, unquote(Macro.escape(complete)))
      {_, frames} = receive_frames(c, :close)
      assert [{:text, data}, {:text, ended}, {:close, 1000, _}] = frames

      assert %{"dodoEnded" => %{"outcome" => "completed", "usage" => "final"} = result} =
               Jason.decode!(ended)

      assert Jason.decode!(data) == Jason.decode!(@output)
      assert_receive {:log_created, log}, 2000
      body = Jason.decode!(log.response_body)

      assert body["dodoEnded"] == result

      assert {:ok, %{voice: %{outcome: "completed", usage: "final", failures: []}}, _} =
               Tools.call(ctx.principal, "get_log", %{"id" => log.id})

      assert (body["usage"]["seconds"] ||
                body["usageMetadata"]["cumulativeUsage"]["totalAudioSeconds"]) == 7

      refute_received {:upstream_frame, ^pid, :text, _}
    end
  end

  for {name, events, outcome, usage, code} <- [
        {"bare close", [], "unconfirmed", "unavailable", 1000},
        {"cancelled", [%{event_type: "interaction.cancelled"}], "cancelled", "unavailable", 1000},
        {"completed with interim duration only",
         [
           %{event_type: "interaction.status_update", usage: %{total_audio_seconds: 4}},
           %{event_type: "interaction.completed"}
         ], "completed", "provisional", 1000},
        {"error", [%{event_type: "error"}], "error", "unavailable", 1011}
      ] do
    test "dodoEnd distinguishes #{name} after audio and before the close", ctx do
      add_step(ctx, "gemini-live-duplex-1", "d-key")
      DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

      {:ok, c} =
        RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

      c = send_json(c, %{setup: %{}})
      assert_receive {:upstream_frame, pid, :text, _}, 2000
      reply(pid, %{event_type: "interaction.created", interaction_id: "abc"})
      {c, _} = read_json(c, "setupComplete")
      c = c |> send_json(%{dodoEnd: true}) |> send_json(%{dodoEnd: true})
      assert_receive {:upstream_frame, ^pid, :text, _}, 2000

      events = [
        %{event_type: "output.audio.append", data: "AwQFBg=="} | unquote(Macro.escape(events))
      ]

      send(pid, {:finish, Enum.map(events, &{:text, Jason.encode!(&1)})})
      {_, frames} = receive_frames(c, :close)
      assert [{:text, audio}, {:text, ended}, {:close, unquote(code), _}] = frames
      assert Jason.decode!(audio) == Jason.decode!(@output)

      assert %{
               "dodoEnded" => %{"outcome" => unquote(outcome), "usage" => unquote(usage)} = result
             } = Jason.decode!(ended)

      assert_receive {:log_created, log}, 2000
      assert Jason.decode!(log.response_body)["dodoEnded"] == result
      refute_received {:upstream_frame, ^pid, :text, _}
    end
  end

  test "timeout gives an explicit end result even when the last usage was provisional" do
    state = %{
      end_deadline: 0,
      target: %{opcode: :binary, bridge: %DodoRouter.Proxy.GPTLive{seconds: 2}}
    }

    assert {:stop, :normal, {1011, _}, [{:binary, bytes}], _} =
             DodoRouterWeb.GeminiLiveSocket.handle_info(:voice_end_timeout, state)

    assert Jason.decode!(bytes) == %{
             "dodoEnded" => %{"outcome" => "timeout", "usage" => "provisional"}
           }
  end

  test "client disconnect during explicit shutdown still collects final billing once", ctx do
    add_step(ctx, "gemini-live-duplex-1", "d-key")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    c = send_json(c, %{setup: %{}})
    assert_receive {:upstream_frame, pid, :text, _}, 2000
    reply(pid, %{event_type: "interaction.created", interaction_id: "abc"})
    {c, _} = read_json(c, "setupComplete")
    c = send_json(c, %{dodoEnd: true})
    assert_receive {:upstream_frame, ^pid, :text, _}, 2000
    RealtimeConnection.close(c)

    Process.send_after(
      pid,
      {:reply,
       {:text,
        Jason.encode!(%{event_type: "interaction.completed", usage: %{total_audio_seconds: 2}})}},
      100
    )

    assert_receive {:log_created, final}, 2000

    assert Jason.decode!(final.response_body)["dodoEnded"] == %{
             "outcome" => "completed",
             "usage" => "final"
           }

    assert Jason.decode!(final.response_body)["usageMetadata"]["cumulativeUsage"][
             "totalAudioSeconds"
           ] == 2

    refute_received {:upstream_frame, ^pid, :text, _}
  end

  test "Duplex detaches, pins reconnect to the original session and completes explicitly", ctx do
    add_step(ctx, "gemini-live-duplex-1", "d-key")
    headers = [{"authorization", "Bearer " <> ctx.router_key}, {"x-session-id", "learn"}]
    {:ok, c} = RealtimeConnection.connect(ctx.url, headers)
    c = send_json(c, %{setup: %{sessionResumption: %{}}})
    assert_receive {:upstream_frame, pid, :text, create}, 2000
    assert Jason.decode!(create)["event_type"] == "interaction.create"
    reply(pid, %{event_type: "interaction.created", interaction_id: "private-id"})
    {c, events} = read_json(c, "newHandle")
    refute Jason.encode!(events) =~ "private-id"
    handle = List.last(events)["sessionResumptionUpdate"]["newHandle"]
    RealtimeConnection.close(c)
    assert_receive {:upstream_frame, ^pid, :text, detach}, 2000
    assert Jason.decode!(detach)["event_type"] == "interaction.disconnect"
    {:ok, next} = RealtimeConnection.connect(ctx.url, headers)
    next = send_json(next, %{setup: %{sessionResumption: %{handle: handle}}})
    assert_receive {:upstream_frame, pid2, :text, connect}, 2000

    assert Jason.decode!(connect) == %{
             "event_type" => "interaction.connect",
             "id" => "private-id"
           }

    reply(pid2, %{event_type: "interaction.connected"})
    {next, events} = read_json(next, "newHandle")
    assert Jason.encode!(events) =~ "native_resumed"
    next = send_json(next, %{dodoEnd: true})
    assert_receive {:upstream_frame, ^pid2, :text, complete}, 2000
    assert Jason.decode!(complete)["event_type"] == "interaction.complete"
    reply(pid2, %{event_type: "interaction.completed"})
    RealtimeConnection.close(next)
  end

  test "restore requires an encrypted checkpoint bound to this conversation, before dialing",
       ctx do
    add_step(ctx, "gemini-live-1", "key")
    headers = [{"authorization", "Bearer " <> ctx.router_key}, {"x-session-id", "lesson"}]
    {:ok, c} = RealtimeConnection.connect(ctx.url, headers)
    c = send_json(c, %{setup: %{dodoContinuity: %{mode: "checkpoint"}}})
    assert_receive {:upstream_frame, pid, :text, create}, 2000
    refute create =~ "dodoContinuity"
    reply(pid, %{setupComplete: %{}})

    reply(pid, %{
      serverContent: %{
        inputTranscription: %{text: "Teach me"},
        outputTranscription: %{text: "Spoon"},
        turnComplete: true
      }
    })

    {c, events} = read_json(c, "checkpoint")
    token = List.last(events)["dodoContinuity"]["checkpoint"]
    assert is_binary(token)
    refute token =~ "Spoon"
    RealtimeConnection.close(c)
    restore = %{setup: %{dodoContinuity: %{mode: "restore", checkpoint: token}}}
    {:ok, bad} = RealtimeConnection.connect(ctx.url, [hd(headers), {"x-session-id", "other"}])
    bad = send_json(bad, restore)
    assert {:ok, _, [{:close, 1008, _}]} = RealtimeConnection.recv(bad, 2000)
    refute_receive {:upstream_frame, _, _, _}, 50
    RealtimeConnection.close(bad)
    {:ok, next} = RealtimeConnection.connect(ctx.url, headers)
    next = send_json(next, restore)
    assert_receive {:upstream_frame, pid2, :text, setup}, 2000
    refute setup =~ token
    assert Jason.decode!(setup)["setup"]["historyConfig"]["initialHistoryInClientContent"]
    reply(pid2, %{setupComplete: %{}})
    assert_receive {:upstream_frame, ^pid2, :text, history}, 2000
    assert history =~ "Spoon"
    {next, _} = read_json(next, "context_sent")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)
    reply(pid2, %{serverContent: %{outputTranscription: %{text: "Hi"}, turnComplete: true}})
    assert_receive {:log_created, log}, 2000

    assert Jason.decode!(log.response_body)["continuity"] == %{
             "status" => "context_sent",
             "turns" => 1
           }

    refute inspect(log) =~ token
    refute inspect(log) =~ "Spoon"
    RealtimeConnection.close(next)
  end

  test "Realtime seeds both prior speakers before returning ready and never leaks the token",
       ctx do
    add_step(ctx, "gpt-realtime-2.1", "sk-test", "openai")

    token =
      Phoenix.Token.encrypt(
        DodoRouterWeb.Endpoint,
        "voice-transcript-checkpoint-v1",
        {{ctx.router.id, "lesson", nil}, [%{"input" => "Teach", "output" => "Spoon"}]}
      )

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [
        {"authorization", "Bearer " <> ctx.router_key},
        {"x-session-id", "lesson"}
      ])

    c = send_json(c, %{setup: %{dodoContinuity: %{mode: "restore", checkpoint: token}}})
    assert_receive {:upstream_frame, pid, :text, json}, 2000
    refute json =~ token
    reply(pid, %{type: "session.updated"})

    for {role, text} <- [{"user", "Teach"}, {"assistant", "Spoon"}] do
      assert_receive {:upstream_frame, ^pid, :text, history}, 2000

      assert %{
               "type" => "conversation.item.create",
               "item" => %{"role" => ^role, "content" => [%{"text" => ^text}]}
             } = Jason.decode!(history)
    end

    {c, _} = read_json(c, "context_sent")
    RealtimeConnection.close(c)
  end

  test "Duplex uses Live Interactions with audio, overlapping captions and matching tool IDs",
       ctx do
    add_step(ctx, "gemini-live-duplex-1", "google-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, c} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    c =
      send_json(c, %{
        setup: %{model: "models/default", tools: [%{functionDeclarations: [%{name: "lookup"}]}]}
      })

    assert_receive {:dial, "/v1beta/interactions/live", "", headers}, 2000
    assert {"x-goog-api-key", "google-secret"} in headers
    refute inspect(headers) =~ ctx.router_key
    assert_receive {:upstream_frame, pid, :text, json}, 2000

    assert %{
             "event_type" => "interaction.create",
             "model" => "gemini-live-duplex-1",
             "store" => false,
             "tools" => [%{"name" => "lookup"}]
           } = Jason.decode!(json)

    reply(pid, %{event_type: "interaction.created", interaction_id: "abc"})
    {c, _} = read_json(c, "setupComplete")
    c = send_json(c, Jason.decode!(@input))
    assert_receive {:upstream_frame, ^pid, :text, audio}, 2000
    assert %{"event_type" => "input.audio.append", "data" => "AAEC/w=="} = Jason.decode!(audio)
    reply(pid, %{event_type: "function_call", name: "lookup", call_id: "c1", arguments: %{}})
    {c, _} = read_json(c, "toolCall")

    c =
      send_json(c, %{
        toolResponse: %{functionResponses: [%{id: "c1", name: "lookup", response: %{ok: true}}]}
      })

    assert_receive {:upstream_frame, ^pid, :text, result}, 2000

    assert %{"event_type" => "function_result", "call_id" => "c1", "name" => "lookup"} =
             Jason.decode!(result)

    for source <- ["user", "model"],
        do:
          reply(pid, %{
            event_type: "output.transcript.start",
            source: source,
            transcript_id: source
          })

    for source <- ["user", "model"],
        do:
          reply(pid, %{event_type: "output.transcript.delta", transcript_id: source, text: source})

    reply(pid, %{event_type: "output.audio.append", data: "AwQFBg=="})
    {c, events} = read_json(c, "turnComplete")
    assert Enum.any?(events, &(&1["serverContent"]["inputTranscription"]["text"] == "user"))
    assert Enum.any?(events, &(&1["serverContent"]["outputTranscription"]["text"] == "model"))
    assert Jason.decode!(@output) in events
    assert_receive {:log_created, %{final_model: "gemini-live-duplex-1"}}, 2000
    RealtimeConnection.close(c)
    assert_receive {:upstream_frame, ^pid, :text, finish}, 2000
    assert Jason.decode!(finish)["event_type"] == "interaction.complete"
  end

  test "SDK query authentication, setup fallback, binary audio and turn accounting reach MCP",
       ctx do
    add_step(ctx, @primary, "primary-provider-secret")
    add_step(ctx, @backup, "backup-provider-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)
    session = "voice-session-7"
    headers = [{"x-session-id", session}, {"x-dodo-user-id", "listener"}, {"x-trace-id", "abc"}]

    {:ok, client} = RealtimeConnection.connect(ctx.url <> "?key=" <> ctx.router_key, headers)

    setup = %{
      "model" => "models/other-model",
      "tools" => [
        %{
          "functionDeclarations" => [%{"name" => "lookup", "parameters" => %{"type" => "OBJECT"}}]
        }
      ],
      "tool_config" => %{"functionCallingConfig" => %{"mode" => "AUTO"}},
      "generationConfig" => %{"responseModalities" => ["AUDIO"]},
      "system_instruction" => %{
        "parts" => [
          %{"text" => "Repeat what you hear"},
          %{"text" => "Keep the original language.\nPreserve punctuation."}
        ]
      }
    }

    {:ok, client} =
      RealtimeConnection.send_frame(client, {:binary, Jason.encode!(%{"setup" => setup})})

    primary = assert_provider_setup(setup, @primary, "primary-provider-secret", ctx.router_key)
    send(primary, {:reject_setup, "model unavailable"})
    backup = assert_provider_setup(setup, @backup, "backup-provider-secret", ctx.router_key)
    Phoenix.PubSub.subscribe(DodoRouter.PubSub, DodoRouter.Activity.voice_topic(ctx.router.id))
    assert [] == DodoRouter.Activity.connected_voice([ctx.router.id])
    send(backup, {:reply, {:binary, @setup_complete}})
    {client, [{:binary, @setup_complete}]} = receive_frames(client, :setup)

    assert_receive {:voice_changed, ^session}, 1000

    assert [%{session_id: ^session, final_model: @backup}] =
             DodoRouter.Activity.connected_voice([ctx.router.id])

    refute_received {:log_pending, _}
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @input})
    assert_receive {:upstream_frame, ^backup, :text, @input}, 2_000

    assert_receive {:log_pending,
                    %{
                      request_id: request_id,
                      call_type: "realtime",
                      session_id: ^session,
                      final_model: @backup
                    }},
                   1_000

    assert [%{request_id: ^request_id}] = DodoRouter.Activity.list_pending([ctx.router.id])

    # Google can attach usage to a separate event, before the logical end of a turn.
    usage =
      Jason.encode!(%{
        "usageMetadata" => %{
          "promptTokenCount" => 6,
          "responseTokenCount" => 3,
          "totalTokenCount" => 9,
          "promptTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 6}],
          "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 3}]
        }
      })

    # Another turn reports zero output and uses protobuf's native snake_case names.
    next_turn =
      Jason.encode!(%{
        "server_content" => %{"turn_complete" => true},
        "usage_metadata" => %{
          "prompt_token_count" => 11,
          "response_token_count" => 0,
          "total_token_count" => 11
        }
      })

    # The client did not request transcription. Retain just the transcript
    # fragments that arrive, even when Google attaches one to the final frame.
    input_fragment = ~s({"serverContent":{"inputTranscription":{"text":"What "}}})

    send(backup, {:reply, {:text, input_fragment}})
    {client, [{:text, ^input_fragment}]} = receive_frames(client, {:frame, input_fragment})

    context_text = "Meeting ends at 15:00\nremaining_ms=800"

    context_frame =
      Jason.encode!(%{
        "clientContent" => %{
          "turnComplete" => false,
          "turns" => [
            %{
              "role" => "user",
              "parts" => [
                %{"text" => context_text},
                %{"inlineData" => %{"mimeType" => "image/png", "data" => "PrivateImageBytes"}}
              ]
            }
          ]
        }
      })

    {:ok, client} = RealtimeConnection.send_frame(client, {:binary, context_frame})
    assert_receive {:upstream_frame, ^backup, :binary, ^context_frame}, 2_000

    send(backup, {:reply, {:binary, @output}})
    {client, [{:binary, @output}]} = receive_frames(client, {:frame, @output})

    call =
      ~s({"toolCall":{"functionCalls":[{"id":"c1","name":"lookup","args":{"time_zone":"UTC"}}]}})

    send(backup, {:reply, {:text, call}})
    {client, [{:text, ^call}]} = receive_frames(client, {:frame, call})

    result =
      ~s({"tool_response":{"function_responses":[{"id":"c1","name":"lookup","response":{"hour":12},"parts":[{"inlineData":{"data":"PrivateImageBytes"}}]}]}})

    {:ok, client} = RealtimeConnection.send_frame(client, {:text, result})
    assert_receive {:upstream_frame, ^backup, :text, ^result}, 2_000
    cancel = ~s({"tool_call_cancellation":{"ids":["c2"]}})
    send(backup, {:reply, {:binary, cancel}})
    {client, [{:binary, ^cancel}]} = receive_frames(client, {:frame, cancel})

    followup = ~s({"realtime_input":{"text":"Meeting extended"}})
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, followup})
    assert_receive {:upstream_frame, ^backup, :text, ^followup}, 2_000

    both_sides =
      ~s({"server_content":{"input_transcription":{"text":"time?"},"output_transcription":{"text":"It's "}}})

    finish = ~s({"serverContent":{"outputTranscription":{"text":"noon."},"turnComplete":true}})

    frames = [
      {:binary, @output},
      {:binary, both_sides},
      {:text, usage},
      {:text, finish},
      {:binary, next_turn}
    ]

    send(backup, {:finish, frames})
    {client, received} = receive_frames(client, :close)
    assert received == frames ++ [{:close, 1000, "finished"}]
    RealtimeConnection.close(client)

    assert {:ok, %{total: 2, logs: logs}, _} =
             Tools.call(ctx.principal, "list_logs", %{"session_id" => session})

    assert Repo.aggregate(DodoRouter.Logs.VoiceClip, :count) == 0

    assert %{total_tokens: 9, tools_invoked: ["lookup"]} =
             Repo.get_by!(RequestLog, request_id: request_id)

    assert DodoRouter.Activity.list_pending([ctx.router.id]) == []

    assert Enum.sort(Enum.map(logs, &{&1.prompt_tokens, &1.completion_tokens, &1.total_tokens})) ==
             [{6, 3, 9}, {11, 0, 11}]

    for summary <- logs do
      assert summary.status == "fallback"
      assert summary.provider == "google"
      assert summary.model == @backup
      assert summary.call_type == "realtime"
      assert summary.end_user_id == "listener"
      assert summary.not_evaluable_because == "realtime_session"

      assert {:ok, detail, %{returned_bodies: true}} =
               Tools.call(ctx.principal, "get_log", %{"id" => summary.id})

      assert detail.request_body == %{
               "setup" => %{
                 "generationConfig" => setup["generationConfig"],
                 "systemInstruction" => setup["system_instruction"],
                 "tools" => setup["tools"],
                 "toolConfig" => setup["tool_config"]
               }
             }

      timing = detail.response_body["stream_timing"]
      assert %{"frames" => rows, "dropped" => 0} = timing
      frames = Enum.map(rows, &Map.new(Enum.zip(timing["columns"], &1)))

      for frame <- frames do
        assert is_integer(frame["arrival_us"])
        assert frame["dispatch_us"] >= frame["arrival_us"]
        assert is_integer(frame["sent_us"]) and frame["sent_us"] >= frame["dispatch_us"]
        assert is_integer(frame["pending_bytes"])
        assert is_integer(frame["queue_in"]) and is_integer(frame["queue_out"])
        assert frame["send"] == "ok"
      end

      refute Jason.encode!(timing) =~ ~r/AwQFBg|lookup|noon|What time/
      assert List.last(frames)["complete"]

      if summary.prompt_tokens == 6 do
        assert length(frames) == 8
        assert Enum.map(Enum.filter(frames, &(&1["audio_us"] > 0)), & &1["audio_us"]) == [83, 83]
        assert List.last(frames)["output_transcript"]
      else
        assert length(frames) == 1
      end

      if summary.prompt_tokens == 6 do
        assert detail.response_body["transcript"] == %{
                 "input" => "What time?",
                 "output" => "It's noon."
               }

        assert detail.response_body["usageMetadata"]["totalTokenCount"] == 9

        timeline = detail.response_body["timeline"]

        assert [
                 %{"type" => "input_transcript", "text" => "What "},
                 %{
                   "type" => "text_forwarded",
                   "source" => "clientContent",
                   "turn_complete" => false,
                   "text" => ^context_text
                 },
                 %{"type" => "first_reply_audio"},
                 %{
                   "type" => "tool_call",
                   "id" => "c1",
                   "name" => "lookup",
                   "args" => %{"time_zone" => "UTC"}
                 },
                 %{
                   "type" => "tool_response",
                   "id" => "c1",
                   "name" => "lookup",
                   "response" => %{"hour" => 12}
                 },
                 %{"type" => "tool_call_cancellation", "id" => "c2"},
                 %{
                   "type" => "text_forwarded",
                   "source" => "realtimeInput",
                   "text" => "Meeting extended"
                 },
                 %{"type" => "input_transcript", "text" => "time?"},
                 %{"type" => "output_transcript", "text" => "It's noon."},
                 %{"type" => "turn_completed"}
               ] = timeline

        assert [0 | _] = offsets = Enum.map(timeline, &Map.fetch!(&1, "offset_ms"))
        assert Enum.all?(offsets, &is_integer/1)
        assert Enum.sort(offsets) == offsets

        for event <- timeline do
          assert {:ok, _timestamp, 0} = DateTime.from_iso8601(event["at"])
        end
      else
        refute Map.has_key?(detail.response_body, "transcript")

        assert [%{"type" => "turn_completed", "offset_ms" => 0}] =
                 detail.response_body["timeline"]
      end

      metadata_only = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)

      assert {:ok, %{request_body: %{withheld: _}, response_body: %{withheld: _}},
              %{returned_bodies: false}} =
               Tools.call(metadata_only, "get_log", %{"id" => summary.id})

      row = Repo.get!(RequestLog, summary.id)
      assert [%{"status" => "error"}, %{"status" => "success"}] = row.attempted_steps

      stored =
        Jason.encode!([
          detail.request_body,
          detail.response_body,
          row.attempted_steps,
          row.fidelity_changes,
          row.request_headers
        ])

      for secret <- [
            ctx.router_key,
            "primary-provider-secret",
            "backup-provider-secret",
            "PrivateImageBytes",
            "AAEC/w==",
            "AwQFBg=="
          ] do
        refute stored =~ secret
      end
    end
  end

  test "Gemini 4 Live keeps intermediate speech and background reasoning in one log", ctx do
    add_step(ctx, "gemini-4-live", "provider-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    headers = [
      {"x-goog-api-key", ctx.router_key},
      {"x-trace-id", "abc"},
      {"x-dodo-span-id", "live-span"},
      {"x-dodo-capture-audio", "both"}
    ]

    {:ok, client} = RealtimeConnection.connect(ctx.url, headers)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, ~s({"setup":{}})})
    provider = assert_provider_setup(%{}, "gemini-4-live", "provider-secret", ctx.router_key)
    send(provider, {:reply, {:text, @setup_complete}})
    {client, _} = receive_frames(client, :setup)
    {:ok, client} = RealtimeConnection.send_frame(client, {:binary, @input})
    assert_receive {:upstream_frame, ^provider, :binary, @input}, 2_000

    frames = [
      {:binary, @output},
      {:text,
       ~s({"serverContent":{"turnComplete":true,"interactionStatus":"IN_PROGRESS","outputTranscription":{"text":"Checking."}}})},
      {:binary, @output},
      {:text, ~s({"server_content":{"output_transcription":{"text":"Done."}}})},
      {:text, ~s({"server_content":{"interaction_status":"IDLE"}})}
    ]

    send(provider, {:finish, frames})
    {client, received} = receive_frames(client, :close)
    assert received == frames ++ [{:close, 1000, "finished"}]
    RealtimeConnection.close(client)
    assert_receive {:log_created, log}, 1000
    assert Jason.decode!(log.response_body)["transcript"]["output"] == "Checking. Done."
    assert Repo.aggregate(RequestLog, :count) == 1
  end

  test "explicit capture saves both PCM streams only on the matching turn, outside MCP and the upstream handshake",
       ctx do
    add_step(ctx, @primary, "provider-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    headers = [
      {"x-goog-api-key", ctx.router_key},
      {"x-trace-id", "abc"},
      {"x-dodo-span-id", "live-span"},
      {"x-dodo-capture-audio", "both"}
    ]

    {:ok, client} = RealtimeConnection.connect(ctx.url, headers)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, ~s({"setup":{}})})
    provider = assert_provider_setup(%{}, @primary, "provider-secret", ctx.router_key)
    send(provider, {:reply, {:text, @setup_complete}})
    {client, _} = receive_frames(client, :setup)
    {:ok, client} = RealtimeConnection.send_frame(client, {:binary, @input})
    assert_receive {:upstream_frame, ^provider, :binary, @input}, 2_000
    finish = ~s({"server_content":{"turn_complete":true,"interrupted":true}})
    next = ~s({"serverContent":{"turnComplete":true}})
    frames = [{:binary, @output}, {:text, @output}, {:binary, finish}, {:text, next}]
    send(provider, {:finish, frames})
    {client, received} = receive_frames(client, :close)
    assert received == frames ++ [{:close, 1000, "finished"}]
    RealtimeConnection.close(client)
    assert_receive {:log_created, first}, 1000
    assert_receive {:log_created, second}, 1000

    assert {:ok, detail, %{returned_bodies: true}} =
             Tools.call(ctx.principal, "get_log", %{"id" => first.id})

    assert detail.response_body["audio_capture"] == %{"input" => "saved", "output" => "saved"}
    refute second.response_body =~ "audio_capture"
    refute Jason.encode!(detail) =~ "AAEC/w=="
    refute Jason.encode!(detail) =~ "AwQFBg=="
    clips = Repo.all(DodoRouter.Logs.VoiceClip)
    assert first.request_headers == Jason.encode!([["x-dodo-span-id", "live-span"]])
    assert Enum.all?(clips, &is_integer(&1.started_at_ms))
    assert length(clips) == 2
    assert Enum.all?(clips, &(&1.log_id == first.id))

    assert %{
             "input" => <<"RIFF", _::binary-size(40), 0, 1, 2, 255>>,
             "output" => <<"RIFF", _::binary-size(40), 3, 4, 5, 6, 3, 4, 5, 6>>
           } = Map.new(clips, &{&1.side, &1.wav})

    Repo.delete!(first)
    assert Repo.aggregate(DodoRouter.Logs.VoiceClip, :count) == 0
  end

  test "server-initiated and abandoned turns have independent pending lifetimes", ctx do
    add_step(ctx, @primary, "provider-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)
    headers = [{"x-goog-api-key", ctx.router_key}, {"x-trace-id", "abc"}]
    {:ok, client} = RealtimeConnection.connect(ctx.url, headers)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, ~s({"setup":{}})})
    provider = assert_provider_setup(%{}, @primary, "provider-secret", ctx.router_key)
    send(provider, {:reply, {:text, @setup_complete}})
    {client, _} = receive_frames(client, :setup)
    usage = ~s({"usageMetadata":{"totalTokenCount":5}})
    send(provider, {:reply, {:text, usage}})
    {client, _} = receive_frames(client, {:frame, usage})
    assert DodoRouter.Activity.list_pending([ctx.router.id]) == []

    text = ~s({"server_content":{"model_turn":{"parts":[{"text":"Hello"}]}}})
    send(provider, {:reply, {:text, text}})
    {client, _} = receive_frames(client, {:frame, text})
    assert_receive {:log_pending, %{request_id: first}}, 1_000

    finish = ~s({"serverContent":{"interrupted":true,"turnComplete":true}})
    send(provider, {:reply, {:text, finish}})
    {client, _} = receive_frames(client, {:frame, finish})
    assert_receive {:log_created, %{request_id: ^first}}, 1_000

    hint = ~s({"client_content":{"turn_complete":false,"turns":[{"parts":[{"text":"context"}]}]}})
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, hint})
    assert_receive {:log_pending, %{request_id: second} = pending}, 1_000
    assert first != second
    refute inspect(pending) =~ "context"
    RealtimeConnection.close(client)
    assert_receive {:log_pending_removed, %{request_id: ^second}}, 2_000
    assert DodoRouter.Activity.list_pending([ctx.router.id]) == []
    refute Repo.get_by(RequestLog, request_id: second)
  end

  test "accepts the Python SDK header and refuses audio sent before setup", ctx do
    add_step(ctx, @primary, "provider-secret")
    {:ok, client} = RealtimeConnection.connect(ctx.url, [{"x-goog-api-key", ctx.router_key}])
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @input})
    {client, frames} = receive_frames(client, :close)
    assert {:close, code, _} = List.last(frames)
    assert code != 1000
    refute_received {:dial, _, _, _}
    RealtimeConnection.close(client)
  end

  test "an interrupted turn retains a bounded UTF-8 prefix of the available speaker", ctx do
    add_step(ctx, @primary, "provider-secret")
    headers = [{"x-goog-api-key", ctx.router_key}, {"x-trace-id", "abc"}]
    {:ok, client} = RealtimeConnection.connect(ctx.url, headers)
    prefix = String.duplicate("a", 64 * 1024 - 1)
    setup = %{"systemInstruction" => %{"parts" => [%{"text" => prefix <> "🌍"}]}}
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, Jason.encode!(%{setup: setup})})
    provider = assert_provider_setup(setup, @primary, "provider-secret", ctx.router_key)

    frames = [
      {:text, @setup_complete},
      {:text, Jason.encode!(%{serverContent: %{inputTranscription: %{text: prefix}}})},
      {:text, ~s({"serverContent":{"inputTranscription":{"text":"🌍"},"interrupted":true}})},
      {:text, ~s({"serverContent":{"inputTranscription":{"text":"!"},"turnComplete":true}})}
    ]

    send(provider, {:finish, frames})
    {client, received} = receive_frames(client, :close)
    assert received == frames ++ [{:close, 1000, "finished"}]
    RealtimeConnection.close(client)

    assert {:ok, %{logs: [log]}, _} = Tools.call(ctx.principal, "list_logs", %{})
    assert {:ok, detail, _} = Tools.call(ctx.principal, "get_log", %{"id" => log.id})

    assert detail.request_body == %{
             "setup" => %{"systemInstruction" => %{"parts" => [%{"text" => prefix}]}}
           }

    assert detail.response_body["transcript"] == %{"input" => prefix}
    assert detail.response_body["status"] == "interrupted"

    assert Enum.sort(detail.truncation_flags) == [
             "gemini_system_instruction_truncated",
             "input_transcript_truncated",
             "timeline_truncated"
           ]

    assert List.last(detail.response_body["timeline"])["type"] == "turn_completed"
  end

  test "a resumed session returns to its original Google key and model", ctx do
    add_step(ctx, @primary, "primary-key")
    add_step(ctx, @backup, "backup-key")
    headers = [{"x-goog-api-key", ctx.router_key}, {"x-trace-id", "abc"}]
    setup = %{"sessionResumption" => %{}}

    {:ok, client} = RealtimeConnection.connect(ctx.url, headers)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, Jason.encode!(%{setup: setup})})
    primary = assert_provider_setup(setup, @primary, "primary-key", ctx.router_key)
    send(primary, {:reject_setup, "try another model"})
    backup = assert_provider_setup(setup, @backup, "backup-key", ctx.router_key)

    update = %{
      "sessionResumptionUpdate" => %{"resumable" => true, "newHandle" => "google-handle"}
    }

    send(backup, {:finish, [{:text, @setup_complete}, {:text, Jason.encode!(update)}]})

    {client, [{:text, @setup_complete}, {:text, data}, {:close, 1000, _}]} =
      receive_frames(client, :close)

    RealtimeConnection.close(client)
    token = Jason.decode!(data)["sessionResumptionUpdate"]["newHandle"]
    refute token == "google-handle"

    {:ok, resumed} = RealtimeConnection.connect(ctx.url, headers)
    new_setup = %{"sessionResumption" => %{"handle" => token}}

    {:ok, resumed} =
      RealtimeConnection.send_frame(resumed, {:text, Jason.encode!(%{setup: new_setup})})

    provider_setup = %{"sessionResumption" => %{"handle" => "google-handle"}}
    backup = assert_provider_setup(provider_setup, @backup, "backup-key", ctx.router_key)
    turn = ~s({"serverContent":{"turnComplete":true}})
    send(backup, {:finish, [{:text, @setup_complete}, {:text, turn}]})

    {resumed, [{:text, @setup_complete}, {:text, ^turn}, {:close, 1000, _}]} =
      receive_frames(resumed, :close)

    RealtimeConnection.close(resumed)

    assert {:ok, %{logs: [log]}, _} = Tools.call(ctx.principal, "list_logs", %{})
    assert {:ok, detail, _} = Tools.call(ctx.principal, "get_log", %{"id" => log.id})
    assert detail.request_body == %{"setup" => %{}}
  end

  defp assert_provider_setup(original, model, key, router_key) do
    assert_receive {:dial, @path, "", headers}, 2_000
    assert {"x-goog-api-key", key} in headers
    assert {"x-trace-id", "abc"} in headers
    refute List.keymember?(headers, "authorization", 0)
    refute List.keymember?(headers, "x-dodo-capture-audio", 0)
    refute List.keymember?(headers, "x-dodo-span-id", 0)
    refute inspect(headers) =~ router_key
    assert_receive {:upstream_frame, pid, opcode, data}, 2_000
    assert opcode in [:text, :binary]
    assert Jason.decode!(data) == %{"setup" => Map.put(original, "model", "models/" <> model)}
    pid
  end

  defp receive_frames(client, until, collected \\ []) do
    receive do
      message when elem(message, 0) in [:tcp, :realtime_initial_data] ->
        assert {:ok, client, frames} = RealtimeConnection.stream(client, message)
        received = collected ++ frames

        if Enum.any?(frames, fn
             {:close, _, _} -> true
             {_opcode, @setup_complete} -> until == :setup
             {_opcode, data} -> until == {:frame, data}
             _ -> false
           end) do
          {client, received}
        else
          receive_frames(client, until, received)
        end
    after
      2_000 -> flunk("Timed out waiting for Gemini #{until}, received #{inspect(collected)}")
    end
  end

  test "Gemini clients use the leading OpenAI step, keep tool history and receive billed audio",
       ctx do
    add_step(ctx, "gpt-realtime", "openai-secret", "openai")
    add_step(ctx, "gemini-4-live", "google-secret")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, client} =
      RealtimeConnection.connect(ctx.url, [
        {"x-goog-api-key", ctx.router_key},
        {"x-session-id", "bridged"}
      ])

    setup = %{
      "model" => "models/gemini-4-live",
      "systemInstruction" => %{"parts" => [%{"text" => "Tell stories"}]},
      "outputAudioTranscription" => %{},
      "tools" => [
        %{
          "functionDeclarations" => [
            %{"name" => "lookup", "parameters" => %{"type" => "OBJECT", "properties" => %{}}}
          ]
        }
      ]
    }

    client = send_json(client, %{"setup" => setup})
    assert_receive {:dial, "/v1/realtime", "model=gpt-realtime", headers}, 2000
    assert {"authorization", "Bearer openai-secret"} in headers
    refute inspect(headers) =~ ctx.router_key
    refute List.keymember?(headers, "x-goog-api-key", 0)
    assert_receive {:upstream_frame, pid, :text, update}, 2000

    assert %{
             "type" => "session.update",
             "session" => %{"instructions" => "Tell stories", "tools" => [%{"name" => "lookup"}]}
           } = Jason.decode!(update)

    reply(pid, %{"type" => "session.created"})
    reply(pid, %{"type" => "session.updated"})
    {client, [_]} = receive_frames(client, :setup)
    {:ok, client} = RealtimeConnection.send_frame(client, {:binary, @input})
    assert_receive {:upstream_frame, ^pid, :text, audio}, 2000
    assert %{"type" => "input_audio_buffer.append", "audio" => pcm} = Jason.decode!(audio)
    assert byte_size(Base.decode64!(pcm)) == 4
    reply(pid, %{"type" => "response.created", "response" => %{"id" => "r1"}})

    usage = %{
      "input_tokens" => 5,
      "output_tokens" => 3,
      "total_tokens" => 8,
      "input_token_details" => %{"audio_tokens" => 2, "cached_tokens" => 0},
      "output_token_details" => %{"audio_tokens" => 2}
    }

    call = %{
      "type" => "function_call",
      "call_id" => "call1",
      "name" => "lookup",
      "arguments" => "{}"
    }

    reply(pid, %{
      "type" => "response.done",
      "response" => %{"id" => "r1", "status" => "completed", "output" => [call], "usage" => usage}
    })

    {client, [%{"toolCall" => %{"functionCalls" => [%{"id" => "call1", "name" => "lookup"}]}}]} =
      read_json(client, "toolCall")

    client =
      send_json(client, %{
        "toolResponse" => %{
          "functionResponses" => [
            %{"id" => "call1", "name" => "lookup", "response" => %{"ok" => true}}
          ]
        }
      })

    assert_receive {:upstream_frame, ^pid, :text, result}, 2000

    assert %{"item" => %{"call_id" => "call1", "type" => "function_call_output"}} =
             Jason.decode!(result)

    assert_receive {:upstream_frame, ^pid, :text, create}, 2000
    assert %{"type" => "response.create"} = Jason.decode!(create)
    reply(pid, %{"type" => "response.created", "response" => %{"id" => "r2"}})

    reply(pid, %{
      "type" => "response.output_audio.delta",
      "response_id" => "r2",
      "delta" => "AwQFBg=="
    })

    reply(pid, %{
      "type" => "response.output_audio_transcript.delta",
      "response_id" => "r2",
      "delta" => "Once"
    })

    reply(pid, %{
      "type" => "response.output_audio_transcript.done",
      "response_id" => "r2",
      "transcript" => "Once"
    })

    reply(pid, %{
      "type" => "response.done",
      "response" => %{"id" => "r2", "status" => "completed", "output" => [], "usage" => usage}
    })

    {client, frames} = read_json(client, "turnComplete")
    assert hd(frames) == Jason.decode!(@output)
    assert List.last(frames)["usageMetadata"]["totalTokenCount"] == 16
    refute inspect(frames) =~ "_openai_usage"
    assert_receive {:log_created, _}, 2000

    assert {:ok, %{logs: [log]}, _} =
             Tools.call(ctx.principal, "list_logs", %{"session_id" => "bridged"})

    assert log.provider == "openai"
    assert log.total_tokens == 16
    assert {:ok, detail, _} = Tools.call(ctx.principal, "get_log", %{"id" => log.id})
    assert detail.response_body["usage"]["input_tokens"] == 10
    assert detail.response_body["transcript"]["output"] == "Once"
    assert detail.response_body["stream_timing"]["frames"] != []
    assert detail.response_body["bridge"] == "gemini_live_to_openai"
    RealtimeConnection.close(client)
  end

  test "Gemini client reaches GPT-Live over the sessions protocol with audio, functions and accounting",
       ctx do
    DodoRouter.Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "openai",
      model_id: "gpt-6-luna",
      display_name: "Luna",
      input_price_per_million: Decimal.new("0.1"),
      output_price_per_million: Decimal.new("0.5")
    })

    {:ok, _} = Routers.update_router(ctx.router, %{gpt_live_backend: "gpt-6-luna"})
    add_step(ctx, "gpt-live-1.2", "live-secret", "openai")
    assert [] == DodoRouter.Proxy.Realtime.steps(ctx.router, :openai)
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, client} =
      RealtimeConnection.connect(ctx.url, [
        {"x-goog-api-key", ctx.router_key},
        {"x-session-id", "bedtime"}
      ])

    client =
      send_json(client, %{
        "setup" => %{
          "model" => "models/gemini-4-live",
          "systemInstruction" => %{"parts" => [%{"text" => "Read stories"}]},
          "tools" => [%{"functionDeclarations" => [%{"name" => "tell_story"}]}]
        }
      })

    assert_receive {:dial, "/v1/live/sessions", "", headers}, 2000
    assert {"authorization", "Bearer live-secret"} in headers
    refute inspect(headers) =~ ctx.router_key
    assert_receive {:upstream_frame, pid, :text, start}, 2000

    assert %{
             "type" => "session.start",
             "session" => %{
               "model" => "gpt-live-1.2",
               "instructions" => "Read stories",
               "audio" => %{"format" => %{"rate" => 24000}},
               "delegation" => %{
                 "responses" => %{"model" => "gpt-6-luna", "tools" => [%{"name" => "tell_story"}]}
               }
             }
           } = Jason.decode!(start)

    reply(pid, %{"type" => "session.started"})
    {client, [_]} = receive_frames(client, :setup)
    client = send_json(client, Jason.decode!(@input))
    assert_receive {:upstream_frame, ^pid, :text, audio}, 2000
    assert %{"type" => "session.input_audio.append", "audio" => pcm} = Jason.decode!(audio)
    assert byte_size(Base.decode64!(pcm)) > 0
    reply(pid, %{"type" => "session.input_transcript.delta", "delta" => "A story please"})

    reply(pid, %{
      "type" => "response.event",
      "delegation_id" => "d1",
      "event" => %{
        "type" => "response.output_item.done",
        "item" => %{
          "type" => "function_call",
          "call_id" => "c1",
          "name" => "tell_story",
          "arguments" => ~s({"hero":"cat"})
        }
      }
    })

    {client, [input, tool]} = read_json(client, "functionCalls")
    assert input["serverContent"]["inputTranscription"]["text"] == "A story please"

    assert [%{"name" => "tell_story", "id" => "c1", "args" => %{"hero" => "cat"}}] =
             tool["toolCall"]["functionCalls"]

    client =
      send_json(client, %{
        "toolResponse" => %{
          "functionResponses" => [
            %{"id" => "c1", "name" => "tell_story", "response" => %{"result" => "cat"}}
          ]
        }
      })

    assert_receive {:upstream_frame, ^pid, :text, result}, 2000

    assert %{"type" => "response.item.create", "item" => %{"call_id" => "c1", "output" => output}} =
             Jason.decode!(result)

    assert Jason.decode!(output) == %{"result" => "cat"}
    assert_receive {:upstream_frame, ^pid, :text, resume}, 2000
    assert Jason.decode!(resume)["type"] == "response.create"
    reply(pid, %{"type" => "session.output_audio.delta", "delta" => "AwQFBg=="})
    reply(pid, %{"type" => "session.output_transcript.delta", "delta" => "Once upon a time"})

    reply(pid, %{
      "type" => "response.event",
      "event" => %{
        "type" => "response.completed",
        "response" => %{
          "usage" => %{"input_tokens" => 1000, "output_tokens" => 200, "total_tokens" => 1200}
        }
      }
    })

    reply(pid, %{"type" => "session.usage.updated", "usage" => %{"seconds" => 4}})
    {client, [audio, caption, done]} = read_json(client, "turnComplete")
    assert audio == Jason.decode!(@output)
    assert caption["serverContent"]["outputTranscription"]["text"] == "Once upon a time"
    assert done["serverContent"]["turnComplete"]
    refute Map.has_key?(done, "_openai_usage")
    assert_receive {:log_created, log}, 2000
    assert log.final_model == "gpt-live-1.2"
    assert log.session_id == "bedtime"
    assert Decimal.equal?(Decimal.round(log.estimated_cost_usd, 8), Decimal.new("0.00353333"))
    assert Decimal.equal?(log.estimated_cost_usd, log.list_cost_usd)
    assert log.total_tokens == 1200
    assert "tell_story" in log.tools_invoked
    assert Jason.decode!(log.response_body)["usage"]["seconds"] == 4
    RealtimeConnection.close(client)
    assert_receive {:upstream_frame, ^pid, :text, close}, 2000
    assert Jason.decode!(close)["type"] == "session.close"
    reply(pid, %{"type" => "session.closed", "usage" => %{"seconds" => 5}})
    assert_receive {:log_created, final}, 2000
    assert [%{"type" => "session_closed"}] = Jason.decode!(final.response_body)["timeline"]
    assert Jason.decode!(final.response_body)["usage"]["seconds"] == 1
  end

  test "GPT-Live rejects tools without an explicit route backend before dialing", ctx do
    add_step(ctx, "gpt-live-1.2", "live-secret", "openai")
    {:ok, client} = RealtimeConnection.connect(ctx.url, [{"x-goog-api-key", ctx.router_key}])

    client =
      send_json(client, %{
        "setup" => %{
          "tools" => [%{"functionDeclarations" => [%{"name" => "search"}]}],
          "gpt_live_backend" => "client-injected"
        }
      })

    {_, [{:close, 1008, reason}]} = receive_frames(client, :close)
    assert reason =~ "backend"
    refute_received {:dial, _, _, _}
  end

  test "GPT-Live audio without tools uses the selected Codex bearer and no Responses backend",
       ctx do
    secret =
      DodoRouter.OpenAICodexOAuth.encode_credentials(%{
        "access_token" => "live-access",
        "refresh_token" => "private-refresh"
      })

    add_step(ctx, "gpt-live-1.2", secret, "openai-codex")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)
    {:ok, client} = RealtimeConnection.connect(ctx.url, [{"x-goog-api-key", ctx.router_key}])
    client = send_json(client, %{"setup" => %{}})
    assert_receive {:dial, "/v1/live/sessions", "", headers}, 2000
    assert {"authorization", "Bearer live-access"} in headers
    refute inspect(headers) =~ "private-refresh"
    assert_receive {:upstream_frame, pid, :text, start}, 2000
    assert Jason.decode!(start)["session"]["delegation"] == %{"type" => "client"}
    reply(pid, %{"type" => "session.started"})
    {client, [_]} = receive_frames(client, :setup)
    reply(pid, %{"type" => "session.output_audio.delta", "delta" => "AwQFBg=="})
    reply(pid, %{"type" => "session.usage.updated", "usage" => %{"seconds" => 60}})
    {client, [_audio, _done]} = read_json(client, "turnComplete")
    assert_receive {:log_created, log}, 2000
    assert Decimal.equal?(log.list_cost_usd, Decimal.new("0.05"))
    assert Jason.decode!(log.response_body)["usage"]["boundary"] == "output_gap"
    RealtimeConnection.close(client)
    assert_receive {:upstream_frame, ^pid, :text, _}, 2000
    reply(pid, %{"type" => "session.closed", "usage" => %{"seconds" => 60}})
  end

  test "Codex OAuth serves gpt-realtime-2.1 on a Gemini WebSocket using only its access bearer",
       ctx do
    secret =
      DodoRouter.OpenAICodexOAuth.encode_credentials(%{
        "access_token" => "codex-access",
        "refresh_token" => "private-refresh"
      })

    add_step(ctx, "gpt-realtime-2.1", secret, "openai-codex")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    assert {:ok, client} =
             RealtimeConnection.connect(ctx.url, [
               {"authorization", "Bearer " <> ctx.router_key},
               {"chatgpt-account-id", "spoof"}
             ])

    client =
      send_json(client, %{
        "setup" => %{"model" => "models/gemini-4-live", "sessionResumption" => %{}}
      })

    assert_receive {:dial, "/v1/realtime", "model=gpt-realtime-2.1", headers}, 2000
    assert {"authorization", "Bearer codex-access"} in headers
    refute inspect(headers) =~ "private-refresh"
    refute inspect(headers) =~ ctx.router_key
    refute List.keymember?(headers, "chatgpt-account-id", 0)
    assert_receive {:upstream_frame, pid, :text, update}, 2000
    assert Jason.decode!(update)["type"] == "session.update"
    reply(pid, %{"type" => "session.updated"})
    {client, [_]} = receive_frames(client, :setup)
    client = send_json(client, Jason.decode!(@input))
    assert_receive {:upstream_frame, ^pid, :text, audio}, 2000
    assert Jason.decode!(audio)["type"] == "input_audio_buffer.append"
    reply(pid, %{"type" => "response.created", "response" => %{"id" => "r1"}})

    reply(pid, %{
      "type" => "response.output_audio.delta",
      "response_id" => "r1",
      "delta" => "AwQFBg=="
    })

    reply(pid, %{
      "type" => "response.done",
      "response" => %{
        "status" => "completed",
        "id" => "r1",
        "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
      }
    })

    {client, [audio, finish]} = read_json(client, "turnComplete")
    assert audio == Jason.decode!(@output)
    assert finish["usageMetadata"]["totalTokenCount"] == 5
    assert_receive {:log_created, log}, 2000
    assert log.final_provider == "openai"
    assert log.final_model == "gpt-realtime-2.1"
    assert Decimal.equal?(log.estimated_cost_usd, 0)

    assert hd(log.attempted_steps)["provider_key_slug"] == "openai-codex" or
             hd(log.attempted_steps)[:provider_key_slug] == "openai-codex"

    refute inspect(log) =~ ~r/private-refresh|codex-access/
    RealtimeConnection.close(client)
  end

  test "Walkbot can interrupt external narration and finish a silent tool on the same socket",
       ctx do
    add_step(ctx, "gpt-realtime-2.1", "test-secret", "openai")
    DodoRouter.Logs.subscribe_to_logs(ctx.router.id)

    {:ok, client} =
      RealtimeConnection.connect(ctx.url, [{"authorization", "Bearer " <> ctx.router_key}])

    setup = %{
      "model" => "models/gemini-3.8-live",
      "sessionResumption" => %{},
      "contextWindowCompression" => %{"slidingWindow" => %{}},
      "generationConfig" => %{
        "responseModalities" => ["AUDIO"],
        "speechConfig" => %{"voiceConfig" => %{"prebuiltVoiceConfig" => %{"voiceName" => "Kore"}}}
      },
      "systemInstruction" => %{"parts" => [%{"text" => "Base"}, %{"text" => "Channel"}]},
      "inputAudioTranscription" => %{},
      "outputAudioTranscription" => %{},
      "tools" => [
        %{
          "functionDeclarations" => [
            %{
              "name" => "tell_story",
              "behavior" => "NON_BLOCKING",
              "parameters" => %{"type" => "OBJECT", "properties" => %{}}
            }
          ]
        }
      ]
    }

    client = send_json(client, %{"setup" => setup})
    assert_receive {:upstream_frame, pid, :text, data}, 2000

    assert %{
             "session" => %{
               "instructions" => "Base\nChannel",
               "audio" => %{"output" => %{"voice" => "marin"}}
             }
           } = Jason.decode!(data)

    reply(pid, %{"type" => "session.updated"})
    {client, _} = receive_frames(client, :setup)

    client =
      send_json(client, %{
        "clientContent" => %{
          "turns" => [%{"role" => "user", "parts" => [%{"text" => "context"}]}],
          "turnComplete" => false
        }
      })

    assert_receive {:upstream_frame, ^pid, :text, item}, 2000
    assert Jason.decode!(item)["type"] == "conversation.item.create"

    tool = fn id ->
      reply(pid, %{"type" => "response.created", "response" => %{"id" => id}})

      reply(pid, %{
        "type" => "response.done",
        "response" => %{
          "id" => id,
          "status" => "completed",
          "output" => [
            %{
              "type" => "function_call",
              "name" => "tell_story",
              "arguments" => "{}",
              "call_id" => id
            }
          ]
        }
      })
    end

    silent = fn client, id ->
      send_json(client, %{
        "toolResponse" => %{
          "functionResponses" => [
            %{
              "id" => id,
              "name" => "tell_story",
              "response" => %{"ok" => true},
              "scheduling" => "SILENT"
            }
          ]
        }
      })
    end

    tool.("a")
    {client, [_]} = read_json(client, "toolCall")
    reply(pid, %{"type" => "input_audio_buffer.speech_started", "audio_start_ms" => 1230})

    {client,
     [
       %{"voiceActivity" => %{"type" => "ACTIVITY_START"}},
       %{"toolCallCancellation" => %{"ids" => ["a"]}},
       %{"serverContent" => %{"interrupted" => true, "turnComplete" => true}}
     ]} = read_json(client, "turnComplete")

    assert_receive {:log_created, %{response_body: first}}, 2000
    assert Jason.decode!(first)["status"] == "interrupted"
    client = silent.(client, "a")
    reply(pid, %{"type" => "input_audio_buffer.speech_stopped", "audio_end_ms" => 2450})

    {client, [%{"voiceActivity" => %{"type" => "ACTIVITY_END"}}]} =
      read_json(client, "ACTIVITY_END")

    tool.("b")
    {client, [_]} = read_json(client, "toolCall")
    client = silent.(client, "b")
    assert_receive {:upstream_frame, ^pid, :text, result}, 2000
    assert Jason.decode!(result)["item"]["call_id"] == "b"

    {client, [%{"serverContent" => %{"turnComplete" => true}}]} =
      read_json(client, "turnComplete")

    assert_receive {:log_created, %{response_body: second}}, 2000

    assert Enum.map(Jason.decode!(second)["timeline"], & &1["type"]) == [
             "tool_call",
             "tool_response",
             "turn_completed"
           ]

    refute_receive {:upstream_frame, ^pid, _, _}, 50
    RealtimeConnection.close(client)
  end

  test "an invalid checkpoint gets a clear error before any OpenAI dial", ctx do
    add_step(ctx, "gpt-realtime", "test-secret", "openai")
    {:ok, client} = RealtimeConnection.connect(ctx.url <> "?key=" <> ctx.router_key, [])
    client = send_json(client, %{"setup" => %{"sessionResumption" => %{"handle" => "stale"}}})
    {client, [{:text, data}, {:close, 1008, _}]} = receive_frames(client, :close)
    assert %{"error" => %{"code" => 400}} = Jason.decode!(data)
    refute_receive {:dial, _, _, _}, 50
    RealtimeConnection.close(client)
  end

  defp send_json(client, map) do
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, Jason.encode!(map)})
    client
  end

  defp reply(pid, map), do: send(pid, {:reply, {:text, Jason.encode!(map)}})

  defp read_json(client, field, acc \\ []) do
    assert {:ok, client, frames} = RealtimeConnection.recv(client, 2000)
    data = acc ++ Enum.map(frames, fn {_, bytes} -> Jason.decode!(bytes) end)

    if Enum.any?(data, &(Jason.encode!(&1) =~ field)),
      do: {client, data},
      else: read_json(client, field, data)
  end

  defp add_step(ctx, model, secret, provider \\ "google") do
    key =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: provider, label: model})

    ProvidersFixtures.seed_secrets_cache(ctx.user.id, key.key_ref, secret)

    {:ok, _} =
      Routers.create_routing_step(ctx.router, %{
        provider: provider,
        provider_key_id: key.id,
        model: model
      })
  end

  @impl WebSock
  def init(parent), do: {:ok, parent}

  @impl WebSock
  def handle_in({data, opcode: opcode}, parent) do
    send(parent, {:upstream_frame, self(), opcode, data})
    {:ok, parent}
  end

  @impl WebSock
  def handle_info({:reply, frame}, parent), do: {:push, frame, parent}
  def handle_info({:reject_setup, reason}, parent), do: {:stop, :normal, {1008, reason}, parent}

  def handle_info({:finish, frames}, parent),
    do: {:stop, :normal, {1000, "finished"}, frames, parent}
end
