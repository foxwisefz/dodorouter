defmodule DodoRouterWeb.LayoutsTest do
  use DodoRouterWeb.ConnCase, async: true

  setup :register_and_log_in_user

  test "both menus expose the seven application and account destinations", %{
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

  test "workspace tools preserve direct links without crowding the primary menu", %{conn: conn} do
    html = conn |> get(~p"/routers") |> html_response(200)
    document = LazyHTML.from_document(html)

    for route <- ~w(/logs /sessions /recordings /evals /playground /experiments/pipelines) do
      assert Enum.count(
               LazyHTML.query(document, "nav[aria-label=Primary] details a[href='#{route}']")
             ) == 2
    end
  end
end
