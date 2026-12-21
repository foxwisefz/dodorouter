defmodule DodoRouterWeb.RoutingChangeLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Applications, Routers, RoutersFixtures, ProvidersFixtures}
  alias DodoRouter.Routers.RoutingVersion

  setup :register_and_log_in_user

  setup %{user: user, scope: scope} do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "anthropic"})

    {:ok, _} =
      Routers.create_routing_step(router, %{
        provider: "anthropic",
        model: "opus",
        provider_key_id: key.id
      })

    {:ok, app} = Applications.save(scope, nil, "Walkbot", [router.id])
    change = change(scope, router.id, "sonnet")
    %{app: app, route: router.id, change: change}
  end

  defp change(scope, id, model) do
    baseline = RoutingVersion.live(scope, id)
    draft = %{baseline | steps: [%{hd(baseline.steps) | "model" => model}]}
    {:ok, version} = RoutingVersion.publish_with_version(scope, baseline, draft, [])
    version
  end

  test "review a shared route and undo as a new change", c do
    {:ok, _} = Applications.save(c.scope, nil, "Other app", [c.route])
    {:ok, routing, _} = live(c.conn, ~p"/applications/#{c.app.id}/routing")

    {:ok, history, _} =
      routing |> element("#routing-changes") |> render_click() |> follow_redirect(c.conn)

    {:ok, v, _} =
      history |> element("#change-#{c.change.id}") |> render_click() |> follow_redirect(c.conn)

    assert has_element?(v, "#production-impact")
    assert has_element?(v, "#awaiting-traffic")
    assert has_element?(v, "#routing-diff", "sonnet")
    v |> element("#review-rollback") |> render_click()
    assert has_element?(v, "#rollback-review", "Other app")
    assert hd(RoutingVersion.live(c.scope, c.route).steps)["model"] == "sonnet"

    {:ok, receipt, _} =
      v |> element("#confirm-rollback") |> render_click() |> follow_redirect(c.conn)

    assert has_element?(receipt, "#production-impact")
    assert hd(RoutingVersion.live(c.scope, c.route).steps)["model"] == "opus"
    assert [%{source: "rollback", source_id: id}, _] = RoutingVersion.history(c.scope, c.route)
    assert id == c.change.id
  end

  test "newer edits survive an open review", c do
    path = ~p"/applications/#{c.app.id}/changes/#{c.change.id}"
    {:ok, v, _} = live(c.conn, path)
    v |> element("#review-rollback") |> render_click()
    change(c.scope, c.route, "haiku")
    v |> element("#confirm-rollback") |> render_click()
    assert hd(RoutingVersion.live(c.scope, c.route).steps)["model"] == "haiku"
    {:ok, v, _} = live(c.conn, path)
    refute has_element?(v, "#review-rollback")
  end

  test "a new shared application requires another review", c do
    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}/changes/#{c.change.id}")
    v |> element("#review-rollback") |> render_click()
    {:ok, _} = Applications.save(c.scope, nil, "New audience", [c.route])
    v |> element("#confirm-rollback") |> render_click()
    assert [v] = RoutingVersion.history(c.scope, c.route)
    assert v.id == c.change.id
  end

  test "history pages have no overlapping changes", c do
    for i <- 1..20, do: change(c.scope, c.route, "model-#{i}")
    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}/changes")
    refute has_element?(v, "#change-#{c.change.id}")
    v |> element("a", "Older changes") |> render_click()
    assert has_element?(v, "#change-#{c.change.id}")
    refute has_element?(v, "a", "Older changes")
  end

  test "a different application's URL cannot open this receipt", c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = Applications.save(c.scope, nil, "Separate", [r.id])

    assert {:error, {:live_redirect, _}} =
             live(c.conn, ~p"/applications/#{app.id}/changes/#{c.change.id}")
  end
end
