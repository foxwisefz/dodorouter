defmodule DodoRouterWeb.RouterLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias DodoRouter.RoutersFixtures

  setup :register_and_log_in_user

  test "warns on existing GPT-Live steps and prevents selecting the incompatible transport", %{
    conn: conn,
    user: user
  } do
    alias DodoRouter.Routers.RoutingStep
    {router, _} = RoutersFixtures.router_fixture(user)

    step =
      DodoRouter.Repo.insert!(%RoutingStep{
        router_id: router.id,
        provider: "openai-codex",
        model: "gpt-live-unknown",
        position: 0
      })

    {:ok, view, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(view, "#unsupported-live-#{step.id}", "gpt-realtime-2.1")

    for provider <- ["openai", "openai-codex"] do
      assert RoutingStep.changeset(%RoutingStep{}, %{provider: provider, model: "gpt-live-1.2"}).valid?

      cs = RoutingStep.changeset(%RoutingStep{}, %{provider: provider, model: "gpt-live-unknown"})
      assert {"GPT-Live" <> _, _} = cs.errors[:model]
    end

    assert RoutingStep.changeset(step, %{model: "gpt-realtime-2.1"}).valid?
  end

  test "the owner can explicitly enable and disable GPT-Live tools", %{conn: conn, user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)

    for {value, stored} <- [{"gpt-6-luna", "gpt-6-luna"}, {"", nil}] do
      {:ok, view, _} = live(conn, ~p"/routers/#{router}/edit")
      assert has_element?(view, "#router-form", "GPT-Live tool backend")
      view |> form("#router-form", router: %{gpt_live_backend: value}) |> render_submit()
      assert DodoRouter.Routers.get_router!(user, router.id).gpt_live_backend == stored
    end
  end

  describe "Index" do
    test "legacy index opens application routing", %{conn: conn, user: user} do
      {router, _} = RoutersFixtures.router_fixture(user)
      assert {:error, {:redirect, %{to: to}}} = live(conn, "/routers")
      scope = DodoRouter.Accounts.Scope.for_user(user)
      [app] = DodoRouter.Applications.list(scope)
      assert to == "/applications/#{app.id}/routing"
      assert hd(DodoRouter.Applications.get(scope, app.id).routers).id == router.id
    end

    test "only adds a route to the selected application", %{conn: conn, user: user} do
      scope = DodoRouter.Accounts.Scope.for_user(user)
      {:ok, first} = DodoRouter.Applications.save(scope, nil, "First", [])
      {:ok, target} = DodoRouter.Applications.save(scope, nil, "Second", [])
      {:ok, view, _} = live(conn, "/routers/new?application_id=#{target.id}")
      view |> form("#router-form", router: %{name: "Writing"}) |> render_submit()
      assert has_element?(view, "#new-application-key")
      assert [%{name: "Writing"}] = DodoRouter.Applications.get(scope, target.id).routers
      assert [] == DodoRouter.Applications.get(scope, first.id).routers
    end

    test "foreign application cannot receive routes", %{conn: conn, user: user} do
      other = DodoRouter.Accounts.Scope.for_user(DodoRouter.AccountsFixtures.user_fixture())
      {:ok, app} = DodoRouter.Applications.save(other, nil, "Other", [])

      assert {:error, {:redirect, %{to: "/applications"}}} =
               live(conn, "/routers/new?application_id=#{app.id}")

      assert {:error, :missing_application} =
               DodoRouter.Routers.create_route(
                 DodoRouter.Accounts.Scope.for_user(user),
                 app.id,
                 %{"name" => "Forged"}
               )
    end

    test "creates a new router", %{conn: conn} do
      {:ok, live, _html} = live(conn, ~p"/routers/new")

      live
      |> form("#router-form", router: %{name: "Test Router"})
      |> render_submit()

      assert has_element?(live, "#new-application-key", "sk-dodo-app-")
      assert has_element?(live, "#continue-route")
    end

    test "invisible slug errors surface in the create modal", %{conn: conn} do
      {:ok, live, _html} = live(conn, ~p"/routers/new")

      html =
        live
        |> form("#router-form", router: %{name: "ab"})
        |> render_submit()

      # "ab" derives a 2-char slug, which fails the min-length validation on
      # a field the form doesn't render — the error must still be visible.
      assert html =~ "URL name"
    end

    test "deletes from route settings", %{conn: conn, user: user} do
      {router, _} = RoutersFixtures.router_fixture(user)
      {:ok, view, _} = live(conn, "/routers/#{router.id}/edit")
      view |> element("#delete-route") |> render_click()
      assert_redirect(view)
      refute DodoRouter.Routers.get_router(user, router.id)
    end
  end

  describe "Show" do
    test "latency stat shows p95 with p50 subtext, not a bare mean", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      for _ <- 1..20 do
        DodoRouter.LogsFixtures.log_fixture(router, %{latency_ms: 100})
      end

      DodoRouter.LogsFixtures.log_fixture(router, %{latency_ms: 10_000})

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}")

      assert html =~ "p95 Latency"
      refute html =~ "Avg Latency"
    end

    test "KPI row renders via the shared stat_tile component", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}")

      assert has_element?(live, "#router-requests")
      assert has_element?(live, "#router-success")
      assert has_element?(live, "#router-tokens")
      assert has_element?(live, "#router-latency")
      refute has_element?(live, ".stat-card")
    end

    test "routing steps show their share of traffic and error rate", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, step_a} =
        DodoRouter.Routers.create_routing_step(router, %{
          provider: "zai",
          model: "glm-4.6"
        })

      {:ok, step_b} =
        DodoRouter.Routers.create_routing_step(router, %{
          provider: "moonshot",
          model: "kimi-k2"
        })

      # step A errors, falls back to step B — one served request each
      DodoRouter.LogsFixtures.log_fixture(router, %{
        status: "fallback",
        attempted_steps: [
          %{"step_id" => step_a.id, "status" => "error"},
          %{"step_id" => step_b.id, "status" => "success"}
        ]
      })

      # step A alone serves this one cleanly
      DodoRouter.LogsFixtures.log_fixture(router, %{
        status: "success",
        attempted_steps: [
          %{"step_id" => step_a.id, "status" => "success"}
        ]
      })

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}")

      assert html =~ ~s(data-step-id="#{step_a.id}")
      assert html =~ ~s(data-step-share="50%")
      assert html =~ ~s(data-step-errors="1")

      assert html =~ ~s(data-step-id="#{step_b.id}")
      assert html =~ ~s(data-step-share="50%")
    end

    test "a step with no traffic in the window is dimmed, not silently zero", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, unused_step} =
        DodoRouter.Routers.create_routing_step(router, %{
          provider: "zai",
          model: "glm-4.6"
        })

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}")

      assert html =~ ~s(data-step-id="#{unused_step.id}")
      assert html =~ "no traffic in 24h"
    end
  end
end
