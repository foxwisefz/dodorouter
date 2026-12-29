defmodule DodoRouterWeb.GeminiLiveControllerTest do
  use DodoRouterWeb.ConnCase, async: true

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Routers, RoutersFixtures}
  alias DodoRouter.Proxy.Realtime

  @method "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

  setup do
    user = AccountsFixtures.user_fixture()
    {router, key} = RoutersFixtures.router_fixture(user)
    %{user: user, router: router, key: key, path: "/r/#{router.slug}/v1/live"}
  end

  test "no retired Google URL for routers or applications", ctx do
    for prefix <- ["/r/#{ctx.router.slug}", "/a/#{Ecto.UUID.generate()}"] do
      assert :error ==
               Phoenix.Router.route_info(
                 DodoRouterWeb.Router,
                 "GET",
                 prefix <> "/ws/#{@method}",
                 "localhost"
               )
    end
  end

  test "accepts SDK query or header credentials and Bearer after slug validation", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    add_step(ctx.router, key, "gemini-3.1-flash-live-preview")

    for {headers, query} <- [
          {[], "?key=" <> ctx.key},
          {[{"x-goog-api-key", ctx.key}], ""},
          {[{"authorization", "Bearer " <> ctx.key}], ""}
        ] do
      conn =
        Enum.reduce(headers, handshake(ctx.conn), fn {k, v}, conn ->
          put_req_header(conn, k, v)
        end)

      conn = get(conn, ctx.path <> query)
      assert conn.state == :upgraded
      refute Map.has_key?(conn.query_params, "key")
      refute conn.query_string =~ ctx.key
      refute Map.has_key?(conn.params, "key")
      assert get_req_header(conn, "x-goog-api-key") == []

      refute Enum.any?(conn.req_headers, fn {_name, value} -> String.contains?(value, ctx.key) end)

      assert [
               {:websocket,
                {DodoRouterWeb.GeminiLiveSocket, %{connect: connect, router_id: id}, _}}
             ] = Plug.Test.sent_upgrades(conn)

      assert is_function(connect, 3)
      assert id == ctx.router.id
    end
  end

  test "capture requires a single explicit choice and consumes the local option", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    add_step(ctx.router, key, "gemini-3.1-flash-live-preview")

    for {query, header, mode} <- [
          {"?dodo_capture_audio=input", nil, "input"},
          {"?dodo_capture_audio=output&dodo_capture_audio=both", nil, nil},
          {"?dodo_capture_audio=both", "input", nil},
          {"?dodo_capture_audio=true", nil, nil},
          {"", nil, nil}
        ] do
      conn = handshake(ctx.conn) |> put_req_header("x-goog-api-key", ctx.key)
      conn = if header, do: put_req_header(conn, "x-dodo-capture-audio", header), else: conn
      conn = get(conn, ctx.path <> query)

      assert [{:websocket, {DodoRouterWeb.GeminiLiveSocket, state, _}}] =
               Plug.Test.sent_upgrades(conn)

      assert state.audio == DodoRouter.Proxy.GeminiAudio.new(mode)
      assert conn.query_string == ""
      assert get_req_header(conn, "x-dodo-capture-audio") == []
    end
  end

  test "SDK credentials are scoped to the router and the Gemini Live route", ctx do
    {_other, other_key} = RoutersFixtures.router_fixture()
    assert json_response(get(ctx.conn, ctx.path <> "?key=" <> other_key), 401)
    assert json_response(get(ctx.conn, ctx.path <> "?access_token=" <> ctx.key), 401)
    assert json_response(get(ctx.conn, "/r/#{ctx.router.slug}/v1/models?key=" <> ctx.key), 401)

    assert json_response(
             ctx.conn
             |> put_req_header("x-goog-api-key", ctx.key)
             |> get("/r/#{ctx.router.slug}/v1/models"),
             401
           )

    assert %{"key" => "[FILTERED]"} = Phoenix.Logger.filter_values(%{"key" => ctx.key})
  end

  test "enforces the same active subscription requirement before any upgrade", ctx do
    AccountsFixtures.set_subscription_status(ctx.user, "canceled")
    assert json_response(get(ctx.conn, ctx.path <> "?key=" <> ctx.key), 402)
  end

  test "selects owned Google Live and native audio keys in router order", ctx do
    google = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    wrong_provider = ProvidersFixtures.provider_key_fixture(ctx.user)

    other =
      ProvidersFixtures.provider_key_fixture(AccountsFixtures.user_fixture(), %{
        provider_slug: "google"
      })

    add_step(ctx.router, other, "gemini-3.1-flash-live-preview")
    add_step(ctx.router, wrong_provider, "gemini-3.1-flash-live-preview")
    add_step(ctx.router, google, "gemini-2.5-pro")
    assert json_response(get(handshake(ctx.conn), ctx.path <> "?key=" <> ctx.key), 400)
    a = add_step(ctx.router, google, "gemini-2.5-flash-native-audio-preview-12-2025")
    b = add_step(ctx.router, google, "gemini-3.1-flash-live-preview")
    assert Enum.map(Realtime.steps(ctx.router, :gemini), & &1.id) == [a.id, b.id]
  end

  defp handshake(conn) do
    %{conn | req_headers: [{"host", conn.host} | conn.req_headers]}
    |> put_req_header("connection", "upgrade")
    |> put_req_header("upgrade", "websocket")
    |> put_req_header("sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16)))
    |> put_req_header("sec-websocket-version", "13")
  end

  defp add_step(router, key, model) do
    {:ok, step} =
      Routers.create_routing_step(router, %{
        provider: "google",
        model: model,
        provider_key_id: key.id
      })

    step
  end
end
