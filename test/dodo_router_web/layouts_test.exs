defmodule DodoRouterWeb.LayoutsTest do
  use DodoRouterWeb.ConnCase, async: true

  setup :register_and_log_in_user

  test "both menus expose the application and account destinations", %{
    conn: conn,
    user: user
  } do
    scope = DodoRouter.Accounts.Scope.for_user(user)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Walkbot", [])
    assert redirected_to(get(conn, ~p"/")) == ~p"/applications/#{app.id}"
    html = conn |> get(~p"/applications/#{app.id}") |> html_response(200)
    document = LazyHTML.from_document(html)
    menus = LazyHTML.query(document, "nav[aria-label=Primary]")
    assert Enum.count(menus) == 2

    for menu <- menus do
      targets = LazyHTML.query(menu, "[data-workspace-url]") |> LazyHTML.attribute("href")

      assert targets == [
               "/applications/#{app.id}",
               "/applications/#{app.id}/conversations",
               "/applications/#{app.id}/experiments",
               "/applications/#{app.id}/routing",
               "/applications/#{app.id}/costs",
               "/providers",
               "/users/settings"
             ]
    end

    {:ok, _} = DodoRouter.Applications.save(scope, nil, "Other", [])
    assert redirected_to(get(conn, ~p"/")) == ~p"/applications"
  end

  test "account tools are in settings and the workspace drawer is retired", %{conn: conn} do
    html = conn |> get(~p"/applications") |> html_response(200)
    refute html =~ "Workspace tools"
    refute html =~ "Pipeline Studio"
    settings = conn |> get(~p"/users/settings") |> html_response(200)
    for route <- ~w(/providers /api-keys /agent-activity), do: assert(settings =~ route)
  end
end
