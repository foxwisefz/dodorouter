defmodule DodoRouter.MCP.RoutingChangesTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    Accounts.Scope,
    AccountsFixtures,
    Agents.Principal,
    Applications,
    LogsFixtures,
    MCP.Tools,
    ProvidersFixtures,
    Routers,
    Routers.RoutingVersion,
    RoutersFixtures
  }

  setup do
    user = AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {route, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(scope, nil, "Stories", [route.id, other.id])
    principal = Principal.from_oauth(%{scope: ["logs:read", "router:#{route.id}"]}, user)

    %{
      scope: scope,
      route: route,
      other: other,
      app: app,
      principal: principal,
      args: %{"application_id" => app.id}
    }
  end

  test "both tools stay discoverable, read only and require log access", c do
    limited = %{c.principal | scopes: []}
    assert {:ok, %{guide: guide}, _} = Tools.call(limited, "get_guide", %{})

    for name <- ~w(list_routing_changes get_routing_change_impact) do
      tool = Enum.find(Tools.list(limited), &(&1.name == name))
      assert tool.description =~ "UNAVAILABLE"
      assert tool.description =~ "logs:read"
      assert guide =~ name
      assert {:denied, _} = Tools.call(limited, name, c.args)
    end
  end

  test "published changes show settings and aggregate impact without credentials or content", c do
    key = ProvidersFixtures.provider_key_fixture(c.scope.user, %{provider_slug: "openai"})

    another =
      ProvidersFixtures.provider_key_fixture(c.scope.user, %{
        provider_slug: "openai",
        label: "private connection"
      })

    {:ok, step} =
      Routers.create_routing_step(c.route, %{
        model: "writer-a",
        provider: "openai",
        provider_key_id: key.id
      })

    baseline = RoutingVersion.snapshot(c.route, [step])

    draft =
      RoutingVersion.snapshot(c.route, [
        %{step | model: "writer-b", provider_key_id: another.id, reasoning_effort: "low"}
      ])

    {:ok, _} = RoutingVersion.publish(c.scope, baseline, draft)

    LogsFixtures.log_fixture(c.route, %{
      request_body: "private prompt",
      response_body: "private reply"
    })

    assert {:ok, %{changes: [change | _]}, _} =
             Tools.call(c.principal, "list_routing_changes", c.args)

    assert change.connection_changed_positions == [step.position]
    assert change.router == c.route.slug
    assert change.url =~ "/applications/#{c.app.id}/changes/#{change.change_id}"
    assert [%{"model" => "writer-a"}] = change.before.steps
    assert [%{"model" => "writer-b", "reasoning_effort" => "low"}] = change.after.steps

    params = Map.put(c.args, "change_id", change.change_id)

    assert {:ok, %{change: ^change, impact: report} = payload, audit} =
             Tools.call(c.principal, "get_routing_change_impact", params)

    assert report.router_id == c.route.id
    assert report.version_id == change.change_id
    assert audit.target_id == change.change_id

    for sensitive <- [
          key.id,
          another.id,
          "provider_key_id",
          "private prompt",
          "private reply",
          "private connection",
          "actor_id"
        ] do
      refute Jason.encode!(payload) =~ sensitive
    end

    assert [%{model: "writer-b"}] = Routers.list_routing_steps(c.route)
  end

  test "legacy changes have no invented after state and pages never include a restricted router",
       c do
    hidden = Repo.insert!(RoutingVersion.snapshot(c.other, []))
    for _ <- 1..21, do: Repo.insert!(RoutingVersion.snapshot(c.route, []))

    assert {:ok, %{changes: first, page: 1, more: true}, _} =
             Tools.call(c.principal, "list_routing_changes", c.args)

    assert length(first) == 20
    assert Enum.all?(first, &(&1.router_id == c.route.id and is_nil(&1.after)))

    assert {:ok, %{changes: [last], page: 2, more: false}, _} =
             Tools.call(c.principal, "list_routing_changes", Map.put(c.args, "page", 2))

    refute last in first

    assert {:error, _} =
             Tools.call(
               c.principal,
               "get_routing_change_impact",
               Map.put(c.args, "change_id", hidden.id)
             )
  end

  test "rechecks application membership and rejects malformed IDs or pages", c do
    version = Repo.insert!(RoutingVersion.snapshot(c.route, []))

    for page <- [0, -1, "1", 1.5, nil, 999_999_999] do
      assert {:error, _} =
               Tools.call(c.principal, "list_routing_changes", Map.put(c.args, "page", page))
    end

    for value <- [nil, "bad", %{}] do
      assert {:error, _} =
               Tools.call(
                 c.principal,
                 "get_routing_change_impact",
                 Map.put(c.args, "change_id", value)
               )
    end

    all = %{c.principal | all_routers: true}
    params = Map.put(c.args, "change_id", version.id)
    {:ok, _} = Applications.save(c.scope, c.app, "Stories", [c.other.id])
    assert {:error, _} = Tools.call(all, "get_routing_change_impact", params)
    foreign = Principal.from_oauth(%{scope: ["logs:read"]}, AccountsFixtures.user_fixture())
    assert {:error, _} = Tools.call(foreign, "list_routing_changes", c.args)
    assert {:error, _} = Tools.call(foreign, "get_routing_change_impact", params)
  end
end
