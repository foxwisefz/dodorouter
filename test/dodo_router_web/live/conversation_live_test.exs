defmodule DodoRouterWeb.ConversationLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures, ProvidersFixtures, Traces.Events}

  setup :register_and_log_in_user

  setup %{user: user} do
    {voice, _} = RoutersFixtures.router_fixture(user)
    {writer, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()

    log =
      LogsFixtures.log_with_session(writer, "kids", %{
        session_name: "Kids bedtime story",
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "Tell me a story"}]})
      })

    Events.ingest(voice, [%{"name" => "speech.detected"}], "kids")
    Events.ingest(foreign, [%{"name" => "hidden.name"}], "kids")
    %{voice: voice, writer: writer, log: log}
  end

  test "workspace groups the two routers and refreshes only on demand", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/conversations")
    assert has_element?(view, "#replay-lab[phx-hook=ReplayLab]")

    assert has_element?(
             view,
             "#workspace-entries a[href='/sessions/kids/timeline']",
             ctx.voice.slug
           )

    assert has_element?(view, "#workspace-entries a", ctx.writer.slug)
    {:ok, v, html} = live(ctx.conn, ~p"/sessions/kids/timeline")
    assert html =~ "Kids bedtime story"
    assert html =~ "speech.detected"
    refute html =~ "hidden.name"
    assert has_element?(v, "#conversation-player[phx-hook='ConversationTimeline']")
    Events.ingest(ctx.voice, [%{"name" => "playback.interrupted"}], "kids")
    assert has_element?(v, "#refresh-trace")
    assert v |> element("#refresh-trace") |> render_click() =~ "playback.interrupted"
    conn = get(ctx.conn, ~p"/sessions/kids/trace")
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert %{"session_id" => "kids", "events" => [_, _, _]} = Jason.decode!(response(conn, 200))
    assert response(get(ctx.conn, ~p"/sessions/nothing/trace"), 404)
    assert redirected_to(get(build_conn(), ~p"/sessions/kids/trace")) == "/users/log-in"
  end

  test "an explicit fork compares two linked logs", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user)
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/kids/timeline")

    v
    |> form("#trace-fork", fork: %{log_ids: [ctx.log.id], key: key.id, model: "test-model"})
    |> render_submit()

    render_async(v)
    assert has_element?(v, "#fork-results a[href='/logs/#{ctx.log.id}']")
    assert has_element?(v, "#fork-results a", "success")
  end

  test "app-only conversations are discoverable", ctx do
    Events.ingest(ctx.voice, [%{"name" => "playback.discarded"}], "new-session")
    {:ok, view, _} = live(ctx.conn, ~p"/conversations?q=new-session")

    assert has_element?(
             view,
             "#workspace-entries a[href='/sessions/new-session/timeline']",
             "1 event"
           )

    refute has_element?(view, "a[href='/sessions/kids/timeline']")
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/new-session/timeline")
    refute has_element?(v, "#trace-fork")
  end
end
