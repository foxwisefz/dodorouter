defmodule DodoRouter.Traces.TimelineTest do
  use DodoRouter.DataCase, async: true
  alias DodoRouter.{Accounts.Scope, AccountsFixtures, LogsFixtures, RoutersFixtures, Repo}
  alias DodoRouter.Traces.{Events, Timeline}
  alias DodoRouter.Agents.Principal
  alias DodoRouter.MCP.Tools

  setup do
    user = AccountsFixtures.user_fixture()
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture()

    for router <- [b, other] do
      {:ok, _} =
        Events.ingest(
          router,
          [
            %{
              "name" => "story.started",
              "event_id" => "origin",
              "occurred_at" => "2026-11-01T01:00:00Z",
              "span_id" => "story",
              "attributes" => %{"words" => "private text"}
            },
            %{
              "name" => "playback.started",
              "event_id" => "play",
              "occurred_at" => "2026-11-01T01:00:02Z"
            },
            %{
              "name" => "playback.interrupted",
              "cause_id" => "play",
              "occurred_at" => "2026-11-01T01:00:03Z",
              "attributes" => %{"position_ms" => 800}
            }
          ],
          "kids"
        )
    end

    log =
      LogsFixtures.log_with_session(a, "kids", %{
        request_headers:
          Jason.encode!([["x-dodo-parent-span-id", "story"], ["x-dodo-span-id", "author"]]),
        latency_ms: 1000
      })

    Repo.update!(Ecto.Changeset.change(log, inserted_at: ~U[2026-11-01 01:00:01.500000Z]))
    %{a: a, b: b, user: user, scope: Scope.for_user(user), log: log}
  end

  test "MCP keeps known audio when the backend has no price and separates other requests", ctx do
    LogsFixtures.log_with_session(ctx.a, "partial", %{
      call_type: "realtime",
      final_provider: "openai",
      final_model: "gpt-live-1.2",
      response_body:
        Jason.encode!(%{
          usage: %{
            seconds: 60,
            backend: "missing-rate",
            backend_tokens: %{input_tokens: 30, output_tokens: 5},
            finalized: true
          }
        })
    })

    LogsFixtures.log_with_session(ctx.b, "partial", %{estimated_cost_usd: Decimal.new("0.01")})
    p = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)

    assert {:ok, %{summary: summary}, _} =
             Tools.call(p, "get_session_timeline", %{"session_id" => "partial"})

    assert summary.cost_usd == 0.06
    assert summary.unpriced_requests == 1
    assert %{audio_usd: 0.05, delegation_usd: nil, provisional: false} = summary.gpt_live
  end

  test "stored totals survive catalog removal and a second connection cannot finalize the first",
       ctx do
    for {id, final, amount, tokens} <- [
          {"first", false, "0.07", %{"input_tokens" => 300, "output_tokens" => 40}},
          {"second", true, "0.05", %{}}
        ] do
      LogsFixtures.log_with_session(ctx.a, "parallel", %{
        call_type: "realtime",
        final_provider: "openai",
        final_model: "gpt-live-1.2",
        estimated_cost_usd: Decimal.new(amount),
        response_body:
          Jason.encode!(%{
            usage: %{
              connection_id: id,
              seconds: 60,
              backend: "retired",
              backend_tokens: tokens,
              finalized: final
            }
          })
      })
    end

    assert {:ok, %{summary: summary}} = Timeline.fetch(ctx.scope, "parallel")
    assert summary.cost_usd == 0.12
    assert summary.unpriced_requests == 0
    assert %{audio_usd: 0.10, delegation_usd: 0.02, provisional: true} = summary.gpt_live
  end

  test "shared conversation clock and causality exclude other owners", ctx do
    assert {:ok, t} = Timeline.fetch(ctx.scope, "kids")
    assert t.duration_ms == 3000
    assert t.summary.first_playback_ms == 2000
    assert t.summary.interruptions == 1
    assert [start, request, play, stop] = t.events
    assert request.parent_span_id == start.span_id
    assert request.offset_ms == 500
    assert request.log_id == ctx.log.id
    assert stop.cause_id == play.event_id
    assert stop.attributes["position_ms"] == 800
    assert length(t.routers) == 2
  end

  test "MCP cannot expand a grant through the shared ID and withholds event payloads", ctx do
    p = Principal.from_oauth(%{scope: ["logs:read", "router:" <> ctx.a.id]}, ctx.user)

    assert {:ok, %{events: [request]}, _} =
             Tools.call(p, "get_session_timeline", %{"session_id" => "kids"})

    assert request.log_id == ctx.log.id
    p = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)
    assert {:ok, %{conversations: [row]}, _} = Tools.call(p, "list_conversations", %{})
    assert row.requests == 1 and row.application_events == 3

    assert {:ok, %{events: [related]}, _} =
             Tools.call(p, "get_related_requests", %{"session_id" => "kids", "span_id" => "story"})

    assert related.log_id == ctx.log.id

    assert {:ok, t, _} =
             Tools.call(p, "get_application_events", %{"session_id" => "kids", "limit" => 2})

    assert length(t.events) == 2
    assert t.next_offset == 2
    refute Jason.encode!(t) =~ "private text"

    assert {:ok, %{events: [last]}, _} =
             Tools.call(p, "get_interruption_history", %{"session_id" => "kids"})

    assert last.name == "playback.interrupted"
  end

  test "MCP keeps recorded export, summaries and paid forks independent", ctx do
    Events.ingest(ctx.b, [%{"name" => "audio.delivered"}], "second")
    read = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)
    args = %{"session_id" => "kids"}
    assert {:denied, _} = Tools.call(read, "fork_session", args)
    assert {:denied, _} = Tools.call(read, "replay_session", args)

    assert {:ok, %{sessions: [a, b]}, _} =
             Tools.call(read, "compare_sessions", Map.put(args, "other_session_id", "second"))

    assert a.summary.first_playback_ms == 2000
    assert b.summary.first_playback_ms == nil
    refute Map.has_key?(a, :events)
    full = Principal.from_oauth(%{scope: ["logs:read", "logs:read_bodies"]}, ctx.user)
    assert {:ok, trace, %{returned_bodies: true}} = Tools.call(full, "replay_session", args)
    assert hd(trace.events).attributes["words"] == "private text"
    assert trace.next_offset == nil
    assert {:denied, _} = Tools.call(full, "fork_session", args)
  end

  test "voice replay offsets survive dashboard and MCP projection, including bare interruptions",
       ctx do
    timeline = [
      %{type: "microphone", offset_ms: 0, duration_ms: 6290, log_id: "original"},
      %{type: "speech_started", offset_ms: 3453},
      %{type: "first_reply_audio", offset_ms: 6747},
      %{type: "tool_call", offset_ms: 8301},
      %{type: "interrupted", offset_ms: 19122},
      %{type: "interrupted", offset_ms: 41746},
      %{type: "tool_cancelled", offset_ms: 41748},
      %{type: "turn_completed", offset_ms: 164_905}
    ]

    LogsFixtures.log_with_session(ctx.a, "voice-replay-test", %{
      call_type: "realtime",
      latency_ms: 180_079,
      response_body: Jason.encode!(%{timeline: timeline})
    })

    assert {:ok, t} = Timeline.fetch(ctx.scope, "voice-replay-test")
    assert t.duration_ms == 180_079
    assert [request, mic, speech | _] = t.events
    assert request.name == "request"
    assert Enum.map(tl(t.events), & &1.offset_ms) == Enum.map(timeline, & &1.offset_ms)
    assert mic.duration_ms == 6290 and mic.track == "microphone" and speech.track == "microphone"
    assert t.summary.interruptions == 2
    p = Principal.from_oauth(%{scope: ["logs:read"]}, ctx.user)
    args = %{"session_id" => "voice-replay-test"}
    assert {:ok, page, _} = Tools.call(p, "get_session_timeline", args)
    assert Enum.map(page.events, & &1.offset_ms) == Enum.map(t.events, & &1.offset_ms)
    refute Jason.encode!(page) =~ "original"
    assert {:ok, history, _} = Tools.call(p, "get_interruption_history", args)
    assert Enum.map(history.events, & &1.offset_ms) == [19122, 41746]
  end

  test "relative offsets use each request start and preserve absolute timestamps", ctx do
    log =
      LogsFixtures.log_with_session(ctx.a, "kids", %{
        call_type: "realtime",
        latency_ms: 1000,
        response_body:
          Jason.encode!(%{
            timeline: [
              %{type: "absolute", at: "2026-11-01T01:00:02.100Z", offset_ms: 875},
              %{type: "relative", at: "invalid", offset_ms: 250},
              %{type: "negative", offset_ms: -10000},
              %{type: "invalid", offset_ms: "25"},
              %{type: "outside", offset_ms: 12000}
            ]
          })
      })

    Repo.update!(Ecto.Changeset.change(log, inserted_at: ~U[2026-11-01 01:00:03.000000Z]))
    {:ok, t} = Timeline.fetch(ctx.scope, "kids")

    assert for(e <- t.events, e.log_id == log.id, do: e.offset_ms) == [
             2000,
             2100,
             2250,
             3000,
             3000,
             3000
           ]
  end

  test "simulated playback stays distinct from reported device playback", ctx do
    LogsFixtures.log_with_session(ctx.a, "simulation", %{
      call_type: "realtime",
      latency_ms: 1000,
      response_body:
        Jason.encode!(%{
          timeline: [
            %{type: "playback.started", offset_ms: 100, evidence: "simulated"},
            %{type: "listener_decision", offset_ms: 400, evidence: "simulated"}
          ]
        })
    })

    {:ok, t} = Timeline.fetch(ctx.scope, "simulation", bodies: false)

    assert [
             _,
             %{track: "playback", status: "simulated"},
             %{track: "application", status: "simulated"}
           ] = t.events

    assert t.summary.first_playback_ms == nil
  end

  test "new clips align to first observed sample without embedding bytes", ctx do
    log =
      LogsFixtures.log_with_session(ctx.a, "clip", %{
        call_type: "realtime",
        final_provider: "google",
        response_body:
          Jason.encode!(%{timeline: [%{type: "turn_completed", at: "2026-11-01T01:00:02Z"}]})
      })

    at = DateTime.to_unix(~U[2026-11-01 01:00:01Z], :millisecond)
    Repo.update!(Ecto.Changeset.change(log, inserted_at: ~U[2026-11-01 01:00:02.000000Z]))

    Repo.insert_all(DodoRouter.Logs.VoiceClip, [
      %{log_id: log.id, side: "input", started_at_ms: at, duration_ms: 850, wav: "private-audio"}
    ])

    assert {:ok, t} = Timeline.fetch(ctx.scope, "clip")
    clip = Enum.find(t.events, &(&1.name == "audio.input"))
    assert clip.offset_ms == 0
    assert clip.duration_ms == 850
    assert clip.audio_url == "/logs/#{log.id}/audio/input"
    refute Jason.encode!(t) =~ "private-audio"
  end
end
