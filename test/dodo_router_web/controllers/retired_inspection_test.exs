defmodule DodoRouterWeb.RetiredInspectionTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Applications, LogsFixtures, RoutersFixtures, Recordings}
  setup :register_and_log_in_user

  setup c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {other, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [r.id])
    {:ok, recording} = Recordings.start_recording(r)
    LogsFixtures.log_with_session(r, "Story42", %{recording_id: recording.id})
    LogsFixtures.log_with_session(other, "Story42")
    %{app: app, route: r, other: other, recording: recording}
  end

  test "old list bookmarks lead into the owning application", c do
    base = "/routers/#{c.route.id}"

    assert redirected_to(get(c.conn, base <> "/sessions?previews=off")) ==
             "/applications/#{c.app.id}/conversations?previews=off&router_id=#{c.route.id}"

    assert redirected_to(get(c.conn, base <> "/recordings")) ==
             "/applications/#{c.app.id}/collections?filter=captures"
  end

  test "old details point to the scoped timeline or capture search", c do
    base = "/routers/#{c.route.id}"
    path = redirected_to(get(c.conn, base <> "/sessions/Story42?page=2"))
    assert path == "/sessions/Story42/timeline?application_id=#{c.app.id}"
    assert {:ok, view, _} = live(c.conn, path)
    assert has_element?(view, "#conversation-player")
    refute render(view) =~ c.other.slug
    path = redirected_to(get(c.conn, base <> "/recordings/#{c.recording.id}"))
    assert URI.parse(path).path == "/logs"

    assert URI.decode_query(URI.parse(path).query) == %{
             "application_id" => c.app.id,
             "router_id" => c.route.id,
             "recording_id" => c.recording.id
           }
  end

  test "shared routes ask which application without losing the requested conversation", c do
    {:ok, other} = Applications.save(c.scope, nil, "Second", [c.route.id])
    path = redirected_to(get(c.conn, "/routers/#{c.route.id}/sessions/Story42"))
    {:ok, v, _} = live(c.conn, path)

    for app <- [c.app, other] do
      assert has_element?(
               v,
               "#applications a[href='/sessions/Story42/timeline?application_id=#{app.id}']"
             )
    end
  end

  test "foreign or malformed route ids cannot resolve a private application", c do
    {foreign, _} = RoutersFixtures.router_fixture()

    for id <- [foreign.id, "invalid"] do
      assert redirected_to(get(c.conn, "/routers/#{id}/sessions/Story42")) == "/applications"
    end
  end

  test "MCP still resolves the original session and recording IDs and lists captured requests",
       c do
    principal = DodoRouter.Agents.Principal.from_oauth(%{scope: ["logs:read"]}, c.user)
    args = %{"router" => c.route.slug}

    assert {:ok, %{request_count: 1}, _} =
             DodoRouter.MCP.Tools.call(
               principal,
               "get_session",
               Map.put(args, "session_id", "Story42")
             )

    assert {:ok, %{request_count: 1}, _} =
             DodoRouter.MCP.Tools.call(
               principal,
               "get_recording",
               Map.put(args, "id", c.recording.id)
             )

    for tool <- ["list_sessions", "list_recordings", "list_logs"] do
      params =
        if tool == "list_logs", do: Map.put(args, "recording_id", c.recording.id), else: args

      assert {:ok, result, _} = DodoRouter.MCP.Tools.call(principal, tool, params)

      assert Jason.encode!(result) =~
               if(tool == "list_recordings", do: c.recording.id, else: "Story42")
    end
  end
end
