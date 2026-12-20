defmodule DodoRouterWeb.ApplicationProxyTest do
  use DodoRouterWeb.ConnCase, async: true
  alias DodoRouter.{Accounts.Scope, AccountsFixtures, Applications, RoutersFixtures}

  setup do
    user = AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {router, key} = RoutersFixtures.router_fixture(user)
    {second, second_key} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(scope, nil, "Stories", [router.id, second.id])

    %{
      scope: scope,
      router: router,
      key: key,
      second: second,
      second_key: second_key,
      app: app,
      root: "/a/#{app.id}"
    }
  end

  defp auth(conn, slug, key) do
    conn
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("x-dodo-route", slug)
  end

  test "one base selects only the named router and consumes the routing controls", c do
    for {router, key} <- [{c.router, c.key}, {c.second, c.second_key}] do
      conn = c.conn |> auth(router.slug, key) |> get(c.root <> "/v1/models")
      assert hd(json_response(conn, 200)["data"])["id"] == router.slug
      assert get_req_header(conn, "x-dodo-route") == []
      refute Map.has_key?(conn.params, "application_id")
    end
  end

  test "missing or ambiguous slug, wrong key, foreign and removed membership fail closed", c do
    path = c.root <> "/v1/models"
    {outsider, key} = RoutersFixtures.router_fixture()
    {unassigned, key2} = RoutersFixtures.router_fixture(c.scope.user)

    for {slug, token} <- [
          {c.router.slug, c.second_key},
          {outsider.slug, key},
          {unassigned.slug, key2},
          {"", c.key}
        ] do
      assert json_response(c.conn |> auth(slug, token) |> get(path), 401)
    end

    assert json_response(c.conn |> put_req_header("x-api-key", c.key) |> get(path), 401)
    conn = auth(c.conn, c.router.slug, c.key)
    duplicate = %{conn | req_headers: [{"x-dodo-route", c.router.slug} | conn.req_headers]}
    assert json_response(get(duplicate, path), 401)
    assert json_response(get(conn, "/a/bad-id/v1/models"), 401)
    {:ok, _} = Applications.save(c.scope, c.app, "Stories", [c.second.id])
    assert json_response(get(conn, path), 401)
    assert json_response(get(conn, "/r/#{c.router.slug}/v1/models"), 200)
  end

  test "shared controllers enforce billing and normalize the Gemini handshake", c do
    gemini =
      c.root <> "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    conn =
      c.conn
      |> put_req_header("x-dodo-route", c.router.slug)
      |> put_req_header("x-goog-api-key", c.key)
      |> get(gemini)

    assert json_response(conn, 426)
    assert get_req_header(conn, "x-dodo-route") == []

    assert json_response(
             c.conn |> auth(c.router.slug, c.key) |> get(c.root <> "/v1/realtime"),
             426
           )

    AccountsFixtures.set_subscription_status(c.scope.user, "canceled")
    assert json_response(c.conn |> auth(c.router.slug, c.key) |> get(c.root <> "/v1/models"), 402)
  end

  test "event ingestion and speech cancellation use the selected router", c do
    conn =
      c.conn
      |> auth(c.second.slug, c.second_key)
      |> put_req_header("content-type", "application/json")

    result =
      post(conn, c.root <> "/v1/events", %{"name" => "story.started", "session_id" => "example"})

    assert json_response(result, 200)
    assert result.assigns.current_router.id == c.second.id

    assert response(
             post(conn, c.root <> "/v1/audio/speech/cancel", %{
               "cancel_id" => Ecto.UUID.generate()
             }),
             202
           ) == ""
  end
end
