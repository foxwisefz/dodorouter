defmodule DodoRouterWeb.PlaygroundVoiceControllerTest do
  use DodoRouterWeb.ConnCase, async: true

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, RoutersFixtures}

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})

    %{
      user: user,
      params: %{router_id: router.id, provider_key_id: key.id, model: "gpt-realtime-2.1"}
    }
  end

  test "anonymous and unsubscribed accounts receive the usual dashboard redirects", ctx do
    assert redirected_to(get(ctx.conn, "/playground/voice", ctx.params)) == "/users/log-in"
    AccountsFixtures.set_subscription_status(ctx.user, "canceled")
    conn = ctx.conn |> log_in_user(ctx.user) |> get("/playground/voice", ctx.params)
    assert redirected_to(conn) == "/billing"
  end

  test "requires a single matching origin, including scheme and port", ctx do
    for origin <- [
          nil,
          "null",
          "http://other.example",
          "https://www.example.com",
          "http://www.example.com:123"
        ] do
      conn =
        ctx.conn
        |> log_in_user(ctx.user)
        |> handshake(origin)
        |> get("/playground/voice", ctx.params)

      assert json_response(conn, 403)
    end
  end

  test "rejects foreign or malformed targets and text-only models before the upgrade", ctx do
    other = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(other)
    key = ProvidersFixtures.provider_key_fixture(other, %{provider_slug: "openai"})

    for {overrides, status} <- [
          {%{router_id: router.id}, 404},
          {%{provider_key_id: key.id}, 404},
          {%{model: "gpt-4.1"}, 400},
          {%{router_id: "bad"}, 400},
          {%{provider_key_id: "bad"}, 400}
        ] do
      conn =
        ctx.conn
        |> log_in_user(ctx.user)
        |> handshake("http://www.example.com")
        |> get("/playground/voice", Map.merge(ctx.params, overrides))

      assert json_response(conn, status)
    end
  end

  test "uses the selected voice protocol without requiring a configured router step", ctx do
    google =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google", label: "voice"})

    for {key_id, model, socket} <- [
          {ctx.params.provider_key_id, "gpt-realtime-2.1", DodoRouterWeb.RealtimeSocket},
          {google.id, "gemini-3.1-flash-live-preview", DodoRouterWeb.GeminiLiveSocket}
        ] do
      conn =
        ctx.conn
        |> log_in_user(ctx.user)
        |> handshake("http://www.example.com")
        |> get("/playground/voice", %{ctx.params | provider_key_id: key_id, model: model})

      assert conn.state == :upgraded
      assert [{:websocket, {^socket, _, _}}] = Plug.Test.sent_upgrades(conn)
    end
  end

  test "only an explicit, unambiguous Playground choice captures audio", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    params = %{ctx.params | provider_key_id: key.id, model: "gemini-3.1-flash-live-preview"}

    for {suffix, mode} <- [
          {"", nil},
          {"&capture_audio=output", "output"},
          {"&capture_audio=off&capture_audio=both", nil}
        ] do
      conn =
        ctx.conn
        |> log_in_user(ctx.user)
        |> handshake("http://www.example.com")
        |> get("/playground/voice?" <> URI.encode_query(params) <> suffix)

      [{:websocket, {DodoRouterWeb.GeminiLiveSocket, state, _}}] = Plug.Test.sent_upgrades(conn)
      assert state.audio == DodoRouter.Proxy.GeminiAudio.new(mode)
    end
  end

  test "Playground rejects a Gemini resume token issued through the production API", ctx do
    alias DodoRouterWeb.{GeminiLiveResumption, GeminiLiveSocket}
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    params = %{ctx.params | provider_key_id: key.id, model: "gemini-3.1-flash-live-preview"}

    conn =
      ctx.conn
      |> log_in_user(ctx.user)
      |> handshake("http://www.example.com")
      |> get("/playground/voice", params)

    [{:websocket, {GeminiLiveSocket, state, _}}] = Plug.Test.sent_upgrades(conn)
    target = %{model: params.model, provider_key_id: key.id}

    %{"newHandle" => token} =
      GeminiLiveResumption.wrap(
        %{"newHandle" => "fake-provider-handle"},
        params.router_id,
        target
      )

    setup = Jason.encode!(%{setup: %{sessionResumption: %{handle: token}}})
    assert {:stop, _, {1008, _}, nil} = GeminiLiveSocket.handle_in({setup, opcode: :text}, state)
  end

  defp handshake(conn, origin) do
    conn = if origin, do: put_req_header(conn, "origin", origin), else: conn

    %{conn | req_headers: [{"host", conn.host} | conn.req_headers]}
    |> put_req_header("connection", "upgrade")
    |> put_req_header("upgrade", "websocket")
    |> put_req_header("sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16)))
    |> put_req_header("sec-websocket-version", "13")
  end
end
