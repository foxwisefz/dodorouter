defmodule DodoRouterWeb.TraceEventsControllerTest do
  use DodoRouterWeb.ConnCase, async: true
  alias DodoRouter.{AccountsFixtures, Repo, RoutersFixtures, Traces.Event}

  setup do
    user = AccountsFixtures.user_fixture()
    {router, key} = RoutersFixtures.router_fixture(user)
    %{user: user, router: router, key: key, path: "/r/#{router.slug}/v1/events"}
  end

  defp send_json(ctx, body, status \\ 200) do
    ctx.conn
    |> put_req_header("authorization", "Bearer #{ctx.key}")
    |> put_req_header("content-type", "application/json")
    |> post(ctx.path, Jason.encode!(body))
    |> json_response(status)
  end

  test "application timestamps, causes and playback evidence survive retries and late delivery",
       ctx do
    Phoenix.PubSub.subscribe(DodoRouter.PubSub, "router:#{ctx.router.id}:traces")

    stopped = %{
      name: "playback.interrupted",
      occurred_at: "2026-12-12T11:00:03.002137+04:00",
      event_id: "stopped",
      span_id: "narrator",
      parent_span_id: "story",
      request_id: "writer-turn",
      cause_id: "speech",
      attributes: %{audio_id: "chapter", position_ms: 1451, duration_ms: 2000}
    }

    speech = %{name: "speech.detected", event_id: "speech", occurred_at: "2026-12-12T07:00:03Z"}
    body = %{session_id: "bedtime", events: [stopped, speech]}

    assert %{"accepted" => 2, "duplicates" => 0, "event_ids" => ["stopped", "speech"]} =
             send_json(ctx, body)

    assert_receive {:trace_events, "bedtime"}
    assert %{"accepted" => 0, "duplicates" => 2} = send_json(ctx, body)
    assert Repo.aggregate(Event, :count) == 2
    event = Repo.get_by!(Event, event_id: "stopped")
    assert event.router_id == ctx.router.id
    assert event.session_id == "bedtime"
    assert event.occurred_at == ~U[2026-12-12 07:00:03.002137Z]
    assert event.name == "playback.interrupted"
    assert event.attributes["position_ms"] == 1451
    assert event.span_id == "narrator"
    assert event.parent_span_id == "story"
    assert event.request_id == "writer-turn"
    assert event.cause_id == "speech"
    assert Repo.aggregate(DodoRouter.Logs.RequestLog, :count) == 0
  end

  test "single events also accept the router's configured session header", ctx do
    {router, key} = RoutersFixtures.router_fixture(ctx.user, %{session_header: "x-walkbot"})

    ctx = %{
      ctx
      | conn: put_req_header(ctx.conn, "x-walkbot", "kid-42"),
        key: key,
        path: "/r/#{router.slug}/v1/events"
    }

    assert %{"event_ids" => [id]} =
             send_json(ctx, %{name: "story.ready", attributes: %{words: 100}})

    assert Repo.get_by!(Event, event_id: id).session_id == "kid-42"
  end

  test "rejects bad input atomically", ctx do
    for event <- [
          nil,
          %{},
          %{name: "  "},
          %{name: "a", span_id: [123]},
          %{name: "b", occurred_at: "yesterday"},
          %{name: "c", attributes: ["x"]},
          %{name: "d", attributes: %{text: String.duplicate("x", 16_385)}},
          %{name: "e", attributes: %{text: <<0>>}}
        ] do
      assert send_json(ctx, %{session_id: "same", events: [%{name: "speech"}, event]}, 400)[
               "error"
             ]
    end

    assert send_json(ctx, %{name: "speech"}, 400)["error"]
    assert send_json(ctx, %{events: []}, 400)["error"]

    assert send_json(ctx, %{events: List.duplicate(%{name: "x", session_id: "s"}, 101)}, 400)[
             "error"
           ]

    assert Repo.aggregate(Event, :count) == 0
  end

  test "rejects non-JSON bodies and oversized batches before writing", ctx do
    assert ctx.conn
           |> put_req_header("authorization", "Bearer #{ctx.key}")
           |> put_req_header("content-type", "application/json-invalid")
           |> post(ctx.path, "{}")
           |> json_response(415)

    assert send_json(
             ctx,
             %{
               name: "payload",
               session_id: "same",
               attributes: %{test: String.duplicate("x", 1_048_576)}
             },
             413
           )["error"]

    assert Repo.aggregate(Event, :count) == 0
  end

  test "router key and subscription are required", ctx do
    {_, wrong} = RoutersFixtures.router_fixture(ctx.user)
    assert send_json(%{ctx | key: wrong}, %{}, 401)["error"]
    AccountsFixtures.set_subscription_status(ctx.user, "canceled")
    assert send_json(ctx, %{}, 402)["error"]
  end

  test "OTLP/HTTP JSON spans include timed child events and preserve links", ctx do
    ctx = %{ctx | path: "/r/#{ctx.router.slug}/v1/traces"}

    span = %{
      name: "synthesize",
      traceId: "11111111111111111111111111111111",
      spanId: "aaaaaaaaaaaaaaaa",
      parentSpanId: "bbbbbbbbbbbbbbbb",
      startTimeUnixNano: "1700000000000000000",
      endTimeUnixNano: "1700000000250000000",
      attributes: [%{key: "session.id", value: %{stringValue: "shared"}}],
      events: [
        %{
          name: "playback.progress",
          timeUnixNano: "1700000000100000000",
          attributes: [%{key: "position_ms", value: %{intValue: "100"}}]
        }
      ]
    }

    body = %{resourceSpans: [%{scopeSpans: [%{spans: [span]}]}]}
    assert send_json(ctx, body) == %{}
    assert send_json(ctx, body) == %{}
    assert Repo.aggregate(Event, :count) == 2
    saved = Repo.get_by!(Event, name: "synthesize")
    assert saved.session_id == "shared"
    assert saved.span_id == span.spanId
    assert saved.parent_span_id == span.parentSpanId
    assert saved.attributes["duration_ms"] == 250
    progress = Repo.get_by!(Event, name: "playback.progress")
    assert progress.attributes["position_ms"] == 100
    assert DateTime.diff(progress.occurred_at, saved.occurred_at, :millisecond) == 100
    assert send_json(ctx, %{resourceSpans: [nil]}, 400)["message"]
  end
end
