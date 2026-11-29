defmodule DodoRouter.Proxy.ChatAudioTest do
  use DodoRouter.DataCase, async: false

  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, RoutersFixtures}
  alias DodoRouter.Proxy.{Adapter, FallbackChain}
  alias DodoRouter.Proxy.Adapters.{Mistral, OpenAICompatible}
  alias DodoRouter.Routers.RoutingStep

  @request %{
    "model" => "voice-router",
    "audio" => %{"voice" => "alloy", "format" => "pcm16"},
    "modalities" => ["text", "audio"],
    "messages" => [
      %{"role" => "assistant", "audio" => %{"id" => "audio_previous"}},
      %{
        "role" => "user",
        "content" => [
          %{"type" => "text", "text" => "Repeat this"},
          %{"type" => "input_audio", "input_audio" => %{"data" => "AAAA", "format" => "wav"}}
        ]
      }
    ]
  }

  @audio %{"id" => "audio_next", "data" => "AQID", "transcript" => "Hello", "expires_at" => 123}
  @usage %{
    "prompt_tokens" => 38,
    "completion_tokens" => 12,
    "prompt_tokens_details" => %{"audio_tokens" => 10, "cached_tokens" => 8},
    "completion_tokens_details" => %{"audio_tokens" => 7}
  }

  setup do
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.default_options(adapter: __MODULE__, retry: false)
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})

    step = %RoutingStep{
      provider: "openai",
      model: "gpt-audio-1.5",
      provider_key_id: key.id,
      provider_key: key,
      position: 0
    }

    %{router: router, step: step}
  end

  test "audio parts, output settings, and assistant references survive fallback transformations",
       %{step: step} do
    body =
      @request
      |> Mistral.transform_request()
      |> OpenAICompatible.build_request_body(step, [])

    assert Map.drop(body, ["model"]) == Map.drop(@request, ["model"])
  end

  test "a known text-only step cannot silently answer an audio request", %{
    router: router,
    step: step
  } do
    alias DodoRouter.Models
    alias DodoRouter.Models.Sync

    {:ok, _model} =
      Models.upsert_model(
        Sync.parse_model("openai", "text-only", %{
          "modalities" => %{"input" => ["text"], "output" => ["text"]}
        })
      )

    for request <- [
          Map.drop(@request, ["audio", "modalities"]),
          Map.put(@request, "messages", [%{"role" => "user", "content" => "Say hello"}])
        ] do
      result = FallbackChain.execute(request, [%{step | model: "text-only"}, step], router.id)
      assert result.status == :fallback
      assert hd(result.attempted_steps).error == "unsupported_chat_audio"
      assert_receive {:upstream, _, %{"model" => "gpt-audio-1.5"}}
      refute_received {:upstream, _, %{"model" => "text-only"}}
    end
  end

  for stream <- [false, true] do
    @stream stream
    test "a format-converting step yields to OpenAI with intact audio and usage (stream=#{stream})",
         %{router: router, step: step} do
      parent = self()

      result =
        FallbackChain.execute(
          @request,
          [%{step | provider: "anthropic", model: "claude"}, %{step | position: 1}],
          router.id,
          stream: @stream,
          send_chunk: fn data -> send(parent, {:sse, data}) end
        )

      assert result.status == :fallback
      assert [skipped, _success] = result.attempted_steps
      assert skipped.error == "unsupported_chat_audio"
      assert skipped.outbound_body == nil
      refute_received {:upstream, "api.anthropic.com", _}
      assert_received {:upstream, "api.openai.com", body}
      assert body["model"] == step.model
      assert Map.take(body, ["audio", "modalities", "messages"]) == Map.drop(@request, ["model"])

      response = result.final_response
      assert get_in(response, ["choices", Access.at(0), "message", "audio"]) == @audio
      assert response["usage"] == @usage
      assert Adapter.extract_usage(response).cache_read_tokens == 8

      if @stream do
        wire = collect_wire([])
        assert {{:chunks_then_done, chunks}, ""} = Adapter.parse_sse_chunk(wire)

        assert Enum.map(chunks, &get_in(&1, ["choices", Access.at(0), "delta", "audio"])) ==
                 [
                   %{"id" => "audio_next"},
                   %{"data" => "AQ==", "transcript" => "Hel"},
                   %{"data" => "AgM=", "transcript" => "lo"},
                   %{"expires_at" => 123},
                   nil
                 ]
      end
    end
  end

  test "a failed output stream never splices in audio from another generation", %{
    router: router,
    step: step
  } do
    step = %{step | model: "interrupt-stream"}

    result =
      FallbackChain.execute(@request, [step, %{step | position: 1}], router.id, stream: true)

    assert result.status == :error
    assert [_] = result.attempted_steps
    assert_received {:upstream, "api.openai.com", _}
    refute_received {:upstream, _, _}
  end

  test "audio-only input and output-only requests report incompatible routes to callers", %{
    router: router,
    step: step
  } do
    for request <- [
          %{"messages" => [List.last(@request["messages"])]},
          %{"messages" => [List.first(@request["messages"])]},
          %{"messages" => [], "modalities" => ["text", "audio"]}
        ] do
      result = FallbackChain.execute(request, [%{step | provider: "google"}], router.id)

      assert {400, %{error: %{code: "unsupported_chat_audio"}}} =
               DodoRouter.Proxy.error_response(result.attempted_steps)

      refute_received {:upstream, _, _}
    end
  end

  # Req's transport boundary. Both calls and streams execute the real OpenAI adapter.
  def run(req) do
    body = Jason.decode!(req.body)
    send(self(), {:upstream, req.url.host, body})

    cond do
      body["model"] == "interrupt-stream" ->
        event = frame(%{"id" => "audio_interrupted"})
        req.into.({:data, event}, {req, Req.Response.new(status: 200)})
        {req, %Req.TransportError{reason: :closed}}

      req.into ->
        feed_stream(req)

      true ->
        response = %{
          "choices" => [%{"message" => %{"role" => "assistant", "audio" => @audio}}],
          "usage" => @usage
        }

        {req, Req.Response.new(status: 200, body: response)}
    end
  end

  defp feed_stream(req) do
    # A single large audio event typically spans several transport reads.
    stream =
      frame(%{"id" => "audio_next"}) <>
        frame(%{"data" => "AQ==", "transcript" => "Hel"}) <>
        frame(%{"data" => "AgM=", "transcript" => "lo"}) <>
        frame(%{"expires_at" => 123}) <>
        "data: " <> Jason.encode!(%{"choices" => [], "usage" => @usage}) <> "\n\ndata: [DONE]\n\n"

    for(<<byte <- stream>>, do: <<byte>>)
    |> Enum.reduce_while({req, Req.Response.new(status: 200)}, fn fragment, pair ->
      req.into.({:data, fragment}, pair)
    end)
  end

  defp frame(audio) do
    "data: " <> Jason.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <> "\n\n"
  end

  defp collect_wire(acc) do
    receive do
      {:sse, data} -> collect_wire([data | acc])
    after
      0 -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end
