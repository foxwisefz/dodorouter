defmodule DodoRouterWeb.CaptureSearchTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures
  import DodoRouter.RoutersFixtures
  alias DodoRouter.{Accounts.Scope, Applications, Logs.PendingLog, Recordings}

  setup :register_and_log_in_user

  setup %{user: user} do
    {route, _} = router_fixture(user)
    {:ok, app} = Applications.save(Scope.for_user(user), nil, "Walkbot", [route.id])
    {:ok, capture} = Recordings.start_recording(route, %{name: "Bedtime"})
    path = ~p"/logs?#{[application_id: app.id, router_id: route.id, recording_id: capture.id]}"
    %{app: app, route: route, capture: capture, path: path}
  end

  test "capture filters rows, counts, pending and completed updates, and persists on filter changes",
       c do
    yes = log_fixture(c.route, %{recording_id: c.capture.id})
    no = log_fixture(c.route)
    {:ok, v, _} = live(c.conn, c.path)
    assert has_element?(v, "#logs-#{yes.id}")
    refute has_element?(v, "#logs-#{no.id}")
    assert has_element?(v, "#logs-count", "1 request")
    assert has_element?(v, "a[href='/applications/#{c.app.id}/conversations?filter=captures']")

    assert has_element?(
             v,
             "#capture-comparison[href^='/routers/#{c.route.id}/recordings/#{c.capture.id}/evals/new']"
           )

    pending =
      PendingLog.build(
        c.route,
        Ecto.UUID.generate(),
        %{provider: "google", model: "Gemini"},
        true
      )

    send(v.pid, {:log_pending, pending})
    refute has_element?(v, "#logs-in-flight")
    send(v.pid, {:log_pending, Map.put(pending, :recording_id, c.capture.id)})
    assert has_element?(v, "#logs-in-flight", "1 in flight")
    ignored = log_fixture(c.route, %{status: "error"})
    included = log_fixture(c.route, %{recording_id: c.capture.id, status: "error"})
    assert has_element?(v, "#logs-#{included.id}")
    refute has_element?(v, "#logs-#{ignored.id}")
    v |> form("#logs-filters", filters: %{status: "success"}) |> render_change()
    assert assert_patch(v) =~ "recording_id=#{c.capture.id}"
    assert has_element?(v, "#logs-count", "1 request")
  end

  test "invalid capture scope never broadens to all traffic", c do
    {other, _} = router_fixture(c.user)
    {foreign, _} = router_fixture()
    {:ok, outside} = Recordings.start_recording(foreign)
    {:ok, another} = Applications.save(Scope.for_user(c.user), nil, "Elsewhere", [other.id])

    for query <- [
          [recording_id: c.capture.id],
          [router_id: c.route.id, recording_id: "bad"],
          [router_id: other.id, recording_id: c.capture.id],
          [router_id: c.route.id, recording_id: outside.id],
          [router_id: c.route.id, recording_id: c.capture.id, application_id: another.id]
        ] do
      assert {:error, {:redirect, %{to: "/applications"}}} = live(c.conn, ~p"/logs?#{query}")
    end
  end
end
