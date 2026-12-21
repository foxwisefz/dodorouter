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
    {:ok, v, _} = live(conn, "/applications/#{app.id}/collections?filter=captures")
    %{scope: scope, route: route, other: other, app: app, v: v}
  end

  test "collections provide one home for selecting conversations and capturing requests", c do
    {:ok, directory, _} = live(c.conn, ~p"/applications/#{c.app.id}/conversations")
    refute has_element?(directory, "#view-captures")

    assert has_element?(
             directory,
             "#open-collections[href='/applications/#{c.app.id}/collections']"
           )

    {:ok, collections, _} = live(c.conn, ~p"/applications/#{c.app.id}/collections")
    assert has_element?(collections, "#save-collection")
    collections |> element("#open-captures") |> render_click()
    assert_patch(collections, ~p"/applications/#{c.app.id}/collections?filter=captures")
    assert has_element?(collections, "#start-capture")
    refute has_element?(collections, "#save-collection")
    collections |> element("#open-saved") |> render_click()
    assert has_element?(collections, "#save-collection")
    render_submit(collections, "start_capture", %{"capture" => %{"route" => c.route.id}})
    refute Recordings.get_active_recording(c.route)
  end

  test "legacy conversation filters keep capture search and pagination", c do
    path = ~p"/applications/#{c.app.id}/conversations?filter=captures&page=2&q=first+scene"
    assert {:error, {:live_redirect, %{to: destination}}} = live(c.conn, path)
    assert URI.parse(destination).path == ~p"/applications/#{c.app.id}/collections"

    assert URI.decode_query(URI.parse(destination).query) == %{
             "filter" => "captures",
             "page" => "2",
             "q" => "first scene"
           }
  end

  test "history pages keep the search and never include another application's captures", c do
    for n <- 1..31 do
      {:ok, _} = Recordings.start_recording(c.route, %{name: "Scene #{n}"})
    end

    {:ok, _} = Recordings.start_recording(c.other, %{name: "Scene elsewhere"})

    c.v |> form("#app-search", q: "Scene") |> render_submit()
    refute has_element?(c.v, "#app-captures", "Scene elsewhere")
    c.v |> element("nav[aria-label='Capture pages'] a", "Older") |> render_click()
    assert_patch(c.v, ~p"/applications/#{c.app.id}/collections?filter=captures&q=Scene&page=2")
    assert has_element?(c.v, "#app-captures", "Scene 1")
    refute has_element?(c.v, "#app-captures", "Scene 31")
    assert has_element?(c.v, "nav[aria-label='Capture pages'] a", "Newer")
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
