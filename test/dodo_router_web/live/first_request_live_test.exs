defmodule DodoRouterWeb.FirstRequestLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{Routers, ProvidersFixtures, LogsFixtures, Logs}

  setup :register_and_log_in_user

  test "a new account must enter a non-empty provider key", %{conn: c} do
    {:ok, v, _} = live(c, "/setup")

    v
    |> form("#setup-add-key", connection: %{provider_slug: "anthropic", api_key: ""})
    |> render_submit()

    assert has_element?(v, "#setup-add-key")
    refute has_element?(v, "#setup-send")
    refute has_element?(v, "option[value='test_provider']")
  end

  test "owned provider to router to verified response and trace, without automatic inference", %{
    conn: c,
    user: u
  } do
    key = ProvidersFixtures.provider_key_fixture(u, %{provider_slug: "anthropic"})
    {:ok, v, _} = live(c, "/setup")
    v |> form("#setup-existing", connection: %{key_id: key.id}) |> render_submit()
    v |> form("#setup-model", step: %{model: "claude-sonnet"}) |> render_submit()
    assert Routers.list_routers(u) == []
    v |> form("#setup-router", router: %{name: "First deployment"}) |> render_submit()
    [r] = Routers.list_routers(u)
    [step] = Routers.list_routing_steps(r)
    assert step.provider_key_id == key.id
    assert step.model == "claude-sonnet"
    assert Logs.list_logs(r) == []
    assert has_element?(v, "#setup-send")
    assert has_element?(v, "#setup-router-key")

    key_text =
      element(v, "#setup-router-key")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

    scope = DodoRouter.Accounts.Scope.for_user(u)
    [app] = DodoRouter.Applications.list(scope)
    assert String.starts_with?(key_text, "sk-dodo-app-")
    assert DodoRouter.Applications.Keys.authenticate(app.id, r.slug, key_text).id == r.id
    assert Routers.list_api_keys(scope, r.id) == []
    LogsFixtures.log_fixture(r, %{traffic_type: "playground"})
    refute has_element?(v, "#setup-delivered")
    LogsFixtures.log_fixture(r, %{status: "error", http_status: 429})
    assert has_element?(v, "#setup-failure")
    delivered = LogsFixtures.log_fixture(r, %{status: "success", latency_ms: 234})
    assert has_element?(v, "#setup-delivered", "234ms")
    assert has_element?(v, "#setup-trace[href^='/logs/#{delivered.id}?tab=trace']")
    assert has_element?(v, "#setup-integrations", "Claude Code")
    refute has_element?(v, "#setup-send")
    v |> element("#setup-client-codex") |> render_click()
    assert has_element?(v, "#setup-integrations pre", "/r/#{r.slug}/v1")
    refute has_element?(v, "#setup-integrations pre", key_text)
    assert has_element?(v, "#copy-config-codex")
  end

  test "additional routes never mint credentials or extend the first key", %{conn: c, user: user} do
    scope = DodoRouter.Accounts.Scope.for_user(user)
    [app] = DodoRouter.Applications.ensure_home(scope)
    {:ok, first, secret} = Routers.create_route(scope, app.id, %{name: "First"})
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "anthropic"})
    {:ok, v, _} = live(c, "/setup")
    v |> form("#setup-existing", connection: %{key_id: key.id}) |> render_submit()
    v |> form("#setup-model", step: %{model: "claude-sonnet"}) |> render_submit()
    v |> form("#setup-router", router: %{name: "Second"}) |> render_submit()
    refute has_element?(v, "#setup-router-key")
    assert has_element?(v, "#setup-existing-key[type=password]")
    assert has_element?(v, "a[href='/applications/#{app.id}/keys']")
    second = Enum.find(Routers.list_routers(user), &(&1.id != first.id))
    assert Routers.list_api_keys(scope, second.id) == []
    assert [issued] = DodoRouter.Applications.Keys.list(scope, app.id)
    assert issued.route_ids == [first.id]
    refute issued.all_routes
    refute DodoRouter.Applications.Keys.authenticate(app.id, second.slug, secret)
  end

  test "a stale or foreign key rolls back the new router and its client key", %{user: user} do
    scope = DodoRouter.Accounts.Scope.for_user(user)
    other = DodoRouter.AccountsFixtures.user_fixture()
    key = ProvidersFixtures.provider_key_fixture(other, %{provider_slug: "anthropic"})

    assert {:error, :missing_key} =
             Routers.create_configured_router(scope, "My app", key.id, "claude")

    assert Routers.list_routers(user) == []
  end

  test "backtracking preserves the selected model and allows switching accounts", %{
    conn: c,
    user: u
  } do
    key = ProvidersFixtures.provider_key_fixture(u, %{provider_slug: "anthropic"})
    {:ok, v, _} = live(c, "/setup")
    v |> form("#setup-existing", connection: %{key_id: key.id}) |> render_submit()
    v |> form("#setup-model", step: %{model: "claude-sonnet"}) |> render_submit()
    v |> element("#setup-router button[phx-click='back']") |> render_click()
    assert has_element?(v, "#setup-model input[value='claude-sonnet']")
    v |> element("#setup-model button[phx-click='back']") |> render_click()
    assert has_element?(v, "#setup-existing")
    assert Routers.list_routers(u) == []
  end

  test "other users' keys are rejected, a deleted key never creates a partial router", %{
    conn: c,
    user: u
  } do
    other = DodoRouter.AccountsFixtures.user_fixture()
    foreign = ProvidersFixtures.provider_key_fixture(other, %{provider_slug: "anthropic"})
    owned = ProvidersFixtures.provider_key_fixture(u, %{provider_slug: "anthropic"})
    {:ok, v, _} = live(c, "/setup")
    render_submit(v, "choose_key", %{connection: %{key_id: foreign.id}})
    refute has_element?(v, "#setup-model")
    v |> form("#setup-existing", connection: %{key_id: owned.id}) |> render_submit()
    v |> form("#setup-model", step: %{model: "test-model"}) |> render_submit()
    DodoRouter.Repo.delete!(owned)
    v |> form("#setup-router", router: %{name: "First deployment"}) |> render_submit()
    assert Routers.list_routers(u) == []
    refute has_element?(v, "#setup-send")
  end
end
