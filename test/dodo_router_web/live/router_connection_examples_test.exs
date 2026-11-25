defmodule DodoRouterWeb.RouterConnectionExamplesTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures

  setup :register_and_log_in_user

  setup %{conn: conn, user: user} do
    {router, _key} = DodoRouter.RoutersFixtures.router_fixture(user)
    {:ok, view, _html} = live(conn, ~p"/routers/#{router}")

    %{
      view: view,
      router: router,
      router_url: DodoRouterWeb.Endpoint.url() <> "/r/" <> router.slug
    }
  end

  test "the SDKs append their resource path to the copied base URL exactly once", %{
    view: view,
    router_url: router_url
  } do
    for {format, sdk_path, resource} <- [
          {"anthropic", "/v1/messages", "/v1/messages"},
          {"openai_responses", "/responses", "/v1/responses"},
          {"openai_chat", "/chat/completions", "/v1/chat/completions"}
        ],
        language <- ["python", "node"] do
      example = select_example(view, format, language)
      [_, sdk_base] = Regex.run(~r/(?:base_url=|baseURL:\s*)["']([^"']+)["']/, example)

      assert sdk_base <> sdk_path == router_url <> resource
      assert copied_text(view, "#copy-connect-url") == sdk_base
      assert has_element?(view, "#connect-url", sdk_base)
      assert has_element?(view, "#connect-url-label", "SDK base URL")

      case language do
        "python" -> assert example =~ ~s(os.environ["DODO_ROUTER_API_KEY"])
        "node" -> assert example =~ "process.env.DODO_ROUTER_API_KEY"
      end
    end
  end

  test "curl sends a model, request payload, and router credential to the selected endpoint", %{
    view: view,
    router_url: router_url
  } do
    for {format, resource} <- [
          {"openai_chat", "/v1/chat/completions"},
          {"openai_responses", "/v1/responses"},
          {"anthropic", "/v1/messages"}
        ] do
      example = select_example(view, format, "curl")
      assert example =~ router_url <> resource
      assert example =~ "$DODO_ROUTER_API_KEY"
      assert copied_text(view, "#copy-connect-url") == router_url <> resource
      assert has_element?(view, "#connect-url-label", "Request URL")

      [_, json] = Regex.run(~r/-d '([^']+)'/s, example)
      assert %{"model" => "default"} = payload = Jason.decode!(json)

      case format do
        "openai_responses" -> assert is_binary(payload["input"])
        _ -> assert [%{"role" => "user", "content" => _}] = payload["messages"]
      end
    end
  end

  test "provides a credential check that only calls the router's models endpoint", %{
    view: view,
    router_url: router_url,
    router: router
  } do
    check = copied_text(view, "#copy-key-check")
    assert check =~ ~s(curl -i "#{router_url}/v1/models")
    assert check =~ ~s(-H "Authorization: Bearer $DODO_ROUTER_API_KEY")
    assert has_element?(view, "#connect-credentials a[href='/api-keys#router-#{router.id}']")
  end

  test "links a first failed call and its successful retry to their own traces", %{
    view: view,
    router: router,
    conn: conn
  } do
    log_fixture(router, %{traffic_type: "playground"})
    refute has_element?(view, "#connect-result a")

    failed = log_fixture(router, %{status: "error", http_status: 502})

    assert has_element?(
             view,
             "#connect-result a[href^='/logs/#{failed.request_id}']",
             "Inspect failure"
           )

    served = log_fixture(router, %{status: "fallback"})

    assert has_element?(
             view,
             "#connect-result a[href^='/logs/#{served.request_id}']",
             "View trace"
           )

    assert has_element?(view, "#connect-result", "First response received")

    log_fixture(router)
    assert has_element?(view, "#connect-result a[href^='/logs/#{served.request_id}']")

    {:ok, trace, _} =
      view |> element("#connect-result a") |> render_click() |> follow_redirect(conn)

    assert has_element?(trace, "[role='tab'][phx-value-tab='trace'][aria-selected='true']")
    assert has_element?(trace, "#trace-node-client-response")
    assert has_element?(trace, "#log-back-link[href='/routers/#{router.id}']")
  end

  defp select_example(view, format, language) do
    view |> element(~s(#connect button[phx-value-format="#{format}"])) |> render_click()
    view |> element(~s(#connect button[phx-value-language="#{language}"])) |> render_click()

    copied_text(view, "#copy-snippet")
  end

  defp copied_text(view, selector) do
    [text] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("data-copy")

    text
  end
end
