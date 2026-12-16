defmodule DodoRouterWeb.XAIResponsesTest do
  use DodoRouterWeb.ConnCase, async: false

  alias DodoRouter.{
    AccountsFixtures,
    ProvidersFixtures,
    RoutersFixtures,
    Routers,
    Repo,
    Logs.RequestLog
  }

  @request %{
    "model" => "alias",
    "input" => "Search for the xAI launch",
    "tools" => [
      %{"type" => "x_search", "allowed_x_handles" => ["xai"]},
      %{"type" => "web_search", "filters" => %{"allowed_domains" => ["x.ai"]}},
      %{
        "type" => "function",
        "name" => "save",
        "strict" => true,
        "parameters" => %{"type" => "object"}
      }
    ],
    "tool_choice" => "required",
    "parallel_tool_calls" => false,
    "include" => ["inline_citations"],
    "store" => false
  }
  @result %{
    "id" => "resp_xai",
    "object" => "response",
    "status" => "completed",
    "model" => "grok-resolved",
    "output" => [
      %{
        "type" => "custom_tool_call",
        "id" => "xs",
        "name" => "x_keyword_search",
        "input" => ~s({"query":"from:xai"})
      },
      %{"type" => "web_search_call", "id" => "ws"},
      %{"type" => "function_call", "name" => "save", "arguments" => "{}", "call_id" => "fc"},
      %{
        "type" => "message",
        "content" => [
          %{
            "type" => "output_text",
            "text" => "Launch",
            "annotations" => [
              %{
                "type" => "url_citation",
                "url" => "https://x.ai/news",
                "start_index" => 0,
                "end_index" => 6
              }
            ]
          }
        ]
      }
    ],
    "usage" => %{
      "input_tokens" => 12,
      "input_tokens_details" => %{"cached_tokens" => 3},
      "output_tokens" => 6,
      "total_tokens" => 18,
      "server_side_tool_usage_details" => %{"x_posts_fetched" => 5, "x_users_fetched" => 2}
    }
  }
  setup do
    user = AccountsFixtures.user_fixture()
    {router, key} = RoutersFixtures.router_fixture(user)
    provider = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "xai"})

    {:ok, _} =
      Routers.create_routing_step(router, %{
        provider: "xai",
        provider_key_id: provider.id,
        model: "grok-test"
      })

    old = Application.get_env(:dodo_router, :xai_responses_req_options)
    Application.put_env(:dodo_router, :xai_responses_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :xai_responses_req_options, old),
        else: Application.delete_env(:dodo_router, :xai_responses_req_options)
    end)

    %{router: router, key: key, user: user}
  end

  defp send_request(ctx, body) do
    ctx.conn
    |> put_req_header("authorization", "Bearer " <> ctx.key)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-session-id", "test-search")
    |> post("/r/#{ctx.router.slug}/v1/responses", Jason.encode!(body))
  end

  test "native request, response and trace retain search declarations, annotations and usage",
       ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/responses"
      assert conn.host == "api.x.ai"
      assert get_req_header(conn, "authorization") == ["Bearer test-api-key"]
      {:ok, raw, conn} = read_body(conn)
      assert Jason.decode!(raw) == %{@request | "model" => "grok-test"}
      Req.Test.json(conn, @result)
    end)

    assert json_response(send_request(ctx, @request), 200) == @result
    log = Repo.one!(RequestLog)
    assert Jason.decode!(log.request_body) == @request
    assert Jason.decode!(log.response_body) == @result
    assert log.tools_invoked == ["x_keyword_search", "web_search", "save"]

    assert {log.prompt_tokens, log.completion_tokens, log.total_tokens, log.cache_read_tokens} ==
             {12, 6, 18, 3}

    assert [step] = log.attempted_steps
    assert step["endpoint"] == "https://api.x.ai/v1/responses"
    assert Jason.decode!(step["outbound_body"]) == %{@request | "model" => "grok-test"}
    refute inspect(step) =~ "test-api-key"
  end

  test "native history survives the wire and large image data is removed from log copies", ctx do
    data = "data:image/png;base64," <> String.duplicate("a", 2000)
    input = [%{"role" => "user", "content" => [%{"type" => "input_image", "image_url" => data}]}]

    request = %{
      @request
      | "input" => input,
        "tool_choice" => %{"type" => "function", "name" => "save"}
    }

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = read_body(conn)
      assert Jason.decode!(raw) == %{request | "model" => "grok-test"}
      Req.Test.json(conn, @result)
    end)

    assert json_response(send_request(ctx, request), 200) == @result
    log = Repo.one!(RequestLog)
    assert "request_base64_truncated" in log.truncation_flags
    refute log.request_body =~ data
    refute Jason.encode!(log.attempted_steps) =~ data
  end

  test "native idempotency preserves output and includes untranslated fields in request identity",
       ctx do
    ctx = %{ctx | conn: put_req_header(ctx.conn, "idempotency-key", "native-retry")}
    Req.Test.expect(__MODULE__, 1, fn conn -> Req.Test.json(conn, @result) end)
    assert json_response(send_request(ctx, @request), 200) == @result
    replay = send_request(ctx, @request)
    assert get_resp_header(replay, "idempotent-replayed") == ["true"]
    assert json_response(replay, 200) == @result
    assert json_response(send_request(ctx, %{@request | "store" => true}), 409)["error"]
  end

  test "a chat-only first step can decline search without changing the next native attempt",
       ctx do
    [xai] = Routers.list_routing_steps(ctx.router)
    provider = ProvidersFixtures.provider_key_fixture(ctx.user)

    {:ok, chat} =
      Routers.create_routing_step(ctx.router, %{
        provider: "test_provider",
        model: "test-model",
        provider_key_id: provider.id
      })

    {:ok, _} = Routers.reorder_routing_steps(ctx.router, [chat.id, xai.id])

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = read_body(conn)
      assert Jason.decode!(raw) == %{@request | "model" => "grok-test"}
      Req.Test.json(conn, @result)
    end)

    assert json_response(send_request(ctx, @request), 200) == @result
    log = Repo.one!(RequestLog)
    assert log.status == "fallback"
    assert [first, second] = log.attempted_steps
    assert first["error_body"] =~ "unsupported_responses_item"
    assert second["endpoint"] == "https://api.x.ai/v1/responses"
    assert Jason.decode!(log.request_body) == @request
  end

  for status <- ["completed", "failed"] do
    test "stream forwards exact native frames once including response.#{status}", ctx do
      status = unquote(status)
      fallback = ProvidersFixtures.provider_key_fixture(ctx.user)

      {:ok, _} =
        Routers.create_routing_step(ctx.router, %{
          provider: "test_provider",
          model: "test-model",
          provider_key_id: fallback.id
        })

      events = [
        %{"type" => "response.created", "response" => %{"id" => "resp_xai"}},
        %{"type" => "response.output_item.added", "item" => hd(@result["output"])},
        %{"type" => "response.x_search_call.in_progress", "item_id" => "xs"},
        %{"type" => "response." <> status, "response" => %{@result | "status" => status}}
      ]

      wire =
        Enum.map_join(events, fn e ->
          "event: #{e["type"]}\r\ndata: #{Jason.encode!(e)}\r\n\r\n"
        end)

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> put_resp_content_type("text/event-stream") |> send_resp(200, wire)
      end)

      assert response(send_request(ctx, Map.put(@request, "stream", true)), 200) == wire
      log = Repo.one!(RequestLog)
      assert length(log.attempted_steps) == 1
      assert log.status == if(status == "completed", do: "success", else: "error")
      assert Jason.decode!(log.response_body)["dodo_stream_events"] == events
    end
  end
end
