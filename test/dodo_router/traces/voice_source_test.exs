defmodule DodoRouter.Traces.VoiceSourceTest do
  use DodoRouter.DataCase, async: true
  alias DodoRouter.{AccountsFixtures, Accounts.Scope, LogsFixtures, RoutersFixtures, Repo}
  alias DodoRouter.{Logs.VoiceClip, Traces.VoiceSource}

  @events [
    %{type: "tool_call", id: "t", name: "lookup", args: %{id: 4}},
    %{type: "tool_response", id: "t", name: "lookup", response: %{found: false}}
  ]

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router, scope: Scope.for_user(user)}
  end

  defp turn(router, body, attrs \\ %{}) do
    LogsFixtures.log_with_session(
      router,
      "voice",
      Map.merge(
        %{
          call_type: "realtime",
          final_provider: "google",
          request_body: Jason.encode!(%{setup: %{generationConfig: %{temperature: 0}}}),
          response_body: Jason.encode!(body)
        },
        attrs
      )
    )
  end

  defp mic(log, rate \\ 16000) do
    wav =
      <<"RIFF", 40::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data", 4::little-32,
        "ABCD">>

    Repo.insert!(%VoiceClip{
      log_id: log.id,
      side: "input",
      wav: wav,
      started_at_ms: 123,
      duration_ms: 0
    })

    log
  end

  test "reconstructs earlier same-router context and only selected microphone and tool pairs", %{
    router: r,
    scope: scope
  } do
    {other, _} = RoutersFixtures.router_fixture(scope.user)
    hidden = %{transcript: %{input: "wrong", output: "wrong"}}
    turn(other, hidden)
    turn(r, hidden, %{traffic_type: "conversation_fork"})
    turn(r, hidden, %{end_user_id: "elsewhere"})
    turn(r, %{transcript: %{input: "first", output: "answer"}, timeline: @events})

    source =
      turn(r, %{
        audio_capture: %{input: "saved"},
        timeline: @events,
        transcript: %{input: "current", output: "spoiler"}
      })
      |> mic()

    turn(r, hidden)
    assert {:ok, result} = VoiceSource.load(scope, "voice", source.id, [r.id, other.id])
    assert result.pcm == "ABCD"
    assert result.setup["generationConfig"]["temperature"] == 0
    assert result.tools == [%{name: "lookup", args: %{"id" => 4}, response: %{"found" => false}}]

    assert [
             %{"role" => "user", "parts" => [%{"text" => "first"}]},
             %{"role" => "model", "parts" => [%{"functionCall" => %{"name" => "lookup"}}]},
             %{
               "role" => "user",
               "parts" => [%{"functionResponse" => %{"response" => %{"found" => false}}}]
             },
             %{"role" => "model", "parts" => [%{"text" => "answer"}]}
           ] = result.history
  end

  test "requires original owner, router grant, session, and a complete 16 kHz recording", %{
    router: r,
    scope: scope
  } do
    saved = %{audio_capture: %{input: "saved"}}
    source = mic(turn(r, saved))
    assert {:error, _} = VoiceSource.load(scope, "voice", source.id, [])
    assert {:error, _} = VoiceSource.load(scope, "different", source.id, [r.id])

    assert {:error, _} =
             VoiceSource.load(
               Scope.for_user(AccountsFixtures.user_fixture()),
               "voice",
               source.id,
               [r.id]
             )

    for invalid <- [
          turn(r, saved),
          mic(turn(r, saved), 24000),
          mic(turn(r, %{audio_capture: %{input: "partial"}})),
          mic(turn(r, saved, %{replayed_from_id: source.id})),
          mic(turn(r, saved, %{final_provider: "openai"}))
        ] do
      assert {:error, _} = VoiceSource.load(scope, "voice", invalid.id, [r.id])
    end
  end

  test "reports unavailable history and ignores cancelled calls and unmatched responses", %{
    router: r,
    scope: scope
  } do
    turn(r, %{})
    events = [hd(@events), %{type: "tool_call_cancellation", id: "t"}, List.last(@events)]
    source = mic(turn(r, %{audio_capture: %{input: "saved"}, timeline: events}))

    assert {:ok, %{tools: [], history: [], warnings: [_ | _]}} =
             VoiceSource.load(scope, "voice", source.id, [r.id])
  end
end
