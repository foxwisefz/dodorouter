defmodule DodoRouterWeb.InvestigationTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures
  import DodoRouter.RoutersFixtures

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = router_fixture(user)
    %{router: router}
  end

  test "cursor reaches the oldest request, keeps its filters and stays still on live updates", %{
    conn: conn,
    router: router
  } do
    oldest = log_with_session(router, "support")
    for _ <- 1..100, do: log_with_session(router, "support")
    other = log_fixture(router)
    {:ok, view, _} = live(conn, ~p"/logs?session_id=support")
    refute has_element?(view, "#logs-#{other.id}")
    refute has_element?(view, "#logs-#{oldest.id}")
    view |> element("#logs-older") |> render_click()
    assert has_element?(view, "#logs-#{oldest.id}")
    refute has_element?(view, "#logs-older")
    assert has_element?(view, "#filters_session_id[value='support']")
    incoming = log_with_session(router, "support")
    refute has_element?(view, "#logs-#{incoming.id}")
    view |> element("#logs-newest") |> render_click()
    assert has_element?(view, "#logs-#{incoming.id}")
  end

  test "search matches request, provider, model and incident bounds with a visible failure cause",
       %{conn: conn, router: router} do
    log = log_fixture(router, %{status: "error", http_status: 429})
    other = log_fixture(router)
    {:ok, view, _} = live(conn, ~p"/logs")

    view
    |> form("#logs-filters",
      filters: %{request_id: log.request_id, provider: log.final_provider, model: log.final_model}
    )
    |> render_change()

    assert has_element?(view, "#logs-#{log.id}", "Rate limited")
    refute has_element?(view, "#logs-#{other.id}")

    {:ok, window, _} =
      live(
        conn,
        ~p"/logs?#{[from: DateTime.to_iso8601(log.inserted_at), to: DateTime.to_iso8601(other.inserted_at)]}"
      )

    assert has_element?(window, "#logs-#{log.id}")
    refute has_element?(window, "#logs-#{other.id}")
    {:ok, filtered, _} = live(conn, ~p"/logs?provider=another")
    refute has_element?(filtered, "#logs-#{log.id}")
  end

  test "failed delivery doesn't show a green success confirmation", %{conn: conn, router: router} do
    log = log_fixture(router, %{status: "error", http_status: 429})
    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}")
    refute has_element?(view, "#fidelity-clean")
    view |> element("#log-trace-tab") |> render_click()
    refute has_element?(view, "#log-content-panel", "No policy edits recorded")
  end

  test "trace overview and changes identify each affected field", %{conn: conn, router: router} do
    log =
      log_fixture(router, %{
        attempted_steps: [
          %{"provider" => "openai", "position" => 0, "model" => "gpt-4o", "status" => "success"}
        ],
        fidelity_changes: [
          %{
            "channel" => "request_body",
            "name" => "context_management",
            "action" => "dropped",
            "reason" => "unsupported_by_format_conversion",
            "provider" => "openai",
            "step" => 0
          }
        ]
      })

    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}?tab=trace")
    assert has_element?(view, "#route-overview a[href='#trace-node-attempt-0']", "gpt-4o")
    view |> element("#log-changes-tab") |> render_click()
    assert has_element?(view, "#changes-summary", "context_management")
  end

  test "a step opens with the configured key, model and reasoning effort", %{
    conn: conn,
    user: user,
    router: router
  } do
    key = DodoRouter.ProvidersFixtures.provider_key_fixture(user)

    {:ok, step} =
      DodoRouter.Routers.create_routing_step(router, %{
        provider_key_id: key.id,
        model: "test-small",
        provider: "test_provider",
        reasoning_effort: "low"
      })

    {:ok, view, _} = live(conn, ~p"/playground?router_id=#{router.id}&step_id=#{step.id}")
    assert has_element?(view, "#playground-model[value='test-small']")
    assert has_element?(view, "#playground-effort option[value='low'][selected]")
    assert has_element?(view, "#playground-provider-key option[value='#{key.id}'][selected]")
  end

  test "a Playground draft loads only owned text and waits for send", %{
    conn: conn,
    router: router,
    user: user
  } do
    DodoRouter.ProvidersFixtures.provider_key_fixture(user)
    body = Jason.encode!(%{messages: [%{role: "user", content: "Investigate this"}]})
    log = log_fixture(router, %{request_body: body})
    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}")
    assert has_element?(view, "#open-playground")
    {:ok, playground, _} = live(conn, ~p"/playground?source=#{log.id}")
    assert has_element?(playground, "#playground-input", "Investigate this")
    assert has_element?(playground, "#playground-empty-state")
    {other, _} = router_fixture()
    unrelated = log_fixture(other, %{request_body: body})
    {:ok, _, html} = live(conn, ~p"/playground?source=#{unrelated.id}")
    refute html =~ "Investigate this"
  end
end
