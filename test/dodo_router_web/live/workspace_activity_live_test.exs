defmodule DodoRouterWeb.WorkspaceActivityLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures, Recordings}

  setup :register_and_log_in_user

  test "same session id stays separate across owned routers and search respects ownership", %{
    conn: conn,
    user: user
  } do
    {one, _} = RoutersFixtures.router_fixture(user, %{name: "First"})
    {two, _} = RoutersFixtures.router_fixture(user, %{name: "Second"})
    {foreign, _} = RoutersFixtures.router_fixture()
    for r <- [one, two, foreign], do: LogsFixtures.log_with_session(r, "shared")
    {:ok, v, _} = live(conn, ~p"/sessions")
    assert has_element?(v, "#workspace-entries a[href='/routers/#{one.id}/sessions/shared']")
    assert has_element?(v, "#workspace-entries a[href='/routers/#{two.id}/sessions/shared']")
    refute has_element?(v, "#workspace-entries a[href='/routers/#{foreign.id}/sessions/shared']")
    v |> form("#activity-search", search: %{q: "First"}) |> render_change()
    assert has_element?(v, "#workspace-entries", "First")
    refute has_element?(v, "#workspace-entries", "Second")
  end

  test "recording search is scoped to owned routers", %{conn: conn, user: user} do
    {own, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()
    for r <- [own, foreign], do: Recordings.start_recording(r, %{name: "Test capture"})
    {:ok, v, _} = live(conn, ~p"/recordings?q=capture")
    assert has_element?(v, "#workspace-entries", own.name)
    refute has_element?(v, "#workspace-entries", foreign.name)
  end
end
