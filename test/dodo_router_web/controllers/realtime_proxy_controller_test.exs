defmodule DodoRouterWeb.RealtimeProxyControllerTest do
  use DodoRouterWeb.ConnCase, async: true

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Routers, RoutersFixtures}
  alias DodoRouter.Proxy.Realtime

  setup do
    user = AccountsFixtures.user_fixture()
    {router, key} = RoutersFixtures.router_fixture(user)
    %{user: user, router: router, key: key, path: "/r/#{router.slug}/v1/realtime"}
  end

  test "authenticates before attempting a WebSocket upgrade", %{conn: conn, path: path} do
    assert json_response(get(conn, path), 401)["error"]["type"] == "authentication_error"

    {_other, wrong_key} = RoutersFixtures.router_fixture()
    assert json_response(conn |> authorize(wrong_key) |> get(path), 401)
  end

  test "applies the subscription check", %{conn: conn, key: key, path: path, user: user} do
    AccountsFixtures.set_subscription_status(user, "canceled")
    assert json_response(conn |> authorize(key) |> get(path), 402)
  end

  test "rejects ordinary HTTP requests before opening an upstream", ctx do
    conn = ctx.conn |> authorize(ctx.key) |> get(ctx.path)
    assert json_response(conn, 426)["error"]["message"] =~ "WebSocket"
  end

  test "refuses a valid handshake without any eligible steps", ctx do
    conn = ctx.conn |> handshake(ctx.key) |> get(ctx.path)
    assert json_response(conn, 400)["error"]["message"] =~ "OpenAI Realtime"
  end

  test "upgrades an eligible router and negotiates the realtime subprotocol", ctx do
    with_key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai"})
    add_step(ctx.router, "gpt-realtime-2.1", with_key)

    conn =
      ctx.conn
      |> handshake(ctx.key)
      |> put_req_header("sec-websocket-protocol", "realtime")
      |> get(ctx.path <> "?model=client-model")

    assert conn.state == :upgraded
    assert get_resp_header(conn, "sec-websocket-protocol") == ["realtime"]

    assert [{:websocket, {DodoRouterWeb.RealtimeSocket, %{connect: connect}, _}}] =
             Plug.Test.sent_upgrades(conn)

    assert is_function(connect, 0)
  end

  test "refuses attaching to calls and transcription-only sessions", ctx do
    for query <- ["call_id=another-call", "intent=transcription"] do
      conn = ctx.conn |> handshake(ctx.key) |> get(ctx.path <> "?" <> query)
      assert json_response(conn, 400)["error"]["message"] =~ "Omit call_id and intent"
    end
  end

  test "selects only the owner's OpenAI Realtime steps and retries the next configured key",
       ctx do
    key1 =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai", label: "first"})

    key2 =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai", label: "next"})

    outsider =
      ProvidersFixtures.provider_key_fixture(AccountsFixtures.user_fixture(), %{
        provider_slug: "openai"
      })

    other_provider = ProvidersFixtures.provider_key_fixture(ctx.user)
    ProvidersFixtures.seed_secrets_cache(ctx.user.id, key2.key_ref, "second-secret")

    add_step(ctx.router, "gpt-4.1", key1)
    add_step(ctx.router, "gpt-realtime-2.1", outsider)
    add_step(ctx.router, "gpt-realtime-2.1", other_provider)
    first = add_step(ctx.router, "gpt-realtime-mini", key1)
    second = add_step(ctx.router, "gpt-realtime-2.1", key2)
    steps = Realtime.steps(ctx.router)
    assert Enum.map(steps, & &1.id) == [first.id, second.id]

    headers = [
      {"authorization", "Bearer router-secret"},
      {"x-api-key", "router-secret"},
      {"cookie", "private"},
      {"sec-websocket-protocol", "openai-insecure-api-key.router-secret"},
      {"sec-websocket-key", "first-hop-nonce"},
      {"openai-safety-identifier", "user-hash"}
    ]

    dial = fn url, outbound ->
      assert Enum.sort(outbound) ==
               Enum.sort([
                 {"authorization",
                  if(url =~ "mini", do: "Bearer test-api-key", else: "Bearer second-secret")},
                 {"openai-safety-identifier", "user-hash"}
               ])

      case url do
        "wss://api.openai.com/v1/realtime?model=gpt-realtime-mini" -> {:error, {:http, 429}}
        "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1" -> {:ok, :connected}
      end
    end

    assert {:ok, :connected, selected, [failed, succeeded]} =
             Realtime.connect(steps, headers, dial)

    assert selected.id == second.id
    assert %{status: "error", http_status: 429, provider_key_id: id} = failed
    assert id == key1.id
    assert succeeded.status == "success"
    refute inspect([failed, succeeded]) =~ "secret"
  end

  defp authorize(conn, key), do: put_req_header(conn, "authorization", "Bearer " <> key)

  defp handshake(conn, key) do
    %{conn | req_headers: [{"host", conn.host} | conn.req_headers]}
    |> authorize(key)
    |> put_req_header("connection", "Upgrade")
    |> put_req_header("upgrade", "websocket")
    |> put_req_header("sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16)))
    |> put_req_header("sec-websocket-version", "13")
  end

  test "native Realtime skips malformed Codex credentials and falls back to an API key", ctx do
    codex = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai-codex"})
    api = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai"})
    ProvidersFixtures.seed_secrets_cache(ctx.user.id, codex.key_ref, "not-encoded")
    ProvidersFixtures.seed_secrets_cache(ctx.user.id, api.key_ref, "api-secret")

    {:ok, _} =
      Routers.create_routing_step(ctx.router, %{
        provider: "openai-codex",
        provider_key_id: codex.id,
        model: "gpt-realtime-2.1"
      })

    add_step(ctx.router, "gpt-realtime", api)
    steps = Realtime.steps(ctx.router)
    assert length(steps) == 2

    assert {:ok, :connected, _, [%{status: "error"}, %{status: "success"}]} =
             Realtime.connect(steps, [], fn url, headers ->
               assert url =~ "?model=gpt-realtime"
               assert headers == [{"authorization", "Bearer api-secret"}]
               {:ok, :connected}
             end)
  end

  defp add_step(router, model, key) do
    {:ok, step} =
      Routers.create_routing_step(router, %{
        provider: "openai",
        model: model,
        provider_key_id: key.id
      })

    step
  end
end
