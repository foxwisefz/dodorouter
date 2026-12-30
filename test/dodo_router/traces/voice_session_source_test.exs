defmodule DodoRouter.Traces.VoiceSessionSourceTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    Accounts.Scope,
    AccountsFixtures,
    Logs.VoiceClip,
    LogsFixtures,
    RoutersFixtures,
    Traces.VoiceSource
  }

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    %{scope: Scope.for_user(user), router: router}
  end

  defp clip(router, at, opts \\ []) do
    log =
      LogsFixtures.log_with_session(router, "kids", %{
        call_type: "realtime",
        final_provider: opts[:provider] || "google",
        end_user_id: opts[:user],
        request_body:
          Jason.encode!(%{setup: %{tools: [%{functionDeclarations: [%{name: "search"}]}]}}),
        response_body:
          Jason.encode!(%{
            audio_capture: %{input: opts[:status] || "saved"},
            transcript: %{output: "Original answer"}
          })
      })

    duration = opts[:duration] || 200
    size = duration * 32
    data = :binary.copy(<<0, 1>>, duration * 16)

    wav =
      <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data", size::little-32,
        data::binary>>

    Repo.insert!(%VoiceClip{
      log_id: log.id,
      side: "input",
      duration_ms: duration,
      started_at_ms: at,
      wav: wav
    })

    log.id
  end

  test "whole sessions include Live bridge inputs when the route switched provider", %{
    scope: scope,
    router: router
  } do
    first = clip(router, 1000)
    second = clip(router, 2000, provider: "openai")

    assert {:ok, %{pcm: [%{log_id: ^first}, %{log_id: ^second}]}} =
             VoiceSource.load_session(scope, "kids", [router.id])
  end

  test "GPT-Live socket accounting has a completion marker without another microphone turn", %{
    scope: s,
    router: r
  } do
    id = clip(r, 1000, provider: "openai")
    alias DodoRouter.Proxy.GeminiLiveTimeline
    {events, []} = GeminiLiveTimeline.finish(%GeminiLiveTimeline{}, GeminiLiveTimeline.clock())

    LogsFixtures.log_with_session(r, "kids", %{
      call_type: "realtime",
      final_provider: "openai",
      response_body:
        Jason.encode!(%{
          bridge: "gemini_live_to_gpt_live",
          usage: %{boundary: "socket_close"},
          timeline: events
        })
    })

    assert {:ok, %{pcm: [%{log_id: ^id}]}} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "Duplex final usage alone does not require a microphone clip", %{scope: s, router: r} do
    id = clip(r, 1000)

    LogsFixtures.log_with_session(r, "kids", %{
      call_type: "realtime",
      final_provider: "google",
      final_model: "gemini-live-duplex-1",
      response_body:
        Jason.encode!(%{
          usageMetadata: %{boundary: "socket_close", cumulativeUsage: %{totalAudioSeconds: 7}},
          timeline: [%{type: "session_closed"}]
        })
    })

    assert {:ok, %{pcm: [%{log_id: ^id}]}} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "an explicit end with missing usage is not a missing microphone turn", %{
    scope: s,
    router: r
  } do
    id = clip(r, 1000)

    LogsFixtures.log_with_session(r, "kids", %{
      call_type: "realtime",
      final_provider: "google",
      final_model: "gemini-live-duplex-1",
      response_body:
        Jason.encode!(%{
          dodoEnded: %{outcome: "unconfirmed", usage: "unavailable"},
          usageMetadata: %{boundary: "socket_close", cumulativeUsage: nil},
          timeline: [%{type: "session_closed"}]
        })
    })

    assert {:ok, %{pcm: [%{log_id: ^id}]}} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "uses first microphone timestamps, preserves gaps and starts with empty context", %{
    scope: s,
    router: r
  } do
    last = clip(r, 2_530)
    first = clip(r, 1_000)

    LogsFixtures.log_with_session(r, "kids", %{
      call_type: "realtime",
      final_provider: "google",
      response_body: Jason.encode!(%{timeline: [%{type: "tool_response"}]})
    })

    assert {:ok,
            %{
              history: [],
              tools: [],
              log: %{id: ^first},
              setup: %{"tools" => [_]},
              pcm: [
                %{log_id: ^first, offset_ms: 0, pcm: pcm},
                %{log_id: ^last, offset_ms: 1530}
              ]
            }} = VoiceSource.load_session(s, "kids", [r.id])

    assert byte_size(pcm) == 6400
  end

  test "refuses unavailable, partial and unowned sources", %{scope: s, router: r} do
    clip(r, 1000)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [])

    assert {:error, _} =
             VoiceSource.load_session(Scope.for_user(AccountsFixtures.user_fixture()), "kids", [
               r.id
             ])

    clip(r, 2000, status: "partial")
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "rejects mixed listeners", %{scope: s, router: r} do
    clip(r, 1000)
    clip(r, 2000, user: "other")
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "rejects mixed voice routers", %{scope: s, router: r} do
    {other, _} = RoutersFixtures.router_fixture(s.user)
    clip(r, 1000)
    clip(other, 2000)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id, other.id])
  end

  test "rejects missing timing and missing WAVs", %{scope: s, router: r} do
    id = clip(r, nil)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
    Repo.delete_all(from c in VoiceClip, where: c.log_id == ^id)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "rejects excessive span", %{scope: s, router: r} do
    clip(r, 1000)
    clip(r, 601_000)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
  end

  test "retains all samples at a 212 ms overlap and reports actual scheduling", %{
    scope: s,
    router: r
  } do
    clip(r, 1000, duration: 6290)
    clip(r, 7578, duration: 2195)
    clip(r, 9561, duration: 8210)

    assert {:ok, %{warnings: [warning], pcm: [_, _, last]}} =
             VoiceSource.load_session(s, "kids", [r.id])

    assert warning =~ "212 ms"
    assert last.offset_ms == 8773
    assert last.recorded_offset_ms == 8561
    assert byte_size(last.pcm) == 8210 * 32
  end

  test "allows small timestamp jitter with warning but rejects ambiguous overlap", %{
    scope: s,
    router: r
  } do
    clip(r, 1000)
    clip(r, 1190)

    assert {:ok, %{warnings: [_ | _], pcm: [_, %{offset_ms: 200}]}} =
             VoiceSource.load_session(s, "kids", [r.id])

    clip(r, 1200)
    assert {:error, _} = VoiceSource.load_session(s, "kids", [r.id])
  end
end
