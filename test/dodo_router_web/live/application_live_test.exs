defmodule DodoRouterWeb.ApplicationLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Accounts.Scope, Applications, LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()
    %{a: a, b: b, other: other, foreign: foreign, scope: Scope.for_user(user)}
  end

  test "home follows voice sockets across silence, overlapping reconnects and the first saved turn",
       c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])
    {:ok, home, _} = live(c.conn, "/applications")
    {:ok, directory, _} = live(c.conn, "/applications/#{app.id}/conversations")
    assert has_element?(home, "#heartbeat", "0 connected")

    connect = fn router, id ->
      parent = self()

      spawn(fn ->
        DodoRouter.Activity.voice_connected(%{
          router_id: router.id,
          session_id: id,
          final_model: "gemini-live",
          final_provider: "google"
        })

        send(parent, :ready)
        Process.sleep(5000)
      end)
    end

    hidden = connect.(c.other, "other-session")
    assert_receive :ready
    first = connect.(c.a, "lesson")
    assert_receive :ready
    second = connect.(c.a, "lesson")
    assert_receive :ready
    eventually(fn -> has_element?(home, "#heartbeat", "1 connected") end)
    refute render(home) =~ "other-session"
    assert has_element?(home, "#applications", "gemini-live")
    eventually(fn -> has_element?(directory, "#live-now", "lesson") end)
    path = "/sessions/lesson/timeline?application_id=#{app.id}"
    assert has_element?(home, "#applications a[href='#{path}']")
    {:ok, timeline, _} = live(c.conn, path)
    assert has_element?(timeline, "#waiting-for-turn", "Connected")
    Process.exit(first, :kill)
    LogsFixtures.log_with_session(c.a, "lesson")
    eventually(fn -> has_element?(timeline, "#trace-start") end)
    assert has_element?(timeline, "#voice-connected")
    Process.exit(second, :kill)
    Process.exit(hidden, :kill)
    eventually(fn -> has_element?(home, "#heartbeat", "0 connected") end)
    eventually(fn -> not has_element?(timeline, "#voice-connected") end)
    eventually(fn -> has_element?(directory, "#app-conversations", "lesson") end)
  end

  test "heartbeat shows recent traffic separately from in-flight work", c do
    {:ok, app} = Applications.save(c.scope, nil, "Story", [c.a.id])
    LogsFixtures.log_fixture(c.a, %{status: "error"})

    pending =
      DodoRouter.Logs.PendingLog.build(
        c.a,
        Ecto.UUID.generate(),
        %{provider: "google", model: "writer-now"},
        true
      )

    DodoRouter.Activity.request_started(c.a.id, pending.request_id, pending)
    {:ok, v, _} = live(c.conn, "/applications")
    assert has_element?(v, "#heartbeat", "1 in flight")
    assert has_element?(v, "#apps-#{app.id}", "writer-now")
    assert has_element?(v, "#apps-#{app.id}", "1 of 1 failed")
    DodoRouter.Activity.request_completed(c.a.id, pending.request_id)
    eventually(fn -> has_element?(v, "#heartbeat", "0 in flight") end)
  end

  defp eventually(fun) do
    assert Enum.any?(1..80, fn _ ->
             Process.sleep(20)
             fun.()
           end)
  end

  @tag token_authenticated_at: DateTime.add(DateTime.utc_now(:second), -11, :minute)
  test "provider connections are directly reachable after account settings require reauthentication",
       c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])
    path = ~p"/applications/#{app.id}/routing"
    page = get(c.conn, path)
    assert html_response(page, 200) =~ ~s(data-workspace-url="/providers")
    {:ok, view, _} = live(page)
    assert has_element?(view, "#routing-providers[href='/providers']", "Provider connections")

    {:ok, _, html} =
      view
      |> element("#routing-providers")
      |> render_click()
      |> follow_redirect(c.conn, ~p"/providers")

    assert html =~ "Provider connections"
    assert redirected_to(get(c.conn, ~p"/users/settings")) == ~p"/users/log-in"
  end

  test "grouping existing routes is explicit and reversible", c do
    {:ok, v, _} = live(c.conn, "/applications/new")
    assert has_element?(v, "#route-#{c.a.id}")
    refute has_element?(v, "#route-#{c.foreign.id}")

    {:error, {:live_redirect, %{to: to}}} =
      v
      |> form("#application-form", application: %{name: "Walkbot", routes: %{c.a.id => true}})
      |> render_submit()

    {:ok, v, html} = live(c.conn, to)
    assert html =~ "Walkbot"
    assert has_element?(v, "#app-route-#{c.a.id}")
    refute has_element?(v, "#app-route-#{c.b.id}")
    {:ok, edit, _} = live(c.conn, to <> "/edit")

    edit
    |> form("#application-form", application: %{routes: %{c.a.id => false, c.b.id => true}})
    |> render_submit()

    {:ok, view, _} = live(c.conn, to)
    assert has_element?(view, "#app-route-#{c.b.id}")
    refute has_element?(view, "#app-route-#{c.a.id}")
  end

  test "shared routes show priced coverage and removing the grouping preserves traffic", c do
    {:ok, app} = Applications.save(c.scope, nil, "First", [c.a.id])
    {:ok, second} = Applications.save(c.scope, nil, "Second", [c.a.id])
    LogsFixtures.log_with_session(c.a, "production", %{estimated_cost_usd: Decimal.new("0.125")})

    LogsFixtures.log_with_session(c.a, "not-live", %{
      traffic_type: "playground",
      estimated_cost_usd: Decimal.new("10")
    })

    LogsFixtures.log_with_session(c.other, "outside", %{estimated_cost_usd: Decimal.new("5")})
    {:ok, v, _} = live(c.conn, "/applications/#{app.id}/costs")
    assert has_element?(v, "#app-routes", "Also in Second")
    assert has_element?(v, "#app-routes", "$0.125")
    assert has_element?(v, "#app-routes", "1 of 1 priced")
    {:ok, _} = Applications.delete(c.scope, app)
    assert [%{id: id}] = Applications.get(c.scope, second.id).routers
    assert id == c.a.id
    assert Applications.usage(c.scope, [id]).requests == 1
  end

  test "foreign membership, missing groups and stale edits fail closed", c do
    assert {:error, _} = Applications.save(c.scope, nil, "Test", [c.foreign.id])
    assert {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])
    assert {:ok, _} = Applications.save(c.scope, app, "Updated", [c.b.id])
    assert {:error, _} = Applications.save(c.scope, app, "Stale", [c.a.id])
    other = Scope.for_user(DodoRouter.AccountsFixtures.user_fixture())
    assert is_nil(Applications.get(other, app.id))
    assert {:error, _} = Applications.save(other, app, "Foreign", [])
    assert {:error, {:redirect, _}} = live(c.conn, "/applications/invalid")
  end

  test "identical session IDs stay inside the application across timeline, export and comparison",
       c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id, c.b.id])

    for r <- [c.a, c.b, c.other],
        do: LogsFixtures.log_with_session(r, "same", %{estimated_cost_usd: Decimal.new("0.01")})

    LogsFixtures.log_with_session(c.other, "excluded")
    {:ok, view, _} = live(c.conn, "/applications/#{app.id}/conversations")
    assert has_element?(view, "#app-conversations", "2 requests")
    refute has_element?(view, "#app-conversations", "excluded")
    {:ok, t, _} = live(c.conn, "/sessions/same/timeline?application_id=#{app.id}")
    assert has_element?(t, "#compare-session[href*='application_id=#{app.id}']")
    trace = get(c.conn, "/sessions/same/trace?application_id=#{app.id}") |> json_response(200)
    assert Enum.sort(trace["routers"]) == Enum.sort([c.a.slug, c.b.slug])
    {:ok, p, _} = live(c.conn, "/experiments/pipelines/from-traffic?application_id=#{app.id}")
    render_async(p, 5000)
    assert has_element?(p, "option[value='#{c.a.id}']")
    refute has_element?(p, "option[value='#{c.other.id}']")
  end

  test "old destinations resolve within the owning application", c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])
    {:ok, _} = Applications.save(c.scope, nil, "Another", [c.b.id])

    for {path, suffix} <- [
          {"/dashboard", "/costs/details?router_id=#{c.a.id}"},
          {"/evals", "/experiments"},
          {"/conversations", "/conversations"},
          {"/recordings", "/collections?filter=captures"}
        ] do
      assert redirected_to(get(c.conn, path <> "?router_id=" <> c.a.id)) ==
               "/applications/#{app.id}" <> suffix
    end
  end

  test "request search and excerpts exclude another application with the same session ID", c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])

    LogsFixtures.log_with_session(c.other, "same", %{
      request_body:
        Jason.encode!(%{messages: [%{role: "user", content: "Other application message"}]})
    })

    log =
      LogsFixtures.log_with_session(c.a, "same", %{
        request_body:
          Jason.encode!(%{messages: [%{role: "user", content: "Selected application message"}]})
      })

    {:ok, v, html} = live(c.conn, "/applications/#{app.id}/conversations")
    assert has_element?(v, "#app-conversations", "Selected application message")
    refute html =~ "Other application message"
    {:ok, requests, html} = live(c.conn, "/logs?application_id=#{app.id}")
    assert html =~ log.id
    refute html =~ "Other application message"
    refute has_element?(requests, "option[value='#{c.other.id}']")

    assert {:error, {:redirect, _}} =
             live(c.conn, "/logs?application_id=#{app.id}&router_id=#{c.other.id}")
  end

  test "ambiguous bookmarks let the owner choose an application without losing the search", c do
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [c.a.id])
    {:ok, _} = Applications.save(c.scope, nil, "Another", [c.b.id])
    target = redirected_to(get(c.conn, "/conversations?q=bedtime"))
    assert target =~ "/applications?"
    {:ok, v, _} = live(c.conn, target)

    assert has_element?(
             v,
             "#applications a[href='/applications/#{app.id}/conversations?q=bedtime']"
           )
  end
end
