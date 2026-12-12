defmodule DodoRouterWeb.ConversationDirectoryTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Agents.Principal, MCP.Tools, LogsFixtures, RoutersFixtures, Traces.Events}

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()

    LogsFixtures.log_with_session(a, "mixed", %{
      request_body: ~s({"messages":[{"role":"user","content":"Tell me a bedtime story"}]}),
      estimated_cost_usd: Decimal.new("0.025")
    })

    LogsFixtures.log_with_session(a, "failed", %{status: "error"})

    LogsFixtures.log_with_session(foreign, "mixed", %{
      request_body: ~s({"input":"foreign words"}),
      status: "error"
    })

    Events.ingest(
      b,
      [%{"name" => "playback.started"}, %{"name" => "playback.interrupted"}],
      "mixed"
    )

    Events.ingest(foreign, [%{"name" => "story.generation.cancelled"}], "failed")
    %{a: a}
  end

  test "find an interrupted conversation and control visible content across filters", ctx do
    {:ok, v, _} = live(ctx.conn, ~p"/conversations")
    assert has_element?(v, "#workspace-entries", "Tell me a bedtime story")
    refute render(v) =~ "foreign words"
    v |> element("#view-interruptions") |> render_click()

    assert has_element?(
             v,
             "a[href='/sessions/mixed/timeline?focus=interruptions']",
             "1 interruption"
           )

    refute has_element?(v, "[data-entry-id=failed]")
    v |> element("#toggle-excerpts") |> render_click()
    refute render(v) =~ "Tell me a bedtime story"

    {:ok, detail, _} =
      v |> element("a[data-entry-id=mixed]") |> render_click() |> follow_redirect(ctx.conn)

    assert has_element?(
             detail,
             "#conversation-back[href='/conversations?filter=interruptions&previews=off']"
           )

    {:ok, v, _} =
      detail |> element("#conversation-back") |> render_click() |> follow_redirect(ctx.conn)

    refute render(v) =~ "bedtime story"
    v |> element("#view-errors") |> render_click()
    assert has_element?(v, "[data-entry-id=failed]", "1 failed")
    refute has_element?(v, "[data-entry-id=mixed]")
    v |> form("#activity-search", search: %{q: "nothing"}) |> render_change()
    assert has_element?(v, "#no-entries", "No matches")
  end

  test "search counts the whole conversation and MCP metadata stays scoped", ctx do
    p = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)

    assert {:ok, %{conversations: [c]}, _} =
             Tools.call(p, "list_conversations", %{
               "filter" => "multiple_routers",
               "q" => ctx.a.slug
             })

    assert c.requests == 1 and c.application_events == 2 and c.interruptions == 1 and
             c.errors == 0

    refute Jason.encode!(c) =~ "bedtime"
    p = Principal.from_oauth(%{scope: ["logs:read", "router:" <> ctx.a.id]}, ctx.user)

    assert {:ok, %{conversations: []}, _} =
             Tools.call(p, "list_conversations", %{"filter" => "playback"})

    assert {:error, _} = Tools.call(p, "list_conversations", %{"filter" => "bogus"})
  end
end
