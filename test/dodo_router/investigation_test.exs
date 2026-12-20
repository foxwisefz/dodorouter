defmodule DodoRouter.Applications.InvestigationTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    Accounts.Scope,
    AccountsFixtures,
    Agents.Principal,
    Applications,
    Applications.Investigation,
    LogsFixtures,
    MCP.Tools,
    Monitoring,
    RoutersFixtures
  }

  defp log_at(route, attrs) do
    route
    |> LogsFixtures.log_fixture(attrs)
    |> Ecto.Changeset.change(inserted_at: attrs.inserted_at)
    |> Repo.update!()
  end

  setup do
    user = AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {route, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(scope, nil, "Stories", [route.id, other.id])

    %{
      scope: scope,
      route: route,
      other: other,
      app: app,
      at: DateTime.add(DateTime.utc_now(), -5, :minute)
    }
  end

  test "pins the monitoring interval and separates failures from recoveries", %{
    scope: scope,
    route: route,
    app: app,
    at: at
  } do
    failed =
      log_at(route, %{
        inserted_at: at,
        status: "error",
        http_status: 429,
        session_id: "one",
        session_name: "Story"
      })

    log_at(route, %{inserted_at: at})

    log_at(route, %{
      inserted_at: at,
      traffic_type: "playground",
      status: "error"
    })

    log_at(route, %{
      inserted_at: DateTime.add(at, 1),
      status: "fallback",
      session_id: "one",
      attempted_steps: [%{"provider" => "writer", "model" => "v1", "http_status" => 503}]
    })

    [incident] = Monitoring.snapshot(scope, [route], 24).incidents
    params = Investigation.params(incident) |> Jason.encode!() |> Jason.decode!()
    log_at(route, %{inserted_at: DateTime.add(at, 2), status: "error"})
    assert {:ok, result} = Investigation.fetch(scope, app.id, params)

    assert %{
             first: ^at,
             total: 3,
             failed: 1,
             recovered: 1,
             sessions: 1,
             more: false,
             rows: [recovery, error]
           } = result

    assert %{provider: "writer", model: "v1", served_provider: "test_provider"} = recovery
    assert error.title == "Story"
    assert error.id == failed.id
    assert %{label: "Rate limited", count: 1} in result.reasons
    assert :error = Investigation.fetch(scope, app.id, %{params | "last" => "bad"})

    assert :error =
             Investigation.fetch(Scope.for_user(AccountsFixtures.user_fixture()), app.id, params)

    {:ok, another} = Applications.save(scope, nil, "Other", [])
    assert :error = Investigation.fetch(scope, another.id, params)
  end

  test "paginates tied timestamps without losing requests", %{
    scope: scope,
    route: route,
    app: app,
    at: at
  } do
    ids =
      for _ <- 1..21, do: log_at(route, %{inserted_at: at, status: "error"}).id

    params = %{
      "first" => DateTime.to_iso8601(at),
      "last" => DateTime.to_iso8601(at),
      "router_id" => route.id
    }

    assert {:ok, %{more: true, rows: rows}} = Investigation.fetch(scope, app.id, params)

    assert {:ok, %{more: false, rows: [last]}} =
             Investigation.fetch(scope, app.id, Map.put(params, "page", "2"))

    assert Enum.sort(ids, :desc) == Enum.map(rows ++ [last], & &1.id)
  end

  test "MCP restricts both tools to granted routes and safe metadata", %{
    scope: scope,
    route: route,
    other: other,
    app: app,
    at: at
  } do
    for r <- [route, other],
        do:
          log_at(r, %{
            inserted_at: at,
            status: "error",
            session_name: "secret title",
            attempted_steps: [%{"error" => "secret message", "http_status" => "secret code"}]
          })

    args = %{"application_id" => app.id}
    p = Principal.from_oauth(%{scope: ["logs:read", "router:#{route.id}"]}, scope.user)
    assert {:denied, _} = Tools.call(%{p | scopes: []}, "list_application_incidents", args)
    assert {:ok, %{incidents: [incident]}, _} = Tools.call(p, "list_application_incidents", args)
    assert incident.router_id == route.id

    params =
      incident
      |> Map.take([:first, :last, :router_id])
      |> Jason.encode!()
      |> Jason.decode!()
      |> Map.merge(args)

    assert {:ok, %{rows: [_]} = detail, _} = Tools.call(p, "get_application_incident", params)
    assert detail.router == route.slug
    refute Jason.encode!([incident, detail]) =~ "secret"
    assert {:denied, _} = Tools.call(%{p | scopes: []}, "get_application_incident", params)
    assert {:error, _} = Tools.call(p, "get_application_incident", Map.put(params, "page", 0))

    assert {:error, _} =
             Tools.call(p, "get_application_incident", %{
               params
               | "first" => DateTime.to_iso8601(DateTime.add(at, -25, :hour))
             })

    assert {:error, _} =
             Tools.call(p, "get_application_incident", %{params | "router_id" => other.id})
  end
end
