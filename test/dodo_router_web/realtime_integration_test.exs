defmodule DodoRouterWeb.RealtimeIntegrationTest do
  use DodoRouter.DataCase, async: false
  @behaviour WebSock

  alias DodoRouter.{
    AccountsFixtures,
    Models,
    ProvidersFixtures,
    Recordings,
    Routers,
    RoutersFixtures
  }

  alias DodoRouter.Agents.Principal
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.MCP.Tools
  alias DodoRouter.Proxy.{RealtimeConnection, RealtimeLog}

  @audio_in ~s({"type":"input_audio_buffer.append","audio":"AAECAw=="})
  @audio_out ~s({"type":"response.output_audio.delta","delta":"BAUGBw=="})
  @response_done ~s({"type":"response.done","response":{"id":"resp_voice","status":"completed","usage":{"input_tokens":5,"output_tokens":7,"total_tokens":12}}})

  setup context do
    receiver = self()
    provider_state = if context[:scripted], do: {:scripted, receiver}, else: receiver

    provider = fn conn, _ ->
      send(receiver, {:dial, conn.query_string, Plug.Conn.get_req_header(conn, "authorization")})
      send(receiver, {:upstream_headers, conn.req_headers})

      if conn.query_string == "model=gpt-realtime-mini" do
        Plug.Conn.send_resp(conn, 429, "quota exhausted")
      else
        WebSockAdapter.upgrade(conn, __MODULE__, provider_state, [])
      end
    end

    server =
      start_supervised!({Bandit, plug: provider, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    old = Application.fetch_env(:dodo_router, :openai_realtime_url)
    Application.put_env(:dodo_router, :openai_realtime_url, "ws://127.0.0.1:#{port}/v1/realtime")

    on_exit(fn ->
      case old do
        {:ok, url} -> Application.put_env(:dodo_router, :openai_realtime_url, url)
        :error -> Application.delete_env(:dodo_router, :openai_realtime_url)
      end
    end)

    user = AccountsFixtures.user_fixture()

    {router, router_key} =
      RoutersFixtures.router_fixture(user, %{session_header: "x-voice-session"})

    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    add_step(router, key, "gpt-realtime-mini")
    endpoint_port = DodoRouterWeb.Endpoint.config(:http) |> Keyword.fetch!(:port)
    url = "ws://127.0.0.1:#{endpoint_port}/r/#{router.slug}/v1/realtime?model=client-chosen"

    headers = [
      {"authorization", "Bearer " <> router_key},
      {"x-voice-session", "call-22"},
      {"x-dodo-user-id", "listener"}
    ]

    %{user: user, router: router, key: key, url: url, port: endpoint_port, headers: headers}
  end

  test "relays audio and logs the serving model, session and usage after handshake fallback",
       ctx do
    add_step(ctx.router, ctx.key, "gpt-realtime-2.1")
    Phoenix.PubSub.subscribe(DodoRouter.PubSub, DodoRouter.Activity.voice_topic(ctx.router.id))
    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    assert_receive {:voice_changed, "call-22"}, 1000

    assert [%{session_id: "call-22", final_model: "gpt-realtime-2.1"}] =
             DodoRouter.Activity.connected_voice([ctx.router.id])

    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @audio_in})

    assert_receive {:dial, "model=gpt-realtime-mini", ["Bearer test-api-key"]}, 1_000
    assert_receive {:dial, "model=gpt-realtime-2.1", ["Bearer test-api-key"]}, 1_000
    assert_receive {:provider_audio, @audio_in}, 1_000

    assert [{:text, @audio_out}, {:text, @response_done}, {:close, 1000, _}] =
             receive_frames(client)

    assert_receive {:voice_changed, "call-22"}, 1000
    assert [] == DodoRouter.Activity.connected_voice([ctx.router.id])
    log = Repo.get_by!(RequestLog, router_id: ctx.router.id, session_id: "call-22")
    assert log.end_user_id == "listener"

    assert {log.status, log.call_type, log.final_model, log.total_tokens} ==
             {"fallback", "realtime", "gpt-realtime-2.1", 12}

    assert [%{"http_status" => 429}, %{"status" => "success"}] = log.attempted_steps
  end

  test "records the exhausted handshake and returns a WebSocket error", ctx do
    page_id = Ecto.UUID.generate()

    Phoenix.PubSub.subscribe(
      DodoRouter.PubSub,
      RealtimeLog.playground_topic(ctx.router.id, page_id)
    )

    {:ok, client} =
      RealtimeConnection.connect(ctx.url <> "&playground_id=" <> page_id, ctx.headers)

    assert [{:text, error}, {:close, 1011, _}] = receive_frames(client)
    assert Jason.decode!(error)["error"]["code"] == "upstream_unavailable"

    log = Repo.get_by!(RequestLog, router_id: ctx.router.id, session_id: "call-22")
    assert {log.status, log.final_model} == {"error", "gpt-realtime-mini"}
    assert [%{"http_status" => 429}] = log.attempted_steps
    refute_received {:playground_voice_log, _}
  end

  @tag :scripted
  test "provider transcripts survive late input completion and are readable only with body access",
       ctx do
    model = "gpt-realtime-2.1"
    add_step(ctx.router, ctx.key, model)

    {:ok, _} =
      Models.create_model(%{
        provider_slug: "openai",
        model_id: model,
        display_name: "Voice",
        audio_input_price_per_million: 32,
        audio_output_price_per_million: 64
      })

    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    assert_receive {:provider_ready, provider}, 1_000

    update =
      Jason.encode!(%{
        type: "session.update",
        session: %{
          type: "realtime",
          audio: %{input: %{transcription: %{model: "gpt-4o-mini-transcribe"}}}
        }
      })

    {:ok, client} = RealtimeConnection.send_frame(client, {:text, update})
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @audio_in})
    assert_receive {:client_frame, first_frame}, 1_000
    assert first_frame == update
    assert_receive {:client_frame, @audio_in}, 1_000

    user_item = %{
      id: "item_user",
      type: "message",
      role: "user",
      status: "completed",
      content: [%{type: "input_audio", transcript: nil}]
    }

    reply = %{
      id: "item_reply",
      type: "message",
      role: "assistant",
      status: "completed",
      content: [%{type: "output_audio", transcript: "Turn left."}]
    }

    usage = %{
      "input_tokens" => 5,
      "output_tokens" => 7,
      "total_tokens" => 12,
      "input_token_details" => %{"audio_tokens" => 5},
      "output_token_details" => %{"audio_tokens" => 7}
    }

    response = %{
      id: "resp_voice",
      conversation_id: "conv_voice",
      output: [reply],
      status: "completed",
      usage: usage
    }

    frames =
      [
        %{type: "input_audio_buffer.committed", item_id: user_item.id, previous_item_id: nil},
        %{type: "conversation.item.added", item: user_item, previous_item_id: nil},
        %{
          type: "conversation.item.added",
          item: %{reply | status: "in_progress", content: []},
          previous_item_id: user_item.id
        },
        Jason.decode!(@audio_out),
        %{type: "response.done", response: response},
        %{
          type: "conversation.item.input_audio_transcription.completed",
          item_id: user_item.id,
          content_index: 0,
          transcript: "Which way?"
        }
      ]
      |> Enum.map(&{:text, Jason.encode!(&1)})

    send(provider, {:finish, frames})
    assert receive_frames(client) == frames ++ [{:close, 1000, ""}]

    log = Repo.get_by!(RequestLog, router_id: ctx.router.id, session_id: "call-22")
    assert {log.prompt_tokens, log.completion_tokens, log.total_tokens} == {5, 7, 12}
    assert Decimal.equal?(log.estimated_cost_usd, "0.000608")
    assert is_nil(log.request_body)

    principal = Principal.from_oauth(%{scope: ["logs:read", "logs:read_bodies"]}, ctx.user)

    assert {:ok, detail, %{returned_bodies: true}} =
             Tools.call(principal, "get_log", %{"id" => log.id})

    assert detail.response_body == %{
             "id" => response.id,
             "status" => "completed",
             "usage" => usage,
             "transcript" => %{"input" => "Which way?", "output" => "Turn left."}
           }

    reader = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)

    assert {:ok, %{response_body: %{withheld: _}}, %{returned_bodies: false}} =
             Tools.call(reader, "get_log", %{"id" => log.id})
  end

  @tag :scripted
  test "records the session tools at response creation, calls and matching results", ctx do
    add_step(ctx.router, ctx.key, "gpt-realtime-2.1")
    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    assert_receive {:provider_ready, provider}, 1_000

    overrides = %{
      "tools" => [%{"type" => "mcp", "server_label" => "docs"}],
      "tool_choice" => "auto"
    }

    [mcp] = overrides["tools"]
    requested = %{overrides | "tools" => [Map.put(mcp, "authorization", "SECRET")]}
    frame = Jason.encode!(%{type: "response.create", response: requested})
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, frame})
    assert_receive {:client_frame, ^frame}, 1_000

    tool = %{"type" => "function", "name" => "weather", "parameters" => %{"type" => "object"}}
    options = %{"tools" => [tool], "tool_choice" => "required"}

    call = %{
      "type" => "function_call",
      "call_id" => "c",
      "name" => "weather",
      "arguments" => "{}"
    }

    result = %{"type" => "function_call_output", "call_id" => "c", "output" => "sunny"}

    frames =
      [
        %{type: "session.updated", session: Map.put(options, "client_secret", "omit")},
        %{type: "response.created", response: %{id: "r"}},
        %{type: "session.updated", session: %{tools: [], tool_choice: "none"}},
        %{type: "response.done", response: %{id: "r", output: [call]}},
        %{type: "conversation.item.added", item: Map.delete(result, "output")},
        %{type: "conversation.item.done", item: result}
      ]
      |> Enum.map(&{:text, Jason.encode!(&1)})

    send(provider, {:finish, frames})
    assert receive_frames(client) == frames ++ [{:close, 1000, ""}]
    log = Repo.get_by!(RequestLog, router_id: ctx.router.id)
    assert log.tools_invoked == ["weather"]

    assert log.request_body &&
             Jason.decode!(log.request_body) == %{
               "session" => options,
               "response_create" => [overrides]
             }

    assert %{"tool_calls" => [^call], "tool_results" => [^result]} =
             Jason.decode!(log.response_body)
  end

  @tag :scripted
  test "records a forwarded tool result even if the provider closes before echoing the item",
       ctx do
    add_step(ctx.router, ctx.key, "gpt-realtime-2.1")
    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    assert_receive {:provider_ready, provider}, 1_000

    call = %{type: "function_call", call_id: "c", name: "lookup", arguments: "{}"}
    done = Jason.encode!(%{type: "response.done", response: %{id: "r", output: [call]}})
    send(provider, {:emit, {:text, done}})

    receive do
      msg when elem(msg, 0) in [:tcp, :realtime_initial_data] ->
        assert {:ok, _, [{:text, ^done}]} = RealtimeConnection.stream(client, msg)
    after
      2_000 -> flunk("Timed out waiting for the tool call")
    end

    result = %{"type" => "function_call_output", "call_id" => "c", "output" => "found"}
    frame = Jason.encode!(%{type: "conversation.item.create", item: result})
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, frame})
    assert_receive {:client_frame, ^frame}, 1_000
    send(provider, {:finish, []})
    assert [{:close, 1000, ""}] = receive_frames(client)

    log = Repo.get_by!(RequestLog, router_id: ctx.router.id)
    assert Jason.decode!(log.response_body)["tool_results"] == [result]
  end

  test "a signed-in browser can speak to one selected key, with a private Playground log", ctx do
    {:ok, _recording} = Recordings.start_recording(ctx.router)
    playground_id = Ecto.UUID.generate()
    topic = RealtimeLog.playground_topic(ctx.router.id, playground_id)
    Phoenix.PubSub.subscribe(DodoRouter.PubSub, topic)

    headers = [
      {"cookie", dashboard_cookie(ctx.user)},
      {"origin", "http://127.0.0.1:#{ctx.port}"},
      {"x-browser-only", "private"},
      {"x-voice-session", "public-traffic"}
    ]

    # The router's only configured step is gpt-realtime-mini, which this
    # upstream rejects. Playground goes directly to the selected model.
    query =
      URI.encode_query(%{
        router_id: ctx.router.id,
        provider_key_id: ctx.key.id,
        model: "gpt-realtime-2.1",
        playground_id: playground_id
      })

    {:ok, client} =
      RealtimeConnection.connect("ws://127.0.0.1:#{ctx.port}/playground/voice?" <> query, headers)

    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @audio_in})
    assert_receive {:dial, "model=gpt-realtime-2.1", ["Bearer test-api-key"]}, 1_000
    assert_receive {:upstream_headers, sent}

    refute Enum.any?(sent, fn {header, _} ->
             header in ["cookie", "origin", "x-browser-only", "x-voice-session"]
           end)

    assert [{:text, @audio_out}, {:text, @response_done}, {:close, 1000, _}] =
             receive_frames(client)

    assert_receive {:playground_voice_log, summary}, 1_000
    log = Repo.get!(RequestLog, summary.id)

    assert summary == %{
             router_id: ctx.router.id,
             id: log.id,
             model: "gpt-realtime-2.1",
             status: "success",
             total_tokens: 12,
             cost_usd: log.estimated_cost_usd
           }

    assert log.traffic_type == "playground"
    assert [%{"provider_key_id" => id}] = log.attempted_steps
    assert id == ctx.key.id
    assert is_nil(log.session_id) and is_nil(log.recording_id)
    assert is_nil(log.request_headers) and is_nil(log.request_body)
  end

  defp dashboard_cookie(user) do
    {token, _hash} = AccountsFixtures.generate_user_magic_link_token(user)

    conn =
      Phoenix.ConnTest.dispatch(
        Phoenix.ConnTest.build_conn(),
        DodoRouterWeb.Endpoint,
        :post,
        "/users/log-in",
        %{"user" => %{"token" => token}}
      )

    {name, %{value: value}} =
      Enum.find(conn.resp_cookies, fn {name, _} ->
        String.starts_with?(name, "_dodo_router_key")
      end)

    name <> "=" <> value
  end

  @impl WebSock
  def init({:scripted, receiver} = state) do
    send(receiver, {:provider_ready, self()})
    {:ok, state}
  end

  def init(receiver), do: {:ok, receiver}

  @impl WebSock
  def handle_in({data, opcode: :text}, {:scripted, receiver} = state) do
    send(receiver, {:client_frame, data})
    {:ok, state}
  end

  def handle_in({input, opcode: :text}, receiver) do
    send(receiver, {:provider_audio, input})
    {:stop, :normal, 1000, [{:text, @audio_out}, {:text, @response_done}], receiver}
  end

  @impl WebSock
  def handle_info({:emit, frame}, {:scripted, _} = state), do: {:push, frame, state}

  def handle_info({:finish, frames}, {:scripted, _} = state),
    do: {:stop, :normal, 1000, frames, state}

  def handle_info(_message, receiver), do: {:ok, receiver}

  defp receive_frames(client, previous \\ []) do
    receive do
      message when elem(message, 0) in [:tcp, :realtime_initial_data] ->
        {:ok, client, frames} = RealtimeConnection.stream(client, message)
        frames = previous ++ frames

        if Enum.any?(frames, &match?({:close, _, _}, &1)) do
          RealtimeConnection.close(client)
          frames
        else
          receive_frames(client, frames)
        end
    after
      2_000 -> flunk("Timed out waiting for Realtime events")
    end
  end

  defp add_step(router, key, model) do
    {:ok, _} =
      Routers.create_routing_step(router, %{
        provider: "openai",
        provider_key_id: key.id,
        model: model
      })
  end
end
