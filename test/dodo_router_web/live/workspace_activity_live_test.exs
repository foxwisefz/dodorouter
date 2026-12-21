defmodule DodoRouterWeb.WorkspaceActivityLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures, Recordings}

  setup :register_and_log_in_user

  test "same session id groups owned routes and search respects ownership", %{
    conn: conn,
    user: user
  } do
    {one, _} = RoutersFixtures.router_fixture(user, %{name: "First"})
    {two, _} = RoutersFixtures.router_fixture(user, %{name: "Second"})
    {foreign, _} = RoutersFixtures.router_fixture()
    for r <- [one, two, foreign], do: LogsFixtures.log_with_session(r, "shared")
    {:ok, v, _} = live(conn, redirected_to(get(conn, ~p"/sessions")))
    assert has_element?(v, "#app-conversations a[data-entry-id=shared]", "2 requests")
    refute render(v) =~ foreign.slug
    v |> form("#app-search", q: one.slug) |> render_submit()
    assert has_element?(v, "#app-conversations", two.slug)
  end

  test "recording search is scoped to owned routers", %{conn: conn, user: user} do
    {own, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()
    for r <- [own, foreign], do: Recordings.start_recording(r, %{name: "Test capture"})
    {:ok, v, _} = live(conn, redirected_to(get(conn, ~p"/recordings?q=capture")))
    assert has_element?(v, "#app-captures", own.name)
    refute has_element?(v, "#app-captures", foreign.name)
  end

  test "open resolves only a unique owned ID and preserves session case", %{
    conn: conn,
    user: user
  } do
    {own, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()
    for r <- [own, foreign], do: LogsFixtures.log_with_session(r, "AbCd")
    LogsFixtures.log_with_session(other, "abcd")
    path = redirected_to(get(conn, "/sessions?open=AbCd"))
    [app] = DodoRouter.Applications.list(DodoRouter.Accounts.Scope.for_user(user))
    assert path == "/sessions/AbCd/timeline?application_id=#{app.id}"
    LogsFixtures.log_with_session(other, "AbCd")
    {:ok, v, _} = live(conn, redirected_to(get(conn, "/sessions?open=AbCd")))
    assert has_element?(v, "#app-conversations a[data-entry-id='AbCd']", own.slug)
    assert has_element?(v, "#app-conversations a[data-entry-id='AbCd']", other.slug)
    {:ok, capture} = Recordings.start_recording(own)
    {:ok, hidden} = Recordings.start_recording(foreign)
    path = redirected_to(get(conn, "/recordings?open=#{capture.id}"))

    assert path ==
             ~p"/logs?#{[application_id: app.id, router_id: own.id, recording_id: capture.id]}"

    {:ok, v, _} = live(conn, redirected_to(get(conn, "/recordings?open=#{hidden.id}")))
    assert has_element?(v, "#no-captures", "No matching")
  end
end
