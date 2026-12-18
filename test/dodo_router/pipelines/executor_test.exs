defmodule DodoRouter.Pipelines.ExecutorTest do
  use DodoRouter.DataCase, async: false
  import Plug.Conn
  alias DodoRouter.{AccountsFixtures, Models, ProvidersFixtures, RoutersFixtures}
  alias DodoRouter.Pipelines.Executor

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "elevenlabs"})

    stage = %{
      "type" => "speech",
      "provider_key_id" => key.id,
      "model" => "eleven_flash_v2_5",
      "voice" => "reader",
      "voices" => %{"Fox" => "fox"},
      "seconds" => 1
    }

    %{scope: DodoRouter.Accounts.Scope.for_user(user), router: router, stage: stage}
  end

  test "multi-character audio is joined in order and cut to the requested duration", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      text = Jason.decode!(body)["text"]
      send(self(), {:request, conn.request_path, text})
      byte = if text == "Hello", do: "A", else: "B"
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, :binary.copy(byte, 32_000))
    end)

    assert {:ok, result} =
             Executor.execute(
               ctx.scope,
               ctx.router,
               ctx.stage,
               "Narrator: Hello\nFox: Goodbye\nNarrator: Extra",
               fn -> false end
             )

    assert_received {:request, "/v1/text-to-speech/reader/stream", "Hello"}
    assert_received {:request, "/v1/text-to-speech/fox/stream", "Goodbye"}
    refute_received {:request, _, _}
    assert <<"RIFF", 48036::little-32, "WAVE", _::binary-size(32), pcm::binary>> = result.wav
    assert pcm == :binary.copy("A", 32_000) <> :binary.copy("B", 16_000)
    assert is_integer(result.metrics["first_audio_ms"])
    assert result.metrics["first_audio_ms"] >= 0
    assert result.metrics["duration_ms"] == 1000
    assert_in_delta result.cost_usd, 12 * 0.00004, 0.00000001
  end

  test "a full opening clip never dispatches or bills the rest of the script", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(self(), {:spoken, Jason.decode!(body)["text"]})
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, :binary.copy("x", 50000))
    end)

    {:ok, reserved} = Executor.estimate(ctx.scope, ctx.router, ctx.stage, 0)

    part = fn text, partial, final? ->
      Executor.preview(
        ctx.scope,
        ctx.router,
        ctx.stage,
        text,
        fn -> false end,
        reserved,
        partial,
        final?
      )
    end

    assert {:ok, opening} = part.("Fox: Listen!", nil, false)
    assert {:ok, result} = part.("Fox: Listen! Keep going.\nNarrator: No.", opening, true)
    assert_received {:spoken, "Listen!"}
    refute_received {:spoken, _}
    assert result.metrics["requests"] == 1
    assert result.metrics["duration_ms"] == 1000
    assert result.metrics["characters"] == 7
    assert_in_delta result.cost_usd, 7 * 0.00004, 0.00000001
  end

  test "single speaker strips labels, enforces the input budget and forwards voice settings",
       ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(self(), {:speech, conn.request_path, Jason.decode!(body)})
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, <<0, 0>>)
    end)

    settings = %{"speed" => 0.95}
    sample = "narrator: Hello\nFox: Welcome"

    stage =
      Map.merge(ctx.stage, %{
        "voices" => %{},
        "voice_settings" => settings,
        "max_characters" => String.length(sample)
      })

    assert {:ok, _} =
             Executor.execute(ctx.scope, ctx.router, stage, sample <> "!!!", fn -> false end)

    assert_received {:speech, "/v1/text-to-speech/reader/stream",
                     %{"text" => "Hello\nWelcome", "voice_settings" => ^settings}}

    refute_received {:speech, _, _}
  end

  test "rate limits identify a speech provider refusal", ctx do
    Req.Test.stub(__MODULE__, fn conn -> send_resp(conn, 429, "private") end)

    assert {:error, "Speech synthesis rate limited (HTTP 429)."} =
             Executor.execute(ctx.scope, ctx.router, ctx.stage, "Hi", fn -> false end)
  end

  test "incomplete PCM frames never yield an invalid WAV", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, <<0>>)
    end)

    assert {:error, _} = Executor.execute(ctx.scope, ctx.router, ctx.stage, "Hi", fn -> false end)
  end

  test "cancellation during streamed audio stops the cast before another provider request", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      send(self(), {:speech, conn.request_path})
      send(self(), :stop)
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, <<0, 0>>)
    end)

    cancelled? = fn ->
      receive do
        :stop -> true
      after
        0 -> false
      end
    end

    assert {:error, "Cancelled."} =
             Executor.execute(
               ctx.scope,
               ctx.router,
               ctx.stage,
               "Narrator: Hello\nFox: Goodbye",
               cancelled?
             )

    assert_received {:speech, "/v1/text-to-speech/reader/stream"}
    refute_received {:speech, _}
  end

  test "Gemini includes reasoning tokens in the spend and respects the stage cap", ctx do
    key =
      ProvidersFixtures.provider_key_fixture(ctx.scope.user, %{
        provider_slug: "google",
        label: "Gemini"
      })

    stage = %{
      "type" => "text",
      "provider_key_id" => key.id,
      "model" => "test-gemini",
      "max_tokens" => 128,
      "usd_per_million_input_tokens" => 1,
      "usd_per_million_output_tokens" => 2
    }

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(self(), {:gemini, Jason.decode!(body)})

      Req.Test.json(conn, %{
        candidates: [%{content: %{parts: [%{text: "Fable"}]}, finishReason: "STOP"}],
        usageMetadata: %{
          promptTokenCount: 10,
          candidatesTokenCount: 15,
          thoughtsTokenCount: 5,
          totalTokenCount: 30
        }
      })
    end)

    assert {:ok, result} = Executor.execute(ctx.scope, ctx.router, stage, "Tell", fn -> false end)
    assert_received {:gemini, %{"generationConfig" => %{"maxOutputTokens" => 128}}}
    assert result.cost_usd == 0.00005
    assert result.metrics["output_tokens"] == 20
  end

  test "missing prices, foreign keys and cancellation fail before sending", ctx do
    stage = %{ctx.stage | "model" => "unpriced"}
    assert {:error, _} = Executor.estimate(ctx.scope, ctx.router, stage, 300)

    assert {:ok, _} =
             Executor.estimate(
               ctx.scope,
               ctx.router,
               Map.put(stage, "usd_per_1000_characters", 0.10),
               300
             )

    other = AccountsFixtures.user_fixture()
    assert {:error, _} = Executor.estimate(%{user: other}, ctx.router, ctx.stage, 300)
    {foreign_router, _} = RoutersFixtures.router_fixture(other)
    foreign_writer = ProvidersFixtures.provider_key_fixture(other, %{provider_slug: "moonshot"})

    writer = %{
      "type" => "text",
      "provider_key_id" => foreign_writer.id,
      "model" => "test",
      "usd_per_million_input_tokens" => 2,
      "usd_per_million_output_tokens" => 3
    }

    assert {:error, _} = Executor.estimate(%{user: other}, foreign_router, ctx.stage, 300)
    assert {:error, _} = Executor.estimate(ctx.scope, ctx.router, writer, 300)
    assert {:error, _} = Executor.execute(ctx.scope, ctx.router, writer, "Hello", fn -> false end)

    assert {:error, _} =
             Executor.execute(%{user: other}, foreign_router, ctx.stage, "Hello", fn -> false end)

    assert {:error, _} =
             Executor.execute(ctx.scope, ctx.router, ctx.stage, "Test", fn -> true end)
  end

  test "text calls the selected adapter and model with stage-specific options and records usage",
       ctx do
    key =
      ProvidersFixtures.provider_key_fixture(ctx.scope.user, %{
        provider_slug: "moonshot",
        label: "writer"
      })

    {:ok, _} =
      Models.create_model(%{
        provider_slug: "moonshot",
        model_id: "writer-test",
        display_name: "Writer",
        input_price_per_million: 1,
        output_price_per_million: 2
      })

    stage = %{
      "type" => "text",
      "provider_key_id" => key.id,
      "model" => "writer-test",
      "system_prompt" => "Story",
      "max_tokens" => 200
    }

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(self(), {:body, Jason.decode!(body)})

      Req.Test.json(conn, %{
        choices: [%{message: %{content: "Fable"}}],
        usage: %{prompt_tokens: 10, completion_tokens: 20}
      })
    end)

    assert {:ok, reserved} = Executor.estimate(ctx.scope, ctx.router, stage, 4)
    assert {:ok, result} = Executor.execute(ctx.scope, ctx.router, stage, "Tell", fn -> false end)

    assert_received {:body,
                     %{
                       "model" => "writer-test",
                       "max_tokens" => 200,
                       "messages" => [%{"content" => "Story"}, %{"content" => "Tell"}]
                     }}

    assert result.output == "Fable"
    assert result.cost_usd == 0.00005
    assert reserved > result.cost_usd

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> put_status(403) |> Req.Test.json(%{error: %{message: "private request data"}})
    end)

    assert {:error, "Writer rejected the request (HTTP 403)."} =
             Executor.execute(ctx.scope, ctx.router, stage, "Tell", fn -> false end)
  end
end
