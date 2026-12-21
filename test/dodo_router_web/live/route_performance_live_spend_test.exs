defmodule DodoRouterWeb.RoutePerformanceLiveSpendTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Ecto.Query
  alias DodoRouter.{Models, Repo, LogsFixtures, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog

  setup :register_and_log_in_user

  defp home_id(user) do
    [app] = DodoRouter.Applications.ensure_home(DodoRouter.Accounts.Scope.for_user(user))
    app.id
  end

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router}
  end

  defp sample(router, hours, cost, attrs \\ %{}) do
    attrs =
      Map.merge(%{estimated_cost_usd: Decimal.new(cost), list_cost_usd: Decimal.new(cost)}, attrs)

    log = LogsFixtures.log_fixture(router, attrs)

    Repo.update_all(from(l in RequestLog, where: l.id == ^log.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -hours, :hour)]
    )

    log
  end

  test "cache share normalizes each provider before combining traffic", %{
    conn: c,
    router: router,
    user: user
  } do
    sample(router, 2, "1", %{
      final_provider: "anthropic",
      prompt_tokens: 10,
      cache_read_tokens: 90
    })

    sample(router, 1, "1", %{final_provider: "openai", prompt_tokens: 100, cache_read_tokens: 10})
    {:ok, view, _} = live(c, ~p"/applications/#{home_id(user)}/costs/details")
    assert has_element?(view, "#kpi-cache", "50.0%")
  end

  test "separates volume, entrant mix and remaining per-call changes", %{
    conn: c,
    router: router,
    user: user
  } do
    sample(router, 26, "1")
    sample(router, 2, "2")
    sample(router, 1, "3", %{final_model: "new"})
    {:ok, view, _} = live(c, ~p"/applications/#{home_id(user)}/costs/details")
    assert has_element?(view, "#effect-volume", "+$1.00")
    assert has_element?(view, "#effect-mix", "+$2.00")
    assert has_element?(view, "#effect-other", "+$1.00")
    refute has_element?(view, "#monthly-equivalent")
    refute has_element?(view, "#cache-opportunity")
  end

  test "attributes context and cache at matching prices and suppresses paid savings on plan traffic",
       %{conn: c, router: router, user: user} do
    model = "cost-example-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Models.create_model(%{
        provider_slug: "openai",
        model_id: model,
        display_name: "example",
        input_price_per_million: 10,
        cache_read_price_per_million: 2,
        output_price_per_million: 10
      })

    attrs = %{
      final_model: model,
      final_provider: "openai",
      completion_tokens: 0,
      cache_write_tokens: 0
    }

    for i <- 1..20 do
      sample(
        router,
        24 + i,
        "0.6",
        Map.merge(attrs, %{prompt_tokens: 100_000, cache_read_tokens: 50_000})
      )

      sample(router, i, "2", Map.merge(attrs, %{prompt_tokens: 200_000, cache_read_tokens: 0}))
    end

    {:ok, view, _} = live(c, ~p"/applications/#{home_id(user)}/costs/details")
    assert has_element?(view, "#effect-context", "+$12.00")
    assert has_element?(view, "#effect-cache", "+$16.00")
    assert has_element?(view, "#cache-opportunity", "$16.00")
    assert has_element?(view, "#cache-opportunity", "$480.00")
    assert has_element?(view, "#monthly-equivalent", "$1.2K")

    Repo.update_all(from(l in RequestLog, where: l.router_id == ^router.id),
      set: [estimated_cost_usd: Decimal.new(0)]
    )

    send(view.pid, :refresh)
    refute has_element?(view, "#cache-opportunity")
    view |> element("button[phx-value-basis='list']") |> render_click()
    assert has_element?(view, "#effect-cache", "+$16.00")
    refute has_element?(view, "#cache-opportunity")
  end

  test "inspect unusually costly requests and sessions without mixing unpriced, foreign or playground traffic",
       %{conn: c, router: router, user: user} do
    for i <- 1..21, do: sample(router, 1, "1", %{session_id: "ordinary-#{i}"})
    big = sample(router, 1, "8", %{session_id: "expensive"})
    sample(router, 1, "100", %{session_id: "hidden", traffic_type: "playground"})
    sample(router, 1, "80", %{session_id: "incomplete"})
    sample(router, 1, "1", %{session_id: "incomplete", estimated_cost_usd: nil})
    {other, _} = RoutersFixtures.router_fixture()
    sample(other, 1, "200", %{session_id: "outside"})
    {:ok, view, _} = live(c, ~p"/applications/#{home_id(user)}/costs/details")
    view |> element("#inspect-costs") |> render_click()
    assert has_element?(view, "#cost-outliers a[href*='/logs/#{big.id}']")
    assert has_element?(view, "#cost-outliers a[href*='/sessions/expensive']")
    assert has_element?(view, "#cost-outliers", "8×")
    refute has_element?(view, "#cost-outliers", "hidden")
    refute has_element?(view, "#cost-outliers", "outside")
    refute has_element?(view, "#cost-outliers", "incomplete")
    view |> element("#range-picker button[phx-value-range='7d']") |> render_click()
    refute has_element?(view, "#cost-outliers")
  end
end
