defmodule DodoRouter.Pipelines.WriterTest do
  use ExUnit.Case, async: false

  alias DodoRouter.Pipelines.Writer
  alias DodoRouter.Proxy.Adapter
  alias DodoRouter.Routers.RoutingStep

  setup do
    old = Req.default_options()
    Req.default_options(adapter: __MODULE__)
    on_exit(fn -> Req.default_options(old) end)
  end

  def run(req), do: Process.get(:fixture).(req)

  for provider <- ~w(wafer google moonshot openai) do
    test "#{provider} streams visible text before the next packet and retains usage" do
      provider = unquote(provider)
      [first, second] = packets(provider)

      Process.put(:fixture, fn req ->
        body = Jason.decode!(req.body)

        if provider == "google" do
          assert req.url.path =~ "streamGenerateContent"
          assert body["generationConfig"]["maxOutputTokens"] == 1024
        else
          assert body["stream"]

          if provider == "moonshot",
            do: refute(body["stream_options"]),
            else: assert(body["stream_options"]["include_usage"])

          assert body["max_tokens"] == 1024
        end

        state = {req, Req.Response.new(status: 200)}
        <<head::binary-size(9), rest::binary>> = first
        {:cont, state} = req.into.({:data, head}, state)
        refute_received {:spoken, _}
        {:cont, state} = req.into.({:data, rest}, state)
        assert_received {:spoken, "Hello."}
        {:cont, state} = req.into.({:data, second}, state)

        refute_received {:spoken, _}
        state
      end)

      assert Writer.supports?(target(provider))
      assert {:ok, body, _} = stream(provider)
      assert_received {:started, started}
      assert body["_writer_started_ms"] == started
      assert is_integer(body["_first_sentence_ms"]) and body["_first_sentence_ms"] >= 0
      assert [%{"message" => %{"content" => "Hello. Goodbye."}}] = body["choices"]

      assert %{prompt_tokens: 5, completion_tokens: 9, total_tokens: 19} =
               Adapter.extract_usage(body)
    end
  end

  test "cancelling a stream stops subsequent text" do
    Process.put(:fixture, fn req ->
      [first, second] = packets("wafer")
      {:cont, state} = req.into.({:data, first}, {req, Req.Response.new(status: 200)})
      Process.put(:cancelled, true)
      Process.sleep(110)
      req.into.({:data, second}, state)
      flunk("writer continued")
    end)

    assert {:error, :cancelled, %{}} = stream("wafer")
    assert_received {:spoken, "Hello."}
    refute_received {:spoken, _}
  end

  test "a script longer than the speech limit without a sentence waits for the full response" do
    Process.put(:fixture, fn req ->
      Enum.reduce(1..30, {req, Req.Response.new(status: 200)}, fn i, state ->
        text = if i == 30, do: ".", else: String.duplicate("a", 1000)
        {:cont, state} = req.into.({:data, sse(%{choices: [%{delta: %{content: text}}]})}, state)
        state
      end)
    end)

    assert {:ok, body, _} = stream("openai")
    refute body["_first_sentence_ms"]
    refute_received {:spoken, _}
  end

  defp target(provider) do
    %{
      adapter: Adapter.Registry.adapter_for(provider),
      step: %RoutingStep{provider: provider, model: "example"}
    }
  end

  defp stream(provider) do
    body = %{"max_tokens" => 1024, "messages" => [%{"role" => "user", "content" => "Story"}]}

    Writer.stream(
      target(provider),
      body,
      "test-key",
      fn text, started ->
        send(self(), {:spoken, text})
        send(self(), {:started, started})
        :ok
      end,
      fn -> Process.get(:cancelled, false) end
    )
  end

  defp packets("google") do
    [
      sse(%{
        candidates: [
          %{
            content: %{
              parts: [%{thought: true, text: "Private."}, %{text: "Hell"}, %{text: "o."}]
            }
          }
        ]
      }),
      sse(%{
        candidates: [%{content: %{parts: [%{text: " Goodbye."}]}, finishReason: "STOP"}],
        usageMetadata: %{promptTokenCount: 5, candidatesTokenCount: 9, totalTokenCount: 19}
      })
    ]
  end

  defp packets(_) do
    [
      sse(%{choices: [%{delta: %{reasoning_content: "Private."}}]}) <>
        sse(%{choices: [%{delta: %{content: "Hello."}}]}),
      sse(%{choices: [%{delta: %{content: " Goodbye."}, finish_reason: "stop"}]}) <>
        sse(%{choices: [], usage: %{prompt_tokens: 5, completion_tokens: 9, total_tokens: 19}})
    ]
  end

  defp sse(data), do: "data: " <> Jason.encode!(data) <> "\n\n"
end
