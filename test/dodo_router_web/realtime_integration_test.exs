defmodule DodoRouterWeb.RealtimeIntegrationTest do
  use DodoRouter.DataCase, async: false
  @behaviour WebSock

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Recordings, Routers, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Proxy.{RealtimeConnection, RealtimeLog}

  @audio_in ~s({"type":"input_audio_buffer.append","audio":"AAECAw=="})
  @audio_out ~s({"type":"response.output_audio.delta","delta":"BAUGBw=="})
  @response_done ~s({"type":"response.done","response":{"id":"resp_voice","status":"completed","usage":{"input_tokens":5,"output_tokens":7,"total_tokens":12}}})

  setup do
    receiver = self()

    provider = fn conn, _ ->
      send(receiver, {:dial, conn.query_string, Plug.Conn.get_req_header(conn, "authorization")})
      send(receiver, {:upstream_headers, conn.req_headers})

      if conn.query_string == "model=gpt-realtime-mini" do
        Plug.Conn.send_resp(conn, 429, "quota exhausted")
      else
        WebSockAdapter.upgrade(conn, __MODULE__, receiver, [])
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
    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @audio_in})

    assert_receive {:dial, "model=gpt-realtime-mini", ["Bearer test-api-key"]}, 1_000
    assert_receive {:dial, "model=gpt-realtime-2.1", ["Bearer test-api-key"]}, 1_000
    assert_receive {:provider_audio, @audio_in}, 1_000

    assert [{:text, @audio_out}, {:text, @response_done}, {:close, 1000, _}] =
             receive_frames(client)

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
  def init(receiver), do: {:ok, receiver}

  @impl WebSock
  def handle_in({input, opcode: :text}, receiver) do
    send(receiver, {:provider_audio, input})
    {:stop, :normal, 1000, [{:text, @audio_out}, {:text, @response_done}], receiver}
  end

  @impl WebSock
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
