defmodule DodoRouterWeb.GeminiSessionTimelineTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router, path: ~p"/routers/#{router.id}/sessions/voice"}
  end

  test "turns and client text appear in observed order with local millisecond timestamps", ctx do
    first = turn(ctx.router, %{"transcript" => %{"output" => "Earlier reply"}})

    latest =
      turn(ctx.router, %{
        "timeline" => [
          event("input_transcript", 0, %{"text" => "Thanks!"}),
          event("text_forwarded", 20, %{
            "source" => "clientContent",
            "text" => "<metadata>620</metadata>",
            "turn_complete" => false
          }),
          event("first_reply_audio", 260),
          event("text_forwarded", 272, %{"source" => "realtimeInput", "text" => "Next detail"}),
          event("output_transcript", 290, %{"text" => "You're welcome."}),
          event("turn_completed", 400)
        ]
      })

    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert has_element?(view, "h2", "Session conversation")
    assert has_element?(view, "#turn-#{first.id} h3", "Turn 1")
    assert has_element?(view, "#turn-#{latest.id} h3", "Turn 2")

    assert has_element?(
             view,
             "#turn-#{latest.id} a[href='#{~p"/logs/#{latest.id}?#{[return_to: ctx.path]}"}']"
           )

    turn = element(view, "#turn-#{latest.id}") |> render() |> LazyHTML.from_fragment()

    assert turn |> LazyHTML.query("[data-event-type]") |> LazyHTML.attribute("data-event-type") ==
             ~w(input_transcript text_forwarded first_reply_audio text_forwarded output_transcript turn_completed)

    assert has_element?(view, "details summary", "240 ms before first reply audio")
    assert has_element?(view, "details summary", "12 ms after first reply audio")
    assert has_element?(view, "details pre", "<metadata>620</metadata>")
    assert has_element?(view, "details", "turnComplete = false")

    assert has_element?(
             view,
             ~s(time[data-format="time_ms"][datetime="2026-12-09T01:12:29.020Z"]),
             "01:12:29.020 UTC"
           )

    assert has_element?(view, "#turn-#{latest.id}", "Transcript received")
    assert has_element?(view, "#turn-#{latest.id}", "First reply audio received")
    assert has_element?(view, "#turn-#{latest.id}", "Turn completed")
  end

  test "historical and interrupted turns use completion time and setup errors retain their request row",
       ctx do
    historical =
      turn(ctx.router, %{"transcript" => %{"input" => "Question", "output" => "Answer"}})

    interrupted = turn(ctx.router, %{"status" => "interrupted"})

    error =
      LogsFixtures.log_with_session(ctx.router, "voice", %{
        final_provider: "google",
        call_type: "realtime",
        status: "error"
      })

    text = LogsFixtures.log_with_session(ctx.router, "voice")
    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#turn-#{historical.id}", "Question")
    assert has_element?(view, "#turn-#{historical.id}", "Answer")
    refute has_element?(view, "#turn-#{historical.id}", "Transcript received")

    assert has_element?(
             view,
             "#turn-#{historical.id} time[datetime='#{DateTime.to_iso8601(historical.inserted_at)}']"
           )

    assert has_element?(view, "#turn-#{interrupted.id}", "Interrupted")
    assert has_element?(view, "#turn-#{interrupted.id}", "No transcript was captured")
    assert has_element?(view, "a#turn-#{error.id}", "error")
    assert has_element?(view, "a#turn-#{text.id}", "test-model")
  end

  test "later turns can be opened from a paged session and return to their page", ctx do
    for _ <- 1..100, do: turn(ctx.router, %{})
    last = turn(ctx.router, %{"transcript" => %{"output" => "Last answer"}})
    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert has_element?(view, "a[href='#{ctx.path}?page=2']")
    {:ok, next_view, _} = live(ctx.conn, ctx.path <> "?page=2")
    assert has_element?(next_view, "#turn-#{last.id} h3", "Turn 101")

    assert has_element?(
             next_view,
             "#turn-#{last.id} a[href='#{~p"/logs/#{last.id}?#{[return_to: ctx.path <> "?page=2"]}"}']"
           )
  end

  test "a new audio-only turn appears after the reader's existing turn", ctx do
    first = turn(ctx.router, %{"transcript" => %{"input" => "Hello"}})
    {:ok, view, _} = live(ctx.conn, ctx.path)

    next =
      turn(ctx.router, %{
        "timeline" => [event("first_reply_audio", 0), event("turn_completed", 20)]
      })

    assert has_element?(view, "#turn-#{first.id}", "Hello")
    assert has_element?(view, "#turn-#{next.id} h3", "Turn 2")
    assert has_element?(view, "#turn-#{next.id}", "No transcript was captured")
    assert has_element?(view, "#turn-#{next.id}", "First reply audio received")
  end

  defp turn(router, body) do
    LogsFixtures.log_with_session(router, "voice", %{
      final_provider: "google",
      call_type: "realtime",
      response_body: Jason.encode!(Map.put_new(body, "status", "completed"))
    })
  end

  defp event(type, ms, fields \\ %{}) do
    at = DateTime.add(~U[2026-12-09 01:12:29.000Z], ms, :millisecond)
    Map.merge(%{"at" => DateTime.to_iso8601(at), "offset_ms" => ms, "type" => type}, fields)
  end
end
