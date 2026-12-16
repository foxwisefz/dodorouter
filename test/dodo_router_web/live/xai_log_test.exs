defmodule DodoRouterWeb.XAILogTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Accounts.Scope, LogsFixtures, RoutersFixtures, Traces.Timeline}

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)

    log =
      LogsFixtures.log_with_session(router, "search", %{
        final_provider: "xai",
        request_body:
          Jason.encode!(%{
            input: "Recent news",
            tools: [%{type: "x_search", allowed_x_handles: ["private"]}, %{type: "web_search"}],
            tool_choice: "required"
          }),
        response_body:
          Jason.encode!(%{
            output: [
              %{type: "x_search_call", id: "xs_1", action: %{query: "private search"}},
              %{type: "web_search_call", id: "ws_1"},
              %{type: "function_call", name: "lookup", arguments: "{}"},
              %{
                type: "message",
                content: [
                  %{
                    type: "output_text",
                    text: "Latest results",
                    annotations: [
                      %{type: "url_citation", url: "https://example.com/news", title: "News"},
                      %{type: "url_citation", url: "javascript:alert(1)"}
                    ]
                  }
                ]
              }
            ],
            dodo_stream_events: [%{type: "response.output_item.done"}],
            usage: %{server_side_tool_usage_details: %{x_posts_fetched: 12, x_users_fetched: 0}}
          })
      })

    %{log: log, scope: Scope.for_user(user)}
  end

  test "search evidence is visible on conversation and trace", %{conn: conn, log: log} do
    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}")
    assert has_element?(view, "#xai-answer", "Latest results")

    for tab <- ["conversation", "trace"] do
      if tab == "trace", do: view |> element("#log-trace-tab") |> render_click()

      for value <- [
            "required",
            "allowed_x_handles",
            "private search",
            "web_search_call",
            "lookup",
            "X posts fetched",
            "X users fetched",
            "response.output_item.done"
          ] do
        assert has_element?(view, "#xai-evidence", value)
      end

      assert has_element?(view, "#xai-evidence a[href='https://example.com/news']", "News")
      refute has_element?(view, "#xai-evidence a[href^='javascript:']")
    end
  end

  test "tool events link to the request and respect body access", %{scope: scope, log: log} do
    assert {:ok, trace} = Timeline.fetch(scope, "search")
    assert [request, x, web, fun] = trace.events
    assert request.attributes["x_posts_fetched"] == 12
    assert request.attributes["x_users_fetched"] == 0
    assert request.attributes["tool_choice"] == "required"
    assert request.attributes["citations"] == ["https://example.com/news"]
    assert x.track == "tools" and x.log_id == log.id and x.parent_span_id == request.span_id
    assert web.name == "web_search_call"
    assert fun.label == "lookup"
    assert {:ok, limited} = Timeline.fetch(scope, "search", bodies: false)

    for value <- ["private", "lookup", "example.com", "required", "Latest results"] do
      refute Jason.encode!(limited) =~ value
    end
  end
end
