defmodule DodoRouter.Applications.SignalsTest do
  use DodoRouter.DataCase, async: true
  import DodoRouter.AccountsFixtures
  import DodoRouter.RoutersFixtures
  alias DodoRouter.{Accounts.Scope, Applications.Signals, Logs.RequestLog}

  setup do
    scope = Scope.for_user(user_fixture())
    {route, _} = router_fixture(scope.user)
    %{scope: scope, route: route, now: DateTime.utc_now()}
  end

  defp logs(c, hours, n, attrs \\ %{}) do
    rows =
      for _ <- 1..n do
        Map.merge(
          %{
            request_id: Ecto.UUID.generate(),
            router_id: c.route.id,
            inserted_at: DateTime.add(c.now, hours, :hour),
            status: "success",
            traffic_type: "proxy",
            request_body: "private example",
            ttfb_ms: 200,
            list_cost_usd: Decimal.new("0.01")
          },
          attrs
        )
      end

    Repo.insert_all(RequestLog, rows)
  end

  test "compares adjacent days, ranks changes and excludes simulations, owners and other routes",
       c do
    {other, _} = router_fixture(c.scope.user)
    {foreign, _} = router_fixture()

    for route <- [other, foreign, c.route] do
      row = %{c | route: route}
      logs(row, -36, 25)
      logs(row, -2, 15, %{ttfb_ms: 700, list_cost_usd: Decimal.new("0.03")})
      logs(row, -2, 5, %{status: "fallback"})
      logs(row, -2, 5, %{status: "error", ttfb_ms: 10000})
    end

    logs(c, -2, 40, %{traffic_type: "playground"})
    logs(c, -50, 40)
    logs(c, 1, 40)

    signals = Signals.detect(c.scope, [c.route.id, foreign.id])
    assert Enum.map(signals, & &1["kind"]) == ~w(failure fallback latency cost)
    assert Enum.all?(signals, &(&1["router"] == c.route.slug and &1["router_id"] == c.route.id))
    refute Jason.encode!(signals) =~ "private example"
    [failure, _, wait, cost] = signals
    assert failure["evidence"]["current"] == %{"value" => 20.0, "observed" => 5, "total" => 25}
    assert wait["evidence"]["current"] == %{"value" => 700.0, "observed" => 20, "total" => 20}
    assert wait["evidence"]["previous"]["value"] == 200
    assert_in_delta cost["evidence"]["current"]["value"], 0.022, 0.000001
    assert [] == Signals.detect(c.scope, [])
  end

  test "requires enough requests and measurements in both windows", c do
    logs(c, -30, 26)
    logs(c, -3, 19, %{ttfb_ms: 900, list_cost_usd: Decimal.new("0.02")})
    assert [] == Signals.detect(c.scope, [c.route.id])
    logs(c, -3, 1, %{ttfb_ms: 900, list_cost_usd: Decimal.new("0.02")})
    logs(c, -3, 6, %{ttfb_ms: nil, list_cost_usd: nil})
    assert [] == Signals.detect(c.scope, [c.route.id])
  end

  test "suppresses small changes and normalizes event counts by traffic", c do
    logs(c, -36, 20, %{ttfb_ms: 100})
    logs(c, -2, 95, %{ttfb_ms: 150, list_cost_usd: Decimal.new("0.012")})
    logs(c, -2, 4, %{status: "error"})
    logs(c, -2, 1, %{status: "fallback"})
    assert [] == Signals.detect(c.scope, [c.route.id])
    logs(c, -2, 1, %{status: "error"})
    assert [] == Signals.detect(c.scope, [c.route.id])
    logs(c, -2, 1, %{status: "error"})
    assert [%{"kind" => "failure"}] = Signals.detect(c.scope, [c.route.id])
  end
end
