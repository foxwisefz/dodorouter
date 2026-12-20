defmodule DodoRouterWeb.ApplicationCapturesTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Accounts.Scope, Applications, Recordings, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user, conn: conn} do
    scope = Scope.for_user(user)
    {route, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(scope, nil, "Walkbot", [route.id])
    {:ok, v, _} = live(conn, "/applications/#{app.id}/conversations?filter=captures")
    %{scope: scope, route: route, other: other, app: app, v: v}
  end

  test "capture controls and links stay in the selected application", c do
    refute has_element?(c.v, "#start-capture option[value='#{c.other.id}']")

    c.v
    |> form("#start-capture", capture: %{route: c.route.id, name: "First scene"})
    |> render_submit()

    capture = Recordings.get_active_recording(c.route)
    assert capture.name == "First scene"

    assert has_element?(
             c.v,
             "#app-captures a[href='/logs?application_id=#{c.app.id}&router_id=#{c.route.id}&recording_id=#{capture.id}']"
           )

    c.v |> form("#app-search", q: "other") |> render_submit()
    refute has_element?(c.v, "#app-captures", "First scene")
    c.v |> element("#stop-capture-#{capture.id}") |> render_click()
    refute Recordings.get_active_recording(c.route)
    c.v |> form("#app-search", q: "") |> render_submit()

    assert has_element?(
             c.v,
             "#app-captures a[href^='/routers/#{c.route.id}/recordings/#{capture.id}/evals/new']"
           )
  end

  test "stale and forged actions cannot replace or stop another capture", c do
    {:ok, existing} = Recordings.start_recording(c.route)
    render_submit(c.v, "start_capture", %{"capture" => %{"route" => c.route.id}})
    assert Recordings.get_active_recording(c.route).id == existing.id
    {:ok, next} = Recordings.start_recording(c.route)
    render_click(c.v, "stop_capture", %{"id" => existing.id})
    assert Recordings.get_active_recording(c.route).id == next.id
    render_submit(c.v, "start_capture", %{"capture" => %{"route" => c.other.id}})
    refute Recordings.get_active_recording(c.other)
    {:ok, _} = Applications.save(c.scope, c.app, c.app.name, [c.other.id])
    render_click(c.v, "stop_capture", %{"id" => next.id})
    assert Recordings.get_active_recording(c.route).id == next.id
  end
end
