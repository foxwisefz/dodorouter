defmodule DodoRouterWeb.VoiceTurnReplayTest do
  use DodoRouterWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures, ProvidersFixtures, Logs.VoiceClip, Repo}

  @wav <<"RIFF", 356::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
         16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data", 320::little-32,
         0::size(2560)>>

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "google"})
    %{router: router, key: key}
  end

  defp turn(router, model, status) do
    log =
      LogsFixtures.log_with_session(router, "mic", %{
        final_provider: "google",
        final_model: model,
        call_type: "realtime",
        response_body:
          Jason.encode!(%{
            audio_capture: %{input: status},
            timeline: [%{type: "input_transcript", text: "Why is the moon bright?"}]
          })
      })

    Repo.insert_all(VoiceClip, [
      %{
        log_id: log.id,
        side: "input",
        wav: @wav,
        duration_ms: 150,
        started_at_ms: DateTime.to_unix(log.inserted_at, :millisecond)
      }
    ])

    log
  end

  test "single-turn replay offers only complete inputs and keeps the full replay available",
       ctx do
    log = turn(ctx.router, "gemini-live-sample", "saved")
    partial = turn(ctx.router, "partial", "partial")
    {:ok, view, _} = live(ctx.conn, ~p"/sessions/mic/timeline")

    assert has_element?(
             view,
             "#voice-turn-form option[value='#{log.id}']",
             "Why is the moon bright?"
           )

    refute has_element?(view, "#voice-turn-form option[value='#{partial.id}']")
    assert has_element?(view, "#voice-turn-form input[value='gemini-live-sample']")
    assert has_element?(view, "#voice-turn-form option[value='#{ctx.key.id}']")
    assert has_element?(view, "#voice-turn-form option[value='disabled']")
    assert has_element?(view, "#voice-turn-form option[value='minimal']")
    assert has_element?(view, "#live-trial-form")
    assert has_element?(view, "#voice-session-form option[value='gemini-live-duplex-1']")
    assert has_element?(view, "#voice-session-form option[value='gpt-live-1.2']")

    view
    |> form("#voice-session-form",
      session_replay: %{provider_key_id: ctx.key.id, model: "gemini-live-duplex-1"}
    )
    |> render_submit()

    assert has_element?(view, "#voice-session-error", "complete")
  end

  test "selecting a turn changes the audio preview and recorded model, keeping explicit overrides",
       ctx do
    one = turn(ctx.router, "gemini-model-1", "saved")
    two = turn(ctx.router, "gemini-model-2", "saved")
    {:ok, view, _} = live(ctx.conn, ~p"/sessions/mic/timeline")
    view |> form("#voice-turn-form", turn: %{log_id: two.id}) |> render_change()
    assert has_element?(view, "#voice-turn-form audio[src='/logs/#{two.id}/audio/input']")
    assert has_element?(view, "#voice-turn-form input[value='gemini-model-2']")

    view
    |> form("#voice-turn-form", turn: %{log_id: one.id, model: "custom-model"})
    |> render_change()

    assert has_element?(view, "#voice-turn-form audio[src='/logs/#{one.id}/audio/input']")
    assert has_element?(view, "#voice-turn-form input[value='custom-model']")
  end

  test "invalid setup cannot start a paid replay and retains edits", ctx do
    log = turn(ctx.router, "gemini-live-sample", "saved")
    {:ok, view, _} = live(ctx.conn, ~p"/sessions/mic/timeline")

    view
    |> form("#voice-turn-form",
      turn: %{
        log_id: log.id,
        provider_key_id: ctx.key.id,
        model: "other-model",
        thinking_level: "low",
        system_prompt: "Explain simply",
        setup: "[]",
        tool_mode: "recorded"
      }
    )
    |> render_submit()

    assert has_element?(view, "#voice-turn-error", "JSON object")
    assert has_element?(view, "#voice-turn-form input[value='other-model']")
    assert has_element?(view, "#voice-turn-form option[value='low'][selected]")
  end

  test "a finished run shows the answer, audio, timing and log link", ctx do
    log = turn(ctx.router, "gemini-3.1-flash-live-preview", "saved")
    old = Application.get_env(:dodo_router, :voice_replay_driver)

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :voice_replay_driver, old),
        else: Application.delete_env(:dodo_router, :voice_replay_driver)
    end)

    owner = self()

    Application.put_env(:dodo_router, :voice_replay_driver, fn _, _, setup, _, _, _ ->
      send(owner, {:started, setup})

      {:ok,
       %{
         status: "completed",
         usage: %{},
         transcript: %{"output" => "Reflected sunlight"},
         latency_ms: 1200,
         ttfb_ms: 260,
         timeline: [],
         capture:
           {%{"output" => "saved"},
            [%{side: "output", duration_ms: 10, wav: @wav, started_at_ms: 100}]}
       }}
    end)

    {:ok, view, _} = live(ctx.conn, ~p"/sessions/mic/timeline")

    view
    |> form("#voice-turn-form",
      turn: %{
        log_id: log.id,
        provider_key_id: ctx.key.id,
        thinking_level: "minimal",
        setup: ~s({"generationConfig":{"temperature":0.5}}),
        tool_mode: "disabled"
      }
    )
    |> render_submit()

    assert_receive {:started,
                    %{
                      "generationConfig" => %{
                        "temperature" => 0.5,
                        "thinkingConfig" => %{"thinkingLevel" => "MINIMAL"}
                      }
                    }},
                   3000

    assert finished?(view, 150)
    assert has_element?(view, "#voice-turn-result", "Reflected sunlight")
    assert has_element?(view, "#voice-turn-result a[href^='/logs/']")
    assert has_element?(view, "#voice-turn-result audio[src$='/audio/output']")
    assert has_element?(view, "#voice-turn-result", "260 ms")
  end

  defp finished?(_, 0), do: false

  defp finished?(view, n) do
    if has_element?(view, "#voice-turn-result"),
      do: true,
      else:
        (
          Process.sleep(25)
          finished?(view, n - 1)
        )
  end

  test "switching to OpenAI shows the destination and replaces Gemini controls", ctx do
    key =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai", label: "Studio"})

    codex =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{
        provider_slug: "openai-codex",
        label: "Codex Key 1"
      })

    turn(ctx.router, "gemini-4-live", "saved")
    {:ok, view, _} = live(ctx.conn, ~p"/sessions/mic/timeline")
    assert has_element?(view, "#voice-turn-form option[value='#{codex.id}']", "Codex Key 1")
    view |> form("#voice-turn-form", turn: %{provider_key_id: codex.id}) |> render_change()
    assert has_element?(view, "#voice-turn-form input[value='gpt-realtime-2.1']")
    assert has_element?(view, "#voice-turn-form option[value='#{key.id}']", "OpenAI")
    refute has_element?(view, "#live-trial-form option[value='#{key.id}']")
    view |> form("#voice-turn-form", turn: %{provider_key_id: key.id}) |> render_change()
    assert has_element?(view, "#voice-turn-form input[value='gpt-realtime-2.1']")
    assert has_element?(view, "#voice-turn-form [name='turn[voice]']")
    refute has_element?(view, "#voice-turn-form [name='turn[thinking_level]']")
    assert has_element?(view, "#voice-turn-form", "OpenAI")
  end
end
