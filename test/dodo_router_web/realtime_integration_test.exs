defmodule DodoRouterWeb.RealtimeIntegrationTest do
  use DodoRouter.DataCase, async: false
  @behaviour WebSock

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Routers, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Proxy.RealtimeConnection

  @audio_in ~s({"type":"input_audio_buffer.append","audio":"AAECAw=="})
  @audio_out ~s({"type":"response.output_audio.delta","delta":"BAUGBw=="})
  @response_done ~s({"type":"response.done","response":{"id":"resp_voice","status":"completed","usage":{"input_tokens":5,"output_tokens":7,"total_tokens":12}}})

  setup do
    receiver = self()

    provider = fn conn, _ ->
      send(receiver, {:dial, conn.query_string, Plug.Conn.get_req_header(conn, "authorization")})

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

    %{router: router, key: key, url: url, headers: headers}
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
    {:ok, client} = RealtimeConnection.connect(ctx.url, ctx.headers)
    assert [{:text, error}, {:close, 1011, _}] = receive_frames(client)
    assert Jason.decode!(error)["error"]["code"] == "upstream_unavailable"

    log = Repo.get_by!(RequestLog, router_id: ctx.router.id, session_id: "call-22")
    assert {log.status, log.final_model} == {"error", "gpt-realtime-mini"}
    assert [%{"http_status" => 429}] = log.attempted_steps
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
