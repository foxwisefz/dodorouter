defmodule DodoRouterWeb.RoutingDraftTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Routers, RoutersFixtures, ProvidersFixtures}

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "anthropic"})

    [first, second] =
      for model <- ["opus", "sonnet"] do
        {:ok, step} =
          Routers.create_routing_step(router, %{
            provider: "anthropic",
            model: model,
            provider_key_id: key.id
          })

        step
      end

    %{router: router, first: first, second: second}
  end

  test "draft combines changes, preserves existing step IDs and can restore a deleted step", %{
    conn: conn,
    router: r,
    first: a,
    second: b
  } do
    {:ok, view, _} = live(conn, ~p"/routers/#{r}")
    assert has_element?(view, "#test-step-#{a.id}")
    render_click(view, "move_step_down", %{id: a.id})
    assert has_element?(view, "#routing-draft", "sonnet")
    render_click(view, "delete_step", %{id: a.id})
    render_change(view, "toggle_fail_on_context_overflow", %{fail_on_context_overflow: "true"})
    assert ids(r) == [a.id, b.id]
    view |> element("#apply-routing") |> render_click()
    assert ids(r) == [b.id]
    {:ok, view, _} = live(conn, ~p"/routers/#{r}")
    view |> element("#routing-history button") |> render_click()
    assert ids(r) == [b.id]
    view |> element("#apply-routing") |> render_click()
    assert ids(r) == [a.id, b.id]
    refute DodoRouter.Repo.reload!(r).fail_on_context_overflow
  end

  test "stale browser cannot overwrite another editor", %{conn: conn, router: r, first: a} do
    {:ok, view, _} = live(conn, ~p"/routers/#{r}")
    render_click(view, "delete_step", %{id: a.id})
    {:ok, _} = Routers.update_routing_step(a, %{model: "new-model"})
    assert view |> element("#apply-routing") |> render_click() =~ "changed elsewhere"
    assert Routers.get_routing_step!(r, a.id).model == "new-model"
  end

  test "dropping a step edits only a draft and discard restores the original", %{
    conn: conn,
    router: r,
    first: a,
    second: b
  } do
    {:ok, view, _} = live(conn, ~p"/routers/#{r}")
    render_hook(view, "drop_step", %{id: a.id, target: b.id})
    assert has_element?(view, "#routing-steps > [data-step-id='#{b.id}']:first-child")
    view |> element("#discard-routing") |> render_click()
    assert has_element?(view, "#routing-steps > [data-step-id='#{a.id}']:first-child")
    assert ids(r) == [a.id, b.id]
  end

  test "delivery rate preserves fractional percentage and list prices show both directions", %{
    conn: c,
    router: r
  } do
    for status <- ~w(success success error),
        do: DodoRouter.LogsFixtures.log_fixture(r, %{status: status})

    {:ok, _} =
      DodoRouter.Models.upsert_model(%{
        provider_slug: "anthropic",
        model_id: "opus",
        display_name: "Opus",
        input_price_per_million: Decimal.new("5"),
        output_price_per_million: Decimal.new("25"),
        last_seen_at: DateTime.utc_now()
      })

    {:ok, view, _} = live(c, ~p"/routers/#{r}")
    assert has_element?(view, "#router-success", "66.7%")
    assert has_element?(view, "#routing-steps", "$5 in / $25 out per 1M tokens")
  end

  test "history and changes stay scoped to the owner and reject foreign provider keys", %{
    router: router,
    user: user,
    first: a,
    second: b
  } do
    alias DodoRouter.Accounts.Scope
    alias DodoRouter.Routers.RoutingVersion
    scope = Scope.for_user(user)
    other = DodoRouter.AccountsFixtures.user_fixture()
    foreign = ProvidersFixtures.provider_key_fixture(other, %{provider_slug: "anthropic"})
    baseline = RoutingVersion.snapshot(router, [a, b])
    swapped = RoutingVersion.snapshot(router, [b, a])
    bad = RoutingVersion.snapshot(router, [%{a | provider_key_id: foreign.id}])
    assert {:error, :invalid_key} = RoutingVersion.publish(scope, baseline, bad)
    assert {:error, :stale} = RoutingVersion.publish(Scope.for_user(other), baseline, swapped)
    assert RoutingVersion.history(scope, router.id) == []
    assert {:ok, _} = RoutingVersion.publish(scope, baseline, swapped)
    assert ids(router) == [b.id, a.id]
    assert [_] = RoutingVersion.history(scope, router.id)
    assert [] = RoutingVersion.history(Scope.for_user(other), router.id)
  end

  test "an invalid later step rolls back both history and the earlier edits", %{
    router: router,
    user: user,
    first: a,
    second: b
  } do
    alias DodoRouter.Routers.RoutingVersion
    scope = DodoRouter.Accounts.Scope.for_user(user)
    baseline = RoutingVersion.snapshot(router, [a, b])
    bad = RoutingVersion.snapshot(router, [%{a | model: "updated"}, %{b | temperature: 4.0}])
    assert {:error, :invalid_step} = RoutingVersion.publish(scope, baseline, bad)
    assert [] = RoutingVersion.history(scope, router.id)
    assert ids(router) == [a.id, b.id]
    assert Routers.get_routing_step!(router, a.id).model == a.model
  end

  defp ids(router), do: Enum.map(Routers.list_routing_steps(router), & &1.id)
end
