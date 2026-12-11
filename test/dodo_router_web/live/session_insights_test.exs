defmodule DodoRouterWeb.SessionInsightsTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures}
  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router, path: ~p"/routers/#{router.id}/sessions/example"}
  end

  test "oldest prompt supplies a private title and the timeline spans pages", %{
    router: r,
    conn: conn,
    path: path
  } do
    first =
      LogsFixtures.log_with_session(r, "example", %{
        request_body: Jason.encode!(%{input: "Explain my compiler error"}),
        estimated_cost_usd: Decimal.new("1.30")
      })

    for _ <- 1..99,
        do:
          LogsFixtures.log_with_session(r, "example", %{estimated_cost_usd: Decimal.new("0.01")})

    last =
      LogsFixtures.log_with_session(r, "example", %{
        prompt_tokens: 7000,
        estimated_cost_usd: Decimal.new("0.40"),
        request_body:
          Jason.encode!(%{contents: [%{role: "user", parts: [%{text: "Try again"}]}]}),
        response_body: Jason.encode!(%{candidates: [%{content: %{parts: [%{text: "Done"}]}}]})
      })

    {:ok, v, _} = live(conn, path)
    assert has_element?(v, "h1", "Explain my compiler error")
    assert has_element?(v, "#session-activity a[href='#{path}?page=2#turn-#{first.id}']")
    assert has_element?(v, "#turn-#{last.id}", "Input grew")
    assert has_element?(v, "#turn-#{last.id}", "median")
    assert has_element?(v, "#turn-#{last.id}", "Try again")
    assert has_element?(v, "#turn-#{last.id} details", "Done")
  end

  test "pairs observed voice tool calls by id and keeps a manual name", %{
    router: r,
    conn: conn,
    path: path
  } do
    events = [
      %{type: "tool_call", id: "t", name: "lookup", offset_ms: 50},
      %{type: "tool_response", id: "other", offset_ms: 100},
      %{type: "tool_response", id: "t", offset_ms: 1550}
    ]

    LogsFixtures.log_with_session(r, "example", %{
      session_name: "My test",
      call_type: "realtime",
      final_provider: "google",
      response_body:
        Jason.encode!(%{timeline: events, transcript: %{input: "Question", output: "Answer"}})
    })

    {:ok, v, _} = live(conn, path)
    assert has_element?(v, "h1", "My test")
    assert has_element?(v, "#tool-waits", "lookup")
    assert has_element?(v, "#tool-waits", "1.50s")
  end

  test "old exchanges gain and lose their outlier badge as paid traffic arrives", %{
    router: r,
    conn: conn,
    path: path
  } do
    add = fn value ->
      LogsFixtures.log_with_session(r, "example", %{estimated_cost_usd: Decimal.new(value)})
    end

    high = add.(4)
    for _ <- 1..3, do: add.(1)
    {:ok, v, _} = live(conn, path)
    selector = "#turn-#{high.id}"
    refute has_element?(v, selector, "paid median")
    send(v.pid, {:log_created, add.(1)})
    assert has_element?(v, selector, "4.0× paid median")
    for _ <- 1..3, do: send(v.pid, {:log_created, add.(4)})
    refute has_element?(v, selector, "paid median")
  end
end
