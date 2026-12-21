defmodule DodoRouter.Routers.ImpactTest do
  use DodoRouter.DataCase, async: true
  import DodoRouter.AccountsFixtures
  import DodoRouter.RoutersFixtures
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog}
  alias DodoRouter.Routers.{Impact, RoutingVersion}
  alias DodoRouterWeb.ProductionImpact

  setup do
    scope = Scope.for_user(user_fixture())
    {router, _} = router_fixture(scope.user)
    {other, _} = router_fixture(scope.user)

    %{
      scope: scope,
      router: router,
      other: other,
      at: DateTime.add(DateTime.utc_now(), -48, :hour)
    }
  end

  defp version(router, at, opts \\ []) do
    Repo.insert!(
      struct!(
        RoutingVersion,
        Keyword.merge(
          [
            router_id: router.id,
            inserted_at: at,
            steps: [],
            fail_on_context_overflow: true,
            after_steps: [],
            after_fail_on_context_overflow: false
          ],
          opts
        )
      )
    )
  end

  defp log(router, at, attrs \\ []) do
    Repo.insert!(
      struct!(
        RequestLog,
        Keyword.merge(
          [
            router_id: router.id,
            request_id: Ecto.UUID.generate(),
            inserted_at: at,
            status: "success",
            latency_ms: 500,
            request_body: "PRIVATE"
          ],
          attrs
        )
      )
    )
  end

  test "equal windows stop at neighboring changes, exclude non-production traffic and retain coverage",
       c do
    version(c.router, DateTime.add(c.at, -2, :hour))
    version(c.other, DateTime.add(c.at, -10, :second))
    selected = version(c.router, c.at)
    version(c.router, DateTime.add(c.at, 1, :hour))
    log(c.router, DateTime.add(c.at, -3601, :second))

    log(c.router, DateTime.add(c.at, -3600, :second),
      ttfb_ms: 150,
      list_cost_usd: Decimal.new("0.04")
    )

    log(c.router, DateTime.add(c.at, -1, :microsecond), status: "error", ttfb_ms: 999)
    log(c.router, c.at, status: "fallback", ttfb_ms: 100, list_cost_usd: Decimal.new("0.03"))

    log(c.router, DateTime.add(c.at, 1, :second),
      ttfb_ms: 200,
      list_cost_usd: Decimal.new("0.01")
    )

    log(c.router, DateTime.add(c.at, 2, :second), latency_ms: nil)
    log(c.router, DateTime.add(c.at, 3600, :second))
    log(c.router, c.at, traffic_type: "playground")
    log(c.other, c.at)
    assert {:ok, r} = Impact.fetch(c.scope, selected.id)
    assert r.status == "superseded"
    assert r.window_ms == 3_600_000
    assert r.before.to == r.after.from and r.after.from == DateTime.to_iso8601(c.at)

    assert %{
             requests: 2,
             failed: 1,
             timed: 1,
             median_wait_ms: 150.0,
             priced: 1,
             mean_list_cost_usd: 0.04
           } = r.before

    assert %{
             requests: 3,
             recovered: 1,
             timed: 2,
             median_wait_ms: 150.0,
             priced: 2,
             mean_list_cost_usd: 0.02,
             crossing: 1,
             missing_latency: 1
           } = r.after

    refute Jason.encode!(r) =~ "PRIVATE"

    app_id = Ecto.UUID.generate()
    html = render_component(&ProductionImpact.panel/1, report: r, app_id: app_id)

    for {id, side} <- [{"before", r.before}, {"after", r.after}] do
      [href] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#impact-#{id}-logs")
        |> LazyHTML.attribute("href")

      assert URI.parse(href).path == "/logs"

      assert URI.decode_query(URI.parse(href).query) == %{
               "application_id" => app_id,
               "router_id" => c.router.id,
               "from" => side.from,
               "to" => side.to
             }
    end
  end

  test "a sparse live change stays readable with a capped window and no manufactured zeros", c do
    selected = version(c.router, c.at)
    log(c.router, c.at, estimated_cost_usd: Decimal.new(0))
    assert {:ok, r} = Impact.fetch(c.scope, selected.id)
    assert r.status == "live"
    assert r.window_ms == 86_400_000
    assert r.before.requests == 0
    assert r.after.requests == 1
    assert is_nil(r.after.median_wait_ms)
    assert is_nil(r.after.mean_list_cost_usd)
    html = render_component(&ProductionImpact.panel/1, report: r, app_id: Ecto.UUID.generate())
    refute html =~ "$0"
    assert html =~ "No requests"
  end

  test "legacy versions, mismatched snapshots, ownership and invalid IDs", c do
    legacy = version(c.router, c.at, after_steps: nil, after_fail_on_context_overflow: nil)
    assert {:ok, %{status: "unverified"}} = Impact.fetch(c.scope, legacy.id)
    assert :error = Impact.fetch(Scope.for_user(user_fixture()), legacy.id)
    assert :error = Impact.fetch(c.scope, "bogus")
    assert :error = Impact.fetch(c.scope, Ecto.UUID.generate())

    changed =
      version(c.router, DateTime.add(c.at, 1, :hour), after_fail_on_context_overflow: true)

    assert {:ok, %{status: "superseded", window_ms: 3_600_000}} =
             Impact.fetch(c.scope, changed.id)
  end

  test "tied timestamps never double-count the same request or claim that either version is live",
       c do
    a = version(c.router, c.at)
    b = version(c.router, c.at)
    log(c.router, c.at)

    for id <- [a.id, b.id] do
      assert {:ok,
              %{status: "unverified", window_ms: 0, before: %{requests: 0}, after: %{requests: 0}}} =
               Impact.fetch(c.scope, id)
    end
  end

  test "a new change cannot borrow hours of traffic from before its publication", c do
    fresh = version(c.router, DateTime.add(DateTime.utc_now(), -2, :second))
    log(c.router, DateTime.add(fresh.inserted_at, -300, :second))
    assert {:ok, r} = Impact.fetch(c.scope, fresh.id)
    assert r.window_ms in 2_000..60_000
    assert r.before.requests == 0
  end
end
