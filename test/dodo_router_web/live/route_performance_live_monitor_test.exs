defmodule DodoRouterWeb.RoutePerformanceLiveMonitorTest do
  use DodoRouterWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias DodoRouter.{LogsFixtures, Repo, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog

  setup :register_and_log_in_user

  defp home_id(user) do
    [app] = DodoRouter.Applications.ensure_home(DodoRouter.Accounts.Scope.for_user(user))
    app.id
  end

  defp sample(router, minutes_ago, attrs \\ %{}) do
    log = LogsFixtures.log_fixture(router, attrs)
    at = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)
    Repo.update_all(from(l in RequestLog, where: l.id == ^log.id), set: [inserted_at: at])
    log
  end

  test "fleet sorts affected routers before healthy and idle rows, scoped to owned proxy traffic",
       %{conn: conn, user: user} do
    {idle, _} = RoutersFixtures.router_fixture(user, %{name: "A new router"})
    {good, _} = RoutersFixtures.router_fixture(user)
    {affected, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()
    sample(foreign, 5, %{status: "error"})
    sample(idle, 5, %{traffic_type: "playground", status: "error"})
    sample(good, 5)
    sample(affected, 5, %{status: "error"})
    sample(affected, 4, %{status: "fallback"})
    sample(affected, 90, %{status: "error"})

    {:ok, view, _} =
      live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=all&range=1h")

    refute has_element?(view, "#fleet-#{foreign.id}")
    assert has_element?(view, "#fleet-#{affected.id}:first-child", "1 of 2")
    assert has_element?(view, "#fleet-#{affected.id}", "50%")
    assert has_element?(view, "#fleet-#{good.id}", "All delivered")
    assert has_element?(view, "#fleet-#{idle.id}", "No traffic")

    assert has_element?(
             view,
             "#fleet-#{affected.id} a[href='/applications/#{home_id(user)}/costs/details?router_id=#{affected.id}&range=1h']"
           )

    view |> element("#range-picker button[phx-value-range='24h']") |> render_click()
    assert has_element?(view, "#fleet-#{affected.id}", "1 of 3")
    sample(idle, 1)
    send(view.pid, :refresh)
    assert has_element?(view, "#fleet-#{idle.id}", "1 of 1")
    view |> element("#fleet-#{affected.id} a") |> render_click()
    assert has_element?(view, "#kpi-requests", "1 of 3 requests delivered")
    view |> form("#dashboard-router-form", router_id: "all") |> render_change()
    assert has_element?(view, "#fleet-#{affected.id}", "1 of 3")
  end

  test "incidents group neighboring issues and show affected requests, recoveries, and evidence",
       %{conn: conn, user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    attempt = [%{"provider" => "anthropic", "http_status" => 429, "status" => "error"}]
    sample(router, 45, %{status: "error", http_status: 503})
    sample(router, 7, %{status: "error", attempted_steps: attempt})
    ok = sample(router, 6)
    fallback = sample(router, 5, %{status: "fallback", attempted_steps: attempt})
    sample(router, 4, %{traffic_type: "playground", status: "error"})

    {:ok, view, _} =
      live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h")

    assert has_element?(view, "#incidents", "anthropic")
    assert has_element?(view, "#incidents", "429")
    assert has_element?(view, "#incidents", "2 affected")
    assert has_element?(view, "#incidents", "1 recovered")
    assert has_element?(view, "#incidents", "1 affected")

    assert has_element?(view, "#incidents", "3 requests in this interval")

    assert has_element?(
             view,
             "#incidents a[href*='from='][href*='to='][href*='router_id=#{router.id}']"
           )

    {:ok, logs, _} =
      view
      |> element("#incident-list details:first-child a")
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(logs, "#logs-count", "2 requests")
    assert has_element?(logs, "#logs-#{fallback.id}")
    refute has_element?(logs, "#logs-#{ok.id}")
  end

  test "cache comparison ignores playground activity and rates count only priced requests", %{
    conn: conn,
    user: user
  } do
    {router, _} = RoutersFixtures.router_fixture(user)
    sample(router, 80, %{cache_read_tokens: 75, estimated_cost_usd: Decimal.new(2)})
    sample(router, 10, %{cache_read_tokens: 50, estimated_cost_usd: Decimal.new(1)})
    sample(router, 10, %{traffic_type: "playground", cache_read_tokens: 100})

    {:ok, view, _} =
      live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h")

    assert has_element?(view, "#kpi-cache", "50.0%")
    assert has_element?(view, "#kpi-cache", "75.0%")
    assert has_element?(view, "#kpi-spend", "$1.00 per delivery")
    sample(router, 5)
    send(view.pid, :refresh)
    assert has_element?(view, "#kpi-spend", "Unknown")
  end

  test "unusual silence requires sustained comparable activity and clears on refresh", %{
    conn: conn,
    user: user
  } do
    {router, _} = RoutersFixtures.router_fixture(user)
    for day <- 1..6, _ <- 1..10, do: sample(router, 1440 * day + 5)

    {:ok, view, _} =
      live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h")

    refute has_element?(view, "#health-summary", "Unusually quiet")
    for _ <- 1..10, do: sample(router, 1440 * 7 + 5)
    send(view.pid, :refresh)
    assert has_element?(view, "#health-summary", "Unusually quiet")
    assert has_element?(view, "#health-summary", "15 minutes")
    sample(router, 1)
    send(view.pid, :refresh)
    refute has_element?(view, "#health-summary", "Unusually quiet")
  end

  test "compares latency only with sufficient measurements and explains spend on the selected basis",
       %{conn: conn, user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)

    for _ <- 1..20 do
      sample(router, 80, %{
        estimated_cost_usd: Decimal.new("0.10"),
        list_cost_usd: Decimal.new("0.15")
      })

      sample(router, 10, %{
        latency_ms: 2000,
        estimated_cost_usd: Decimal.new("0.20"),
        list_cost_usd: Decimal.new("0.10")
      })
    end

    {:ok, view, _} =
      live(conn, ~p"/applications/#{home_id(user)}/costs/details?router_id=#{router.id}&range=1h")

    assert has_element?(view, "#health-summary", "Slower")
    assert has_element?(view, "#health-summary", "500ms")
    assert has_element?(view, "#spend-drivers", "test-model")
    assert has_element?(view, "#spend-drivers", "+$2.00")
    view |> element("button[phx-value-basis='list']") |> render_click()
    assert has_element?(view, "#spend-drivers", "−$1.00")
    sample(router, 4, %{list_cost_usd: nil})
    send(view.pid, :refresh)
    assert has_element?(view, "#spend-drivers", "incomplete")
    refute has_element?(view, "#spend-drivers", "−$1.00")
  end
end
