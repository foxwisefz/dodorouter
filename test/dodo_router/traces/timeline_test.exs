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
