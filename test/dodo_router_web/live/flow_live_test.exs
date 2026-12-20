defmodule DodoRouterWeb.FlowLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Accounts.Scope,
    Activity,
    Applications,
    LogsFixtures,
    RoutersFixtures,
    Traces.Events
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    scope = Scope.for_user(user)
    {:ok, app} = Applications.save(scope, nil, "Walkbot", [a.id, b.id])
    %{a: a, b: b, other: other, scope: scope, app: app, url: "/applications/#{app.id}/flow"}
  end

  defp flush(v) do
    send(v.pid, :paint_flow)
    render(v)
  end

  test "hydrates related calls, excludes unrelated traffic and only joins explicit edges", c do
    LogsFixtures.log_with_session(c.a, "story", %{
      request_headers: Jason.encode!([["x-dodo-span-id", "write"]]),
      request_body: "secret script"
    })

    LogsFixtures.log_with_session(c.b, "story", %{
      request_headers: Jason.encode!([["x-dodo-parent-span-id", "write"]]),
      final_model: "eleven_flash"
    })

    LogsFixtures.log_with_session(c.other, "story", %{final_model: "other-product"})

    LogsFixtures.log_with_session(c.b, "elsewhere", %{
      request_headers: Jason.encode!([["x-dodo-parent-span-id", "write"]])
    })

    LogsFixtures.log_with_session(c.a, "story", %{
      traffic_type: "playground",
      final_model: "sandbox-only"
    })

    {:ok, v, html} = live(c.conn, c.url)
    refute html =~ "secret script"
    refute html =~ "other-product"
    refute html =~ "sandbox-only"
    assert has_element?(v, "#flow-feed", "eleven_flash")
    assert has_element?(v, ".flow-chain", "eleven_flash")
    assert length(Regex.scan(~r|class="flow-parent"|, html)) == 1

    Events.ingest(
      c.a,
      [%{"name" => "playback.started", "attributes" => %{"secret" => "secret-value"}}],
      "story"
    )

    html = flush(v)
    assert html =~ "playback.started"
    refute html =~ "secret-value"
    {:ok, _, html} = live(c.conn, c.url <> "?session_id=story")
    refute html =~ "elsewhere"
    assert html =~ "eleven_flash"
  end

  test "follows concurrent dispatch, fallback, completion and pause", c do
    id = Ecto.UUID.generate()

    pending =
      DodoRouter.Logs.PendingLog.build(c.a, id, %{model: "first-writer", provider: "wafer"}, true)

    Activity.request_started(c.a.id, id, pending)
    {:ok, v, _} = live(c.conn, c.url)
    assert has_element?(v, "#flow-map", "first-writer")

    Activity.step_started(c.a.id, id, 1, %{
      provider: "google",
      model: "backup",
      plan_type: "standard"
    })

    Activity.get_total_active([c.a.id])
    assert flush(v) =~ "backup"
    v |> element("#flow-pause") |> render_click()
    Activity.request_completed(c.a.id, id)
    LogsFixtures.log_with_session(c.a, "new-story", %{request_id: id, final_model: "finished"})
    refute flush(v) =~ "finished"
    v |> element("#flow-pause") |> render_click()
    assert has_element?(v, "#flow-feed", "finished")
    assert has_element?(v, "#flow-map", "0 in flight")
  end

  test "playback isolates the visible history while new requests continue arriving", c do
    LogsFixtures.log_with_session(c.a, "story", %{final_model: "recorded-writer"})
    {:ok, v, _} = live(c.conn, c.url)
    v |> element("#flow-watch") |> render_click()
    assert has_element?(v, "#flow-map[data-mode=finished]", "recorded-writer")
    LogsFixtures.log_with_session(c.a, "story", %{final_model: "new-writer"})
    refute flush(v) =~ "new-writer"
    v |> element("#flow-pause") |> render_click()
    assert has_element?(v, "#flow-map[data-mode=live]", "new-writer")
  end

  test "membership changes stop the live feed and unknown apps cannot subscribe", c do
    {:ok, v, _} = live(c.conn, c.url)
    {:ok, _} = Applications.save(c.scope, c.app, "Changed", [c.b.id])
    assert_redirect(v, "/applications/#{c.app.id}/flow")
    assert {:error, {:redirect, _}} = live(c.conn, "/applications/#{Ecto.UUID.generate()}/flow")
  end
end
