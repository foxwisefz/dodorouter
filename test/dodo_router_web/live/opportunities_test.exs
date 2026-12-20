defmodule DodoRouterWeb.OpportunitiesTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Applications, RoutersFixtures, Repo, Logs.RequestLog}
  alias DodoRouter.Applications.Opportunities

  setup :register_and_log_in_user

  setup c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [r.id])
    %{app: app, route: r}
  end

  test "a developer can inspect the affected requests or hand the same question to an agent", c do
    for hours <- [2, 26], i <- 1..25 do
      Repo.insert!(%RequestLog{
        router_id: c.route.id,
        request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.add(DateTime.utc_now(), -hours, :hour),
        status: if(hours == 2 and i <= 8, do: "error", else: "success")
      })
    end

    change =
      Repo.insert!(%DodoRouter.Routers.RoutingVersion{
        router_id: c.route.id,
        steps: [],
        fail_on_context_overflow: true,
        after_steps: [],
        after_fail_on_context_overflow: false
      })

    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}")
    render_async(v, 5000)
    assert has_element?(v, "#opportunities", "8 of 25")
    assert has_element?(v, "#opportunities [style='width: 32.0%']")

    assert has_element?(
             v,
             "#opportunities a[href='/applications/#{c.app.id}/changes/#{change.id}']"
           )

    v |> element("#opportunities button", "Refresh") |> render_click()
    render_async(v, 5000)

    assert has_element?(
             v,
             "#opportunities [data-copy*='list_opportunities'][data-copy*='#{c.app.id}']"
           )

    {:ok, logs, _} =
      v
      |> element("#opportunities a[href*='status=error']")
      |> render_click()
      |> follow_redirect(c.conn)

    assert render(logs) =~ c.route.name

    assert :error =
             Opportunities.list(c.scope, c.app.id, [Ecto.UUID.generate()], include_trials: false)
  end

  test "an empty application explains the evidence needed and offers a next step", c do
    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}")
    render_async(v, 5000)
    assert has_element?(v, "#opportunities", "20")
    assert has_element?(v, "#opportunities a[href='/applications/#{c.app.id}/routing']")
  end

  test "a cost increase leads to a matched, unexecuted comparison on the same route", c do
    key = DodoRouter.ProvidersFixtures.provider_key_fixture(c.user, %{provider_slug: "openai"})

    for {id, price} <- [{"story-baseline", 5}, {"story-alternative", 1}] do
      {:ok, _} =
        DodoRouter.Models.create_model(%{
          provider_slug: "openai",
          model_id: id,
          display_name: id,
          input_price_per_million: 1,
          output_price_per_million: price
        })
    end

    for hours <- [2, 26], _ <- 1..24 do
      Repo.insert!(%RequestLog{
        router_id: c.route.id,
        request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.add(DateTime.utc_now(), -hours, :hour),
        status: "success",
        list_cost_usd: Decimal.new(if(hours == 2, do: "0.05", else: "0.02"))
      })
    end

    DodoRouter.LogsFixtures.log_with_session(c.route, "story", %{
      final_provider: "openai",
      final_model: "story-baseline",
      attempted_steps: [
        %{
          "status" => "success",
          "provider_key_id" => key.id,
          "provider" => "openai",
          "model" => "story-baseline"
        }
      ],
      request_body: Jason.encode!(%{messages: [%{role: "user", content: "Tell me a story"}]})
    })

    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}")
    render_async(v, 5000)
    assert has_element?(v, "#opportunities", "Mean list cost")

    {:ok, ideas, _} =
      v |> element("a", "See a test idea") |> render_click() |> follow_redirect(c.conn)

    render_async(ideas, 5000)
    assert has_element?(ideas, "#experiment-discovery", "Mean list cost")

    {:ok, plan, _} =
      ideas |> element("#suggest-cost") |> render_click() |> follow_redirect(c.conn)

    render_async(plan, 5000)
    assert has_element?(plan, "#goal-cost[aria-pressed=true]")
    assert has_element?(plan, "#experience-path", "story-baseline")
    assert render(plan) =~ "story-alternative"
    assert DodoRouter.Routers.RoutingVersion.history(c.scope, c.route.id) == []
  end
end
