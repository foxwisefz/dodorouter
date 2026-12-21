defmodule DodoRouterWeb.ApplicationCollectionsLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Applications,
    Applications.Collections,
    Accounts.Scope,
    RoutersFixtures,
    LogsFixtures
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    LogsFixtures.log_with_session(a, "lunchbox")
    LogsFixtures.log_with_session(a, "station")
    LogsFixtures.log_with_session(b, "lunchbox-extra")
    scope = Scope.for_user(user)
    {:ok, app} = Applications.save(scope, nil, "Stories", [a.id])
    %{app: app, scope: scope, b: b}
  end

  test "save across searches, compare one scoped item and remove the bookmarks", c do
    url = "/applications/#{c.app.id}/collections"
    {:ok, v, _} = live(c.conn, url)
    refute has_element?(v, "#collection-rows", "lunchbox-extra")
    v |> element("button[phx-value-session=lunchbox]") |> render_click()
    v |> form("#search-collection", q: "station") |> render_submit()
    v |> element("button[phx-value-session=station]") |> render_click()
    assert has_element?(v, "#save-collection", "2/20")
    v |> form("#save-collection", collection: %{name: "Favorites"}) |> render_submit()
    assert has_element?(v, "#collections", "Favorites")

    assert has_element?(
             v,
             "#collection-rows a[href*='application_id=#{c.app.id}'][href*='session_id=lunchbox']"
           )

    assert has_element?(
             v,
             "#collection-rows a[href='/sessions/station/timeline?application_id=#{c.app.id}']"
           )

    v |> element("button[phx-click=remove]") |> render_click()
    refute has_element?(v, "#collections", "Favorites")
    assert has_element?(v, "#collection-rows", "lunchbox")
  end

  test "ownership, exact IDs, and current membership are enforced", c do
    assert {:error, _} = Collections.create(c.scope, c.app.id, "Hidden", ["lunchbox-extra"])
    {:ok, group} = Collections.create(c.scope, c.app.id, "Set", ["lunchbox"])
    outsider = Scope.for_user(DodoRouter.AccountsFixtures.user_fixture())
    assert :error = Collections.open(outsider, c.app.id, group.id)
    assert :error = Collections.remove(outsider, c.app.id, group.id)
    assert {:ok, _} = Applications.save(c.scope, c.app, "Stories", [c.b.id])
    assert {:ok, %{missing: 1}, []} = Collections.open(c.scope, c.app.id, group.id)
  end
end
