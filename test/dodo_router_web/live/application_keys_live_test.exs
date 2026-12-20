defmodule DodoRouterWeb.ApplicationKeysLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Applications,
    Applications.Keys,
    Accounts.Scope,
    RoutersFixtures,
    AccountsFixtures
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    scope = Scope.for_user(user)
    {:ok, app} = Applications.save(scope, nil, "Stories", [a.id, b.id])
    %{scope: scope, app: app, a: a, b: b}
  end

  defp check(c, token, route, status) do
    conn =
      c.conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-dodo-route", route.slug)

    assert json_response(get(conn, "/a/#{c.app.id}/v1/models"), status)
    assert json_response(get(conn, "/r/#{route.slug}/v1/models"), status)

    assert json_response(
             get(delete_req_header(conn, "x-dodo-route"), "/r/#{route.slug}/v1/models"),
             status
           )
  end

  test "scope follows current membership, including changes for unrestricted keys", c do
    {:ok, _, all} = Keys.issue(c.scope, c.app.id, "Backend", :all)
    {:ok, _, limited} = Keys.issue(c.scope, c.app.id, "Writer", [c.a.id])
    for route <- [c.a, c.b], do: check(c, all, route, 200)
    check(c, limited, c.a, 200)
    check(c, limited, c.b, 401)
    {:ok, other} = Applications.save(c.scope, nil, "Another", [c.a.id])

    assert json_response(
             c.conn
             |> put_req_header("authorization", "Bearer " <> all)
             |> put_req_header("x-dodo-route", c.a.slug)
             |> get("/a/#{other.id}/v1/models"),
             401
           )

    {third, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, _} = Applications.save(c.scope, c.app, "Stories", [c.b.id, third.id])
    check(c, all, c.a, 401)
    check(c, limited, c.a, 401)
    check(c, all, third, 200)
    check(c, limited, third, 401)
    AccountsFixtures.set_subscription_status(c.user, "canceled")
    check(c, all, c.b, 402)
  end

  test "dedicated URLs use the key's application and reject conflicting route headers", c do
    {:ok, _, token} = Keys.issue(c.scope, c.app.id, "Voice", [c.a.id])
    base = put_req_header(c.conn, "authorization", "Bearer " <> token)
    path = "/r/#{c.a.slug}/v1/models"
    conflict = put_req_header(base, "x-dodo-route", c.b.slug)
    assert json_response(get(conflict, path), 401)

    duplicate = %{
      base
      | req_headers: [{"x-dodo-route", c.a.slug}, {"x-dodo-route", c.a.slug} | base.req_headers]
    }

    assert json_response(get(duplicate, path), 401)
    assert json_response(get(base, "/r/#{c.b.slug}/v1/models?application_id=#{c.app.id}"), 401)
    assert json_response(post(base, "/v1/chat/completions", %{"application_id" => c.app.id}), 401)
    assert json_response(get(base, "/r/#{c.a.slug}/v1/realtime"), 426)
  end

  test "application credentials select only a single route and consume control headers", c do
    {:ok, _, token} = Keys.issue(c.scope, c.app.id, "Speech", [c.a.id])
    path = "/a/#{c.app.id}/v1/models"
    base = put_req_header(c.conn, "authorization", "Bearer " <> token)
    assert json_response(get(base, path), 401)
    conn = put_req_header(base, "x-dodo-route", c.a.slug)
    ambiguous = %{conn | req_headers: [{"x-dodo-route", c.b.slug} | conn.req_headers]}
    assert json_response(get(ambiguous, path), 401)
    result = get(conn, path)
    assert json_response(result, 200)
    assert get_req_header(result, "x-dodo-route") == []
    refute Map.has_key?(result.params, "application_id")
    assert get_req_header(result, "authorization") == []

    assert DodoRouterWeb.Plugs.ApiAuth.credential_fingerprint(result) ==
             :crypto.hash(:sha256, token)

    alt =
      c.conn
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-dodo-route", c.a.slug)
      |> get(path)

    assert json_response(alt, 200)
    assert get_req_header(alt, "x-api-key") == []
    assert DodoRouterWeb.Plugs.ApiAuth.credential_fingerprint(alt) == :crypto.hash(:sha256, token)

    gemini =
      c.conn
      |> put_req_header("x-goog-api-key", token)
      |> put_req_header("x-dodo-route", c.a.slug)

    assert json_response(
             get(
               gemini,
               "/a/#{c.app.id}/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
             ),
             426
           )
  end

  test "rejects forged route IDs and cross-owner operations", c do
    other = Scope.for_user(AccountsFixtures.user_fixture())
    {foreign, _} = RoutersFixtures.router_fixture(other.user)

    for routes <- [[], [foreign.id], [c.a.id, foreign.id], nil] do
      assert :error = Keys.issue(c.scope, c.app.id, "Bad", routes)
    end

    {:ok, row, token} = Keys.issue(c.scope, c.app.id, "Backend", :all)
    assert :error = Keys.issue(other, c.app.id, "Bad", :all)
    assert [] = Keys.list(other, c.app.id)
    assert :error = Keys.revoke(other, c.app.id, row.id)
    check(c, token, c.a, 200)
  end

  test "issue once and revoke from application settings", c do
    path = "/applications/#{c.app.id}/keys"
    {:ok, v, _} = live(c.conn, path)
    v |> form("#issue-app-key", key: %{name: "Voice", routes: [c.a.id]}) |> render_submit()
    [_, token] = Regex.run(~r/data-copy="(sk-dodo-app-[^"]+)"/, render(v))
    check(c, token, c.a, 200)
    check(c, token, c.b, 401)
    [row] = Keys.list(c.scope, c.app.id)
    {:ok, v, html} = live(c.conn, path)
    refute html =~ token
    v |> element("#revoke-key-#{row.id}") |> render_click()
    check(c, token, c.a, 401)
    refute has_element?(v, "#revoke-key-#{row.id}")
  end
end
