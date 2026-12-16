defmodule DodoRouter.Proxy.Adapters.XAIResponsesTest do
  use ExUnit.Case, async: false
  alias DodoRouter.Proxy.Adapters.XAIResponses
  alias DodoRouter.Routers.RoutingStep

  @step %RoutingStep{provider: "xai", model: "grok-4"}
  @request %{
    "input" => "Search",
    "tools" => [
      %{"type" => "x_search", "allowed_x_handles" => ["xai"]},
      %{"type" => "web_search"}
    ],
    "tool_choice" => "required",
    "store" => false
  }
  @result %{
    "object" => "response",
    "model" => "grok-4",
    "id" => "resp_upstream",
    "status" => "completed",
    "usage" => %{
      "input_tokens" => 14,
      "input_tokens_details" => %{"cached_tokens" => 7},
      "output_tokens" => 2,
      "total_tokens" => 16,
      "server_side_tool_usage_details" => %{"x_posts_fetched" => 3, "x_users_fetched" => 1}
    },
    "output" => [
      %{"type" => "x_search_call", "id" => "x1"},
      %{
        "type" => "message",
        "content" => [
          %{
            "type" => "output_text",
            "text" => "hi",
            "annotations" => [%{"type" => "url_citation", "url" => "https://x.com/xai"}]
          }
        ]
      }
    ]
  }

  setup do
    old = Application.get_env(:dodo_router, :xai_responses_req_options)
    Application.put_env(:dodo_router, :xai_responses_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :xai_responses_req_options, old),
        else: Application.delete_env(:dodo_router, :xai_responses_req_options)
    end)
  end

  test "native request and response survive with normalized cached tokens" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "api.x.ai"
      assert conn.request_path == "/v1/responses"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer provider"]
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw) == Map.put(@request, "model", "grok-4")
      Req.Test.json(conn, @result)
    end)

    assert {:ok, result, meta} =
             XAIResponses.call(@request, @step, "provider", [{"authorization", "Bearer client"}])

    assert Map.delete(result, "_meta") == @result
    assert %{prompt_tokens: 14, completion_tokens: 2, cache_read_tokens: 7} = meta.usage
  end

  test "split SSE with CRLF, custom events and a terminal response passes byte for byte" do
    events = [
      %{"type" => "response.output_item.done", "item" => hd(@result["output"])},
      %{"type" => "response.completed", "response" => @result}
    ]

    raw =
      Enum.map_join(events, fn event ->
        "event: #{event["type"]}\r\ndata: #{Jason.encode!(event)}\r\n\r\n"
      end)

    <<a::binary-size(66), b::binary>> = raw
    stream_stub([a, b])
    assert {:ok, result, meta} = run_stream()
    assert_received {:native_responses, ^a}
    assert_received {:native_responses, ^b}
    assert result["dodo_stream_events"] == events
    assert result["usage"] == @result["usage"]
    assert meta.usage.cache_read_tokens == 7
  end

  test "a broken stream cannot trigger a second generation" do
    stream_stub(["data: {\"type\":\"response.created\"}\n\n"])
    assert {:error, _, %{native_responses_started: true}} = run_stream()
  end

  test "terminal failures remain on the wire and fail the attempt" do
    failed =
      "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"failed\"}}}\n\n"

    stream_stub([failed])
    assert {:error, _, %{native_responses_started: true}} = run_stream()
    assert_received {:native_responses, ^failed}
  end

  test "context overflow before delivery remains eligible for routing policy" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{"error" => %{"code" => "context_length_exceeded"}})
    end)

    assert {:error, :context_overflow, %{status: 400}} = run_stream()
    refute_received {:native_responses, _}
  end

  test "xAI string errors retain their body and use the context overflow policy" do
    body = %{"code" => "InvalidArgument", "error" => "Maximum prompt length is 123 tokens"}

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(body)
    end)

    assert {:error, :context_overflow, %{body: ^body}} =
             XAIResponses.call(@request, @step, "provider")
  end

  test "the event budget never changes delivered bytes or drops terminal usage" do
    large =
      "data: " <>
        Jason.encode!(%{
          "type" => "response.output_text.delta",
          "delta" => String.duplicate("x", 524_288)
        }) <> "\n\n"

    terminal =
      "data: " <>
        Jason.encode!(%{"type" => "response.completed", "response" => @result}) <> "\n\n"

    stream_stub([large, terminal])
    assert {:ok, result, _} = run_stream()
    assert_received {:native_responses, ^large}
    assert_received {:native_responses, ^terminal}
    assert result["dodo_stream_events_truncated"]
    assert result["usage"] == @result["usage"]
  end

  defp stream_stub(chunks) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end)
  end

  defp run_stream do
    XAIResponses.stream(
      Map.put(@request, "stream", true),
      @step,
      "provider",
      fn msg -> send(self(), msg) end,
      []
    )
  end
end
