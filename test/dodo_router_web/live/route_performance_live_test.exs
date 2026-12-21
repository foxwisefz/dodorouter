defmodule DodoRouterWeb.RoutePerformanceLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias DodoRouter.RoutersFixtures
  alias DodoRouter.LogsFixtures
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Repo

  setup :register_and_log_in_user

  defp home_id(user) do
    [app] = DodoRouter.Applications.ensure_home(DodoRouter.Accounts.Scope.for_user(user))
    app.id
  end

  defp backdate(log, hours) do
    ts = DateTime.utc_now() |> DateTime.add(-hours * 3600, :second) |> DateTime.truncate(:second)

    {1, _} =
      Repo.update_all(from(l in RequestLog, where: l.id == ^log.id), set: [inserted_at: ts])

    log
  end

  test "only the application's own routes can be selected or measured", %{
    conn: conn,
    user: user,
    scope: scope
  } do
    {selected, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    LogsFixtures.log_fixture(other)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Private", [selected.id])
    {:ok, v, _} = live(conn, ~p"/applications/#{app.id}/costs/details?router_id=#{other.id}")
    refute has_element?(v, "#dashboard-router option[value='#{other.id}']")
    assert has_element?(v, "#request-outcomes-empty")

    {:ok, foreign} =
      DodoRouter.Applications.save(
        DodoRouter.AccountsFixtures.user_scope_fixture(),
        nil,
        "Hidden",
        []
      )

    assert {:error, {:redirect, %{to: "/applications"}}} =
             live(conn, ~p"/applications/#{foreign.id}/costs/details")
  end

  describe "Route performance" do
    test "shows empty state when no routers", %{conn: conn, user: user} do
      {:ok, _live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert html =~ "No routes in"
      assert html =~ "Add a route"
    end

    test "shows dashboard with router", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, _live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert html =~ "Route performance"
      assert html =~ router.name
    end

    test "shows stats when logs exist", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router)

      {:ok, live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert html =~ "Total Spend"
      assert has_element?(live, "#request-outcomes h2", "Request outcomes")
      assert has_element?(live, "#kpi-requests")
      assert has_element?(live, "#spend-chart")
      assert has_element?(live, "#requests-chart")
      assert has_element?(live, "#latency-chart")
      assert has_element?(live, "#provider-share")
    end

    test "can select different router", %{conn: conn, user: user} do
      {router1, _} = RoutersFixtures.router_fixture(user, %{name: "Router One"})
      {router2, _} = RoutersFixtures.router_fixture(user, %{name: "Router Two"})

      {:ok, live, _html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert render(live) =~ router1.name

      live
      |> form("#dashboard-router-form", router_id: router2.id)
      |> render_change()

      assert_patch(
        live,
        ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router2.id}&range=24h"
      )

      assert has_element?(live, "#dashboard-router option[selected][value='#{router2.id}']")
    end

    test "outcomes count recovered responses as delivered and open the matching requests", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      {other, _} = RoutersFixtures.router_fixture(user)

      for status <- ~w(success success fallback error) do
        LogsFixtures.log_fixture(router, %{status: status})
      end

      LogsFixtures.log_fixture(other, %{status: "error"})
      LogsFixtures.log_fixture(router, %{status: "error"}) |> backdate(2)
      LogsFixtures.log_fixture(router, %{status: "success", traffic_type: "playground"})

      {:ok, view, _} =
        live(
          conn,
          ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h"
        )

      assert has_element?(view, "#delivery-rate", "75%")
      assert has_element?(view, "#kpi-requests", "3 of 4 requests delivered")

      for {status, count} <- [{"success", 2}, {"fallback", 1}, {"error", 1}] do
        path = ~p"/logs?#{[router_id: router.id, range: "1h", status: status]}"
        assert has_element?(view, "a#outcome-#{status}[href='#{path}'] [data-count]", "#{count}")
      end
    end

    test "latest requests respect the selected window and link back from a trace", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      old = LogsFixtures.log_fixture(router, %{status: "error"}) |> backdate(2)
      recovered = LogsFixtures.log_fixture(router, %{status: "fallback"})

      dashboard_path =
        ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h"

      logs_path = ~p"/logs?#{[router_id: router.id, range: "1h"]}"
      {:ok, view, _} = live(conn, dashboard_path)

      refute has_element?(view, "#recent-request-#{old.id}")
      assert has_element?(view, "#dashboard-recent-requests a[href='#{logs_path}']")
      assert has_element?(view, "#recent-request-#{recovered.id}", recovered.final_model)

      {:ok, trace, _} =
        view
        |> element("#recent-request-#{recovered.id}")
        |> render_click()
        |> follow_redirect(conn)

      assert has_element?(trace, "#log-back-link[href='#{dashboard_path}']")
      assert has_element?(trace, "#trace-node-client-response")
    end

    test "a quiet window offers a way to inspect the router without implying a delivery rate", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router) |> backdate(2)

      {:ok, view, _} =
        live(
          conn,
          ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h"
        )

      assert has_element?(view, "#request-outcomes-empty", "No requests in the last hour")
      assert has_element?(view, "#request-outcomes-empty a[href='/routers/#{router.id}']")
      refute has_element?(view, "#delivery-rate")
      refute has_element?(view, "#spend-chart")

      view |> element("#range-picker button[phx-value-range='24h']") |> render_click()
      assert has_element?(view, "#delivery-rate", "100%")
      assert has_element?(view, "#kpi-requests", "1 of 1 request delivered")
    end

    test "a failed outcome opens only matching requests and preserves the investigation on return",
         %{
           conn: conn,
           user: user
         } do
      {router, _} = RoutersFixtures.router_fixture(user)
      failed = LogsFixtures.log_fixture(router, %{status: "error"})
      recovered = LogsFixtures.log_fixture(router, %{status: "fallback"})
      expired = LogsFixtures.log_fixture(router, %{status: "error"}) |> backdate(2)

      {:ok, overview, _} =
        live(
          conn,
          ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h"
        )

      {:ok, logs, _} =
        overview |> element("#outcome-error") |> render_click() |> follow_redirect(conn)

      assert has_element?(logs, "#logs-count", "1 request")
      refute has_element?(logs, "#logs-#{recovered.id}")
      refute has_element?(logs, "#logs-#{expired.id}")

      {:ok, trace, _} =
        logs |> element("#logs-#{failed.id}-open") |> render_click() |> follow_redirect(conn)

      assert has_element?(trace, "#trace-node-client-response")

      {:ok, returned, _} =
        trace |> element("#log-back-link") |> render_click() |> follow_redirect(conn)

      assert has_element?(returned, "#filters_router_id option[selected][value='#{router.id}']")
      assert has_element?(returned, "#filters_range option[selected][value='1h']")
      assert has_element?(returned, "#filters_status option[selected][value='error']")
      assert has_element?(returned, "#logs-#{failed.id}-open")
    end

    test "can change the time range", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router)

      {:ok, live, _html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      live
      |> element("#range-picker button[phx-value-range='7d']")
      |> render_click()

      assert_patch(
        live,
        ~p"/applications/#{home_id(user)}/costs/details?range=7d&router_id=#{router.id}"
      )

      assert render(live) =~ "Last 7 days"
    end

    test "can switch spend to list-price basis for plan traffic", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      # Subscription traffic: $0 actual, non-zero list price
      LogsFixtures.log_fixture(router, %{
        final_provider: "openai-codex",
        final_model: "chatgpt-5.5",
        estimated_cost_usd: Decimal.new("0"),
        list_cost_usd: Decimal.new("0.42")
      })

      {:ok, live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      # Actual basis: plan model has no spend, toggle is offered
      assert has_element?(live, "#cost-basis-picker")
      assert html =~ "saved by plans"

      live
      |> element("#cost-basis-picker button[phx-value-basis='list']")
      |> render_click()

      html = render(live)
      assert html =~ "List Value"
      assert html =~ "chatgpt-5.5"
    end

    test "finds an end user outside the top ten in the selected router and range", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      {other, _} = RoutersFixtures.router_fixture(user)

      for n <- 1..10 do
        LogsFixtures.log_fixture(router, %{end_user_id: "spender-#{n}", estimated_cost_usd: 1})
      end

      LogsFixtures.log_fixture(router, %{end_user_id: "customer-42", estimated_cost_usd: 0})

      LogsFixtures.log_fixture(router, %{end_user_id: "customer-42", estimated_cost_usd: 2})
      |> backdate(30)

      LogsFixtures.log_fixture(other, %{end_user_id: "customer-42", estimated_cost_usd: 8})

      {:ok, view, _} =
        live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}")

      refute has_element?(view, "#end-user-spend-rows td", "customer-42")

      view
      |> form("#end-user-spend-filter", lookup: %{end_user_id: "customer-42"})
      |> render_submit()

      assert has_element?(view, "#end-user-spend-rows td", "customer-42")
      assert has_element?(view, "#end-user-spend-rows td:last-child", "$0")
      assert has_element?(view, "#end-user-spend-rows td:nth-child(3)", "150")
      refute has_element?(view, "#end-user-spend-rows td", "spender-")

      view |> element("#range-picker button[phx-value-range='7d']") |> render_click()
      assert has_element?(view, "#end-user-spend-rows td:last-child", "$2.00")

      view |> form("#dashboard-router-form", router_id: other.id) |> render_change()
      assert has_element?(view, "#end-user-spend-rows td:last-child", "$8.00")
    end

    test "shows unknown per-user spend and applies the dashboard pricing basis", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router, %{end_user_id: "plan-user", list_cost_usd: 3})

      {:ok, view, _} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")
      assert has_element?(view, "#end-user-spend-rows td:last-child", "Unknown")

      view |> element("#cost-basis-picker button[phx-value-basis='list']") |> render_click()
      assert has_element?(view, "#end-user-spend-rows td:last-child", "$3.00")
    end

    test "KPI tiles show a signed delta against the immediately preceding window", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      # previous 24h window (24-48h ago): the baseline to compare against
      for _ <- 1..2 do
        LogsFixtures.log_fixture(router, %{
          latency_ms: 1000,
          estimated_cost_usd: Decimal.new("0.0100")
        })
        |> backdate(30)
      end

      # current 24h window: more requests, more spend, slower
      for _ <- 1..4 do
        LogsFixtures.log_fixture(router, %{
          latency_ms: 4000,
          estimated_cost_usd: Decimal.new("0.0200")
        })
      end

      {:ok, live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert has_element?(live, "#kpi-spend [data-kpi-delta]")
      assert has_element?(live, "#kpi-requests [data-kpi-delta]")
      assert has_element?(live, "#kpi-success [data-kpi-delta]")
      assert has_element?(live, "#kpi-latency [data-kpi-delta]")
      assert html =~ "vs prev 24h"
    end

    test "omits the delta rather than fabricate one when there is no prior window", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router)

      {:ok, live, _html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert has_element?(live, "#kpi-spend", "no prior data")
      refute has_element?(live, "[data-kpi-delta]", "%")
    end

    test "hides cost-basis toggle when no list pricing recorded", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router, %{estimated_cost_usd: Decimal.new("0.10")})

      {:ok, live, _html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      refute has_element?(live, "#cost-basis-picker")
    end

    test "lists recent sessions with stats", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      LogsFixtures.log_fixture(router, %{
        session_id: "sess-abc",
        session_name: "Refactor run",
        estimated_cost_usd: Decimal.new("0.25")
      })

      {:ok, live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert has_element?(live, "#recent-sessions")
      assert html =~ "Refactor run"
      refute has_element?(live, "#sessions-config-hint")
    end

    test "shows session config hint when router never saw a session", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router)

      {:ok, live, html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      assert has_element?(live, "#sessions-config-hint")
      assert html =~ "x-session-id"
      assert html =~ "x-session-name"
    end

    test "can toggle spend chart to table view", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      LogsFixtures.log_fixture(router)

      {:ok, live, _html} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")

      live
      |> element("button[phx-click='spend_view'][phx-value-view='table']")
      |> render_click()

      refute has_element?(live, "#spend-chart")
    end
  end
end
