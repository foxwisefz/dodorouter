defmodule DodoRouterWeb.GeminiSessionTimelineTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router, path: ~p"/routers/#{router.id}/sessions/voice"}
  end

  test "owner-only playback on session and log with no preloading", ctx do
    log = turn(ctx.router, %{"audio_capture" => %{"output" => "saved"}})
    href = "/logs/#{log.id}/audio/output"

    for path <- [ctx.path, "/logs/#{log.id}"] do
      {:ok, view, _} = live(ctx.conn, path)
      assert has_element?(view, "audio[controls][preload=none][src='#{href}']")
      refute has_element?(view, "audio[src$='/input']")
    end

    DodoRouter.Repo.insert_all(DodoRouter.Logs.VoiceClip, [
      %{log_id: log.id, side: "output", wav: "RIFFexample"}
    ])

    conn = get(ctx.conn, href)
    assert response(conn, 200) == "RIFFexample"
    assert get_resp_header(conn, "content-type") == ["audio/wav"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert response(ctx.conn |> put_req_header("range", "bytes=0-3") |> get(href), 206) == "RIFF"
    assert response(ctx.conn |> put_req_header("range", "bytes=-3") |> get(href), 206) == "ple"
    assert response(ctx.conn |> put_req_header("range", "bytes=11-") |> get(href), 416) == ""
    assert response(get(ctx.conn, "/logs/#{log.id}/audio/input"), 404)
    other = DodoRouter.AccountsFixtures.user_fixture()
    assert response(build_conn() |> log_in_user(other) |> get(href), 404)
    assert redirected_to(get(build_conn(), href)) == "/users/log-in"
  end

  test "newest turns appear first and client text stays in observed order with local millisecond timestamps",
       ctx do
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
    assert has_element?(view, "#session-timeline > #turn-#{latest.id}:first-child h3", "Turn 2")

    assert has_element?(
             view,
             "#turn-#{latest.id} a[href='#{~p"/logs/#{latest.id}?#{[return_to: ctx.path <> "#turn-#{latest.id}"]}"}']"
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

  test "tool-only exchanges show the function, arguments, result and cancellation", ctx do
    log =
      turn(
        ctx.router,
        %{
          "timeline" => [
            event("tool_call", 0, %{
              "id" => "weather1",
              "name" => "weather",
              "args" => %{"city" => "Dubai"}
            }),
            event("tool_response", 10, %{
              "id" => "weather1",
              "name" => "weather",
              "response" => %{"degrees" => 28}
            }),
            event("tool_call_cancellation", 15, %{"id" => "weather2"})
          ]
        },
        %{request_body: Jason.encode!(%{setup: %{tools: []}})}
      )

    {:ok, view, _} = live(ctx.conn, ctx.path)
    id = "#turn-#{log.id}"
    assert has_element?(view, "#{id} [data-event-type=tool_call] summary", "weather")
    assert has_element?(view, "#{id} [data-event-type=tool_call] pre", "Dubai")
    assert has_element?(view, "#{id} [data-event-type=tool_response] pre", "degrees")
    assert has_element?(view, "#{id} [data-event-type=tool_call_cancellation]", "weather2")
    assert has_element?(view, "#{id}-system-prompt", "None supplied in setup")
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
    assert has_element?(view, "article#turn-#{error.id}", "Failed")
    assert has_element?(view, "article#turn-#{text.id}", "test-model")
  end

  test "older turns can be opened from a paged session and return to their page", ctx do
    setup = %{request_body: prompt(["Voice instructions"])}
    first = turn(ctx.router, %{}, setup)
    for _ <- 2..100, do: turn(ctx.router, %{}, setup)
    last = turn(ctx.router, %{"transcript" => %{"output" => "Last answer"}}, setup)
    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#session-timeline > #turn-#{last.id}:first-child h3", "Turn 101")
    refute has_element?(view, "#turn-#{first.id}")
    assert has_element?(view, "a[href='#{ctx.path}?page=2']")
    {:ok, next_view, _} = live(ctx.conn, ctx.path <> "?page=2")
    assert has_element?(next_view, "#turn-#{first.id} h3", "Turn 1")
    assert has_element?(next_view, "#turn-#{first.id} details pre", "Voice instructions")

    assert has_element?(
             next_view,
             "#turn-#{first.id} a[href='#{~p"/logs/#{first.id}?#{[return_to: ctx.path <> "?page=2#turn-#{first.id}"]}"}']"
           )
  end

  test "a new audio-only turn appears before the reader's existing turn", ctx do
    first = turn(ctx.router, %{"transcript" => %{"input" => "Hello"}})
    {:ok, view, _} = live(ctx.conn, ctx.path)

    next =
      turn(ctx.router, %{
        "timeline" => [event("first_reply_audio", 0), event("turn_completed", 20)]
      })

    assert has_element?(view, "#turn-#{first.id}", "Hello")
    assert has_element?(view, "#session-timeline > #turn-#{next.id}:first-child h3", "Turn 2")
    assert has_element?(view, "#turn-#{next.id}", "No transcript was captured")
    assert has_element?(view, "#turn-#{next.id}", "First reply audio received")
  end

  test "a first audio marker inside an OpenAI sentence preserves the speaker and event order",
       ctx do
    log =
      turn(
        ctx.router,
        %{
          "timeline" => [
            event("input_transcript", 0, %{"text" => "Teach me."}),
            event("output_transcript", 1096, %{"text" => "I scoop up"}),
            event("first_reply_audio", 1197),
            event("output_transcript", 1200, %{"text" => " soup with a ملعقة. Shoe or spoon?"}),
            event("turn_completed", 1805)
          ]
        },
        %{final_provider: "openai", final_model: "gpt-realtime-2.1"}
      )

    {:ok, view, _} = live(ctx.conn, ctx.path)
    selector = "#turn-#{log.id}"
    turn = view |> element(selector) |> render() |> LazyHTML.from_fragment()
    assert [row] = turn |> LazyHTML.query("[data-speaker=OpenAI]") |> Enum.to_list()

    assert row |> LazyHTML.query(".voice-words") |> Enum.map_join(&LazyHTML.text/1) ==
             "I scoop up soup with a ملعقة. Shoe or spoon?"

    view |> element("#view-events") |> render_click()
    events = view |> element(selector) |> render() |> LazyHTML.from_fragment()

    assert events |> LazyHTML.query("[data-event-type]") |> LazyHTML.attribute("data-event-type") ==
             ~w(input_transcript output_transcript first_reply_audio output_transcript turn_completed)

    assert has_element?(
             view,
             selector <>
               " [data-event-type=first_reply_audio] time[datetime='2026-12-09T01:12:30.197Z']"
           )
  end

  test "consecutive transcript fragments share a speaker row and keep their exact event times",
       ctx do
    log =
      turn(ctx.router, %{
        "timeline" => [
          event("output_transcript", 10, %{"text" => "You're "}),
          event("output_transcript", 20, %{"text" => "welcome."}),
          event("text_forwarded", 25, %{"text" => "Quiet background", "source" => "clientContent"}),
          event("output_transcript", 30, %{"text" => " Anything else?"})
        ]
      })

    {:ok, view, _} = live(ctx.conn, ctx.path)
    turn = view |> element("#turn-#{log.id}") |> render() |> LazyHTML.from_fragment()
    rows = LazyHTML.query(turn, "[data-speaker='Gemini']")

    assert Enum.map(rows, fn row ->
             row |> LazyHTML.query(".voice-words") |> Enum.map_join(&LazyHTML.text/1)
           end) == ["You're welcome.", " Anything else?"]

    assert turn |> LazyHTML.query("time[data-format=time_ms]") |> LazyHTML.attribute("datetime") ==
             ~w(2026-12-09T01:12:29.010Z 2026-12-09T01:12:29.020Z 2026-12-09T01:12:29.025Z 2026-12-09T01:12:29.030Z)
  end

  test "a clipped timeline keeps transcript text whose event times were lost", ctx do
    log =
      turn(
        ctx.router,
        %{
          "timeline" => [
            event("input_transcript", 0, %{"text" => "Thanks"}),
            event("turn_completed", 220)
          ],
          "transcript" => %{"input" => "Thanks again.", "output" => "You're welcome."}
        },
        %{truncation_flags: ["timeline_truncated"]}
      )

    {:ok, view, _} = live(ctx.conn, ctx.path)
    id = "#turn-#{log.id}"
    assert has_element?(view, "#{id} [data-untimed-transcript]", "again.")
    assert has_element?(view, "#{id} [data-untimed-transcript]", "You're welcome.")
    refute has_element?(view, "#{id} [data-untimed-transcript] time")
    assert has_element?(view, "#{id} [data-event-type=input_transcript]", "Thanks")
  end

  test "sessions show each change in captured system instructions before its first turn", ctx do
    texts = ["\nFirst line\n  second line\n", "<em>literal</em>"]
    setup = %{request_body: prompt(texts)}
    first = turn(ctx.router, %{}, setup)
    repeated = turn(ctx.router, %{}, setup)
    {:ok, view, _} = live(ctx.conn, ctx.path)

    assert has_element?(view, "#turn-#{first.id} details:not([open]) summary", "System prompt")
    assert has_element?(view, "#turn-#{first.id} details ~ header h3", "Turn 1")
    refute has_element?(view, "#turn-#{first.id} pre em")

    assert view
           |> element("#turn-#{first.id}")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("details pre")
           |> Enum.map(&LazyHTML.text/1) == texts

    refute has_element?(view, "#turn-#{repeated.id} details")
    same = turn(ctx.router, %{}, setup)
    assert has_element?(view, "#turn-#{same.id}")
    refute has_element?(view, "#turn-#{same.id} details")

    clipped =
      turn(
        ctx.router,
        %{},
        Map.put(setup, :truncation_flags, ["gemini_system_instruction_truncated"])
      )

    assert has_element?(view, "#turn-#{clipped.id} details summary", "Truncated")

    changed = turn(ctx.router, %{}, %{request_body: prompt(["Updated instructions"])})
    assert has_element?(view, "#turn-#{changed.id} details pre", "Updated instructions")
  end

  test "an uncaptured prompt is distinct from setup without instructions", ctx do
    legacy = turn(ctx.router, %{})
    absent = turn(ctx.router, %{}, %{request_body: Jason.encode!(%{"setup" => %{}})})
    {:ok, view, _} = live(ctx.conn, ctx.path)
    assert has_element?(view, "#turn-#{legacy.id}", "System prompt was not recorded")

    assert has_element?(
             view,
             "#turn-#{absent.id}",
             "No system prompt text was supplied in this setup"
           )
  end

  test "individual Gemini turns show their system prompt before the transcript, including Playground",
       ctx do
    log =
      LogsFixtures.log_fixture(ctx.router, %{
        final_provider: "google",
        call_type: "realtime",
        traffic_type: "playground",
        request_body: prompt(["Answer concisely"]),
        response_body: Jason.encode!(%{"transcript" => %{"output" => "Hi"}})
      })

    {:ok, view, _} = live(ctx.conn, ~p"/logs/#{log.id}")
    assert has_element?(view, "#gemini-system-prompt summary", "System prompt")
    assert has_element?(view, "#gemini-system-prompt pre", "Answer concisely")
    assert has_element?(view, "#gemini-system-prompt ~ #voice-transcript", "Hi")

    for attrs <- [%{status: "error"}, %{final_provider: "openai"}] do
      other = turn(ctx.router, %{}, attrs)
      {:ok, other_view, _} = live(ctx.conn, ~p"/logs/#{other.id}")
      refute has_element?(other_view, "#gemini-system-prompt")
    end
  end

  defp prompt(texts) do
    Jason.encode!(%{
      "setup" => %{"systemInstruction" => %{"parts" => Enum.map(texts, &%{"text" => &1})}}
    })
  end

  defp turn(router, body, attrs \\ %{}) do
    LogsFixtures.log_with_session(
      router,
      "voice",
      Map.merge(
        %{
          final_provider: "google",
          call_type: "realtime",
          response_body: Jason.encode!(Map.put_new(body, "status", "completed"))
        },
        attrs
      )
    )
  end

  defp event(type, ms, fields \\ %{}) do
    at = DateTime.add(~U[2026-12-09 01:12:29.000Z], ms, :millisecond)
    Map.merge(%{"at" => DateTime.to_iso8601(at), "offset_ms" => ms, "type" => type}, fields)
  end
end
