defmodule DodoRouterWeb.SessionLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias DodoRouter.RoutersFixtures
  alias DodoRouter.LogsFixtures

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, api_key} = RoutersFixtures.router_fixture(user)
    %{router: router, api_key: api_key}
  end

  describe "Index" do
    test "a Gemini session can be opened while its first turn is running", %{
      conn: conn,
      router: router
    } do
      path = ~p"/routers/#{router.id}/sessions"
      {:ok, view, _} = live(conn, path)
      id = Ecto.UUID.generate()

      pending = %{
        request_id: id,
        router_id: router.id,
        session_id: "live-voice",
        call_type: "realtime",
        final_provider: "google",
        inserted_at: DateTime.utc_now()
      }

      DodoRouter.Activity.request_started(router.id, id, pending)
      send(view.pid, {:log_pending, pending})
      assert has_element?(view, "a[href='#{path}/live-voice']", "In flight")
      {:ok, reopened, _} = live(conn, path)
      assert has_element?(reopened, "a[href='#{path}/live-voice']", "In flight")
      DodoRouter.Activity.request_completed(router.id, id)
      LogsFixtures.log_with_session(router, "live-voice", %{request_id: id})
      assert has_element?(view, "a[href='#{path}/live-voice']", "1 request")
      refute has_element?(view, "a[href='#{path}/live-voice']", "In flight")
    end

    test "voice rows show a human topic, model, saved audio and errors without exposing setup", %{
      conn: conn,
      router: router
    } do
      attrs = %{
        call_type: "realtime",
        final_provider: "google",
        final_model: "gemini-live",
        request_body: Jason.encode!(%{setup: %{systemInstruction: "private system text"}})
      }

      LogsFixtures.log_with_session(router, "abc", Map.put(attrs, :status, "error"))

      log =
        LogsFixtures.log_with_session(
          router,
          "abc",
          Map.put(
            attrs,
            :response_body,
            Jason.encode!(%{
              transcript: %{input: "Can we walk to the museum?", output: "Certainly"}
            })
          )
        )

      DodoRouter.Repo.insert_all(DodoRouter.Logs.VoiceClip, [
        %{log_id: log.id, side: "input", wav: "secret audio bytes"}
      ])

      {:ok, view, html} = live(conn, ~p"/routers/#{router.id}/sessions")
      row = "a[href$='/sessions/abc']"
      assert has_element?(view, row <> " [data-session-title]", "Can we walk to the museum?")

      for detail <- ["gemini-live", "Audio", "1 error", "2 requests", "abc"] do
        assert has_element?(view, row, detail)
      end

      refute html =~ "private system text"
      refute html =~ "secret audio bytes"
      html = view |> element("#session-previews") |> render_click()
      refute html =~ "Can we walk"
      assert has_element?(view, row, "gemini-live")
      assert has_element?(view, "#session-previews", "Show previews")
    end

    test "named sessions take priority and reply-only turns identify the speaker", %{
      conn: conn,
      router: router
    } do
      LogsFixtures.log_with_session(router, "named", %{
        session_name: "Billing support",
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "I need a receipt"}]})
      })

      LogsFixtures.log_with_session(router, "spoken", %{
        call_type: "realtime",
        final_provider: "google",
        response_body: Jason.encode!(%{transcript: %{output: "Turn left on Fifth"}})
      })

      LogsFixtures.log_with_session(router, "text", %{
        request_body:
          Jason.encode!(%{
            messages: [
              %{role: "system", content: "private"},
              %{role: "user", content: "Summarize the report"}
            ]
          })
      })

      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert has_element?(
               view,
               "a[href$='/sessions/named'] [data-session-title]",
               "Billing support"
             )

      assert has_element?(
               view,
               "a[href$='/sessions/spoken'] [data-session-title]",
               "Gemini · Turn left on Fifth"
             )

      assert has_element?(
               view,
               "a[href$='/sessions/text'] [data-session-title]",
               "Summarize the report"
             )
    end

    test "existing voice rows track in-flight turns and identify callers without a transcript", %{
      conn: conn,
      router: router
    } do
      LogsFixtures.log_with_session(router, "muted", %{
        call_type: "realtime",
        final_provider: "google",
        end_user_id: "customer-88"
      })

      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions")
      row = "a[href$='/sessions/muted']"
      id = Ecto.UUID.generate()

      send(
        view.pid,
        {:log_pending,
         %{
           router_id: router.id,
           session_id: "muted",
           request_id: id,
           call_type: "realtime",
           final_provider: "google"
         }}
      )

      assert has_element?(view, row, "In flight")
      send(view.pid, {:log_pending_removed, %{request_id: id}})
      refute has_element?(view, row, "In flight")
      assert has_element?(view, row, "customer-88")
    end

    test "session and user IDs stay recognizable with long metadata and hidden previews", %{
      conn: conn,
      router: router
    } do
      id = "ab518525-c58f-4414-b2fb-48e8c5951760"

      LogsFixtures.log_with_session(router, id, %{
        session_name: "Bedtime",
        end_user_id: "customer-88",
        final_model: String.duplicate("long", 32)
      })

      LogsFixtures.log_with_session(router, "AzVrM9010gMi")
      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions")

      for _ <- 1..2 do
        assert has_element?(
                 view,
                 "#session-rows [data-session-id][title='#{id}']",
                 "ab5185…951760"
               )

        assert has_element?(view, "#session-rows [data-session-id]", "AzVrM9010gMi")
        assert has_element?(view, "a[href$='/sessions/#{id}'] [data-user-id]", "customer-88")
        view |> element("#session-previews") |> render_click()
      end
    end

    test "shows sessions list", %{conn: conn, router: router} do
      session_id = "session-#{System.unique_integer([:positive])}"
      LogsFixtures.log_with_session(router, session_id)
      LogsFixtures.log_with_session(router, session_id)

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "Route conversations"
      assert html =~ session_id
    end

    test "shows empty state when no sessions", %{conn: conn, router: router} do
      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "No sessions yet"
      assert html =~ "X-Session-Id"
    end

    test "pluralizes counts correctly with a single session and request", %{
      conn: conn,
      router: router
    } do
      LogsFixtures.log_with_session(router, "solo-session")

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "1 session"
      refute html =~ "1 sessions"
      assert html =~ "1 request"
      refute html =~ "1 requests"
    end

    test "shows request count per session", %{conn: conn, router: router} do
      session_id = "test-session"
      LogsFixtures.log_with_session(router, session_id)
      LogsFixtures.log_with_session(router, session_id)
      LogsFixtures.log_with_session(router, session_id)

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "3 requests"
    end

    test "shows spend per session", %{conn: conn, router: router} do
      LogsFixtures.log_with_session(router, "paid-session", %{
        estimated_cost_usd: Decimal.new("2.50"),
        list_cost_usd: Decimal.new("2.50")
      })

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "$2.50"
    end

    test "shows would-be cost for plan-covered sessions", %{conn: conn, router: router} do
      LogsFixtures.log_with_session(router, "plan-session", %{
        estimated_cost_usd: Decimal.new("0"),
        list_cost_usd: Decimal.new("12.00")
      })

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "~$12.00"
      assert html =~ "at API rates"
    end

    test "raises when router doesn't belong to user", %{conn: conn} do
      {other_router, _} = RoutersFixtures.router_fixture()

      assert_raise Ecto.NoResultsError, fn ->
        live(conn, ~p"/routers/#{other_router.id}/sessions")
      end
    end

    test "page 1 shows a working Next link and no Prev link when more pages exist", %{
      conn: conn,
      router: router
    } do
      for i <- 1..21 do
        LogsFixtures.log_with_session(router, "session-#{i}")
      end

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions")

      refute has_element?(live, "#sessions-prev-page")
      assert has_element?(live, "#sessions-next-page")
    end

    test "page 2 shows a Prev link", %{conn: conn, router: router} do
      for i <- 1..21 do
        LogsFixtures.log_with_session(router, "session-#{i}")
      end

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions?page=2")

      assert has_element?(live, "#sessions-prev-page")
    end

    test "receiving a log_created event on page 2 keeps the user on page 2", %{
      conn: conn,
      router: router
    } do
      for i <- 1..21 do
        LogsFixtures.log_with_session(router, "session-#{i}")
      end

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions?page=2")

      assert live |> element("span", "Page 2") |> has_element?()

      send(live.pid, {:log_created, %{}})

      html = render(live)
      assert html =~ "Page 2"
      # Page 2 should still show only per_page (20) worth of sessions, not
      # every session in the router.
      session_rows = Regex.scan(~r/session-\d+/, html) |> List.flatten() |> Enum.uniq()
      assert length(session_rows) <= 20
    end

    test "header shows total session count, not just the current page size", %{
      conn: conn,
      router: router
    } do
      for i <- 1..21 do
        LogsFixtures.log_with_session(router, "session-#{i}")
      end

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "21 sessions"
    end
  end

  describe "Show" do
    test "shows session details", %{conn: conn, router: router} do
      session_id = "session-#{System.unique_integer([:positive])}"
      LogsFixtures.log_with_session(router, session_id)

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert html =~ session_id
    end

    test "new text exchanges appear at the top", %{conn: conn, router: router} do
      LogsFixtures.log_with_session(router, "chat")
      latest = LogsFixtures.log_with_session(router, "chat")
      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/chat")
      assert has_element?(view, "#session-timeline > article#turn-#{latest.id}:first-child")

      incoming = LogsFixtures.log_with_session(router, "chat")
      assert has_element?(view, "#session-timeline > article#turn-#{incoming.id}:first-child")
    end

    test "the activity chart links to exchanges and both reading orders keep response previews",
         %{conn: conn, router: router} do
      first =
        LogsFixtures.log_with_session(router, "reading", %{
          response_body:
            Jason.encode!(%{choices: [%{message: %{role: "assistant", content: "Hello there"}}]})
        })

      last = LogsFixtures.log_with_session(router, "reading")
      {:ok, v, _} = live(conn, ~p"/routers/#{router.id}/sessions/reading")
      assert has_element?(v, "#session-activity a[href='#turn-#{first.id}']")
      assert has_element?(v, "#turn-#{first.id} details", "Hello there")
      v |> element("#order-oldest") |> render_click()
      assert has_element?(v, "#session-timeline > #turn-#{first.id}:first-child")
      assert has_element?(v, "#turn-#{last.id} a[href*='oldest']")
      v |> element("#order-newest") |> render_click()
      assert has_element?(v, "#session-timeline > #turn-#{last.id}:first-child")
    end

    test "while reading, a new exchange waits for explicit reveal", %{conn: conn, router: router} do
      LogsFixtures.log_with_session(router, "active")
      {:ok, v, _} = live(conn, ~p"/routers/#{router.id}/sessions/active")
      render_hook(v, "reading", %{"paused" => true})
      incoming = LogsFixtures.log_with_session(router, "active")
      assert has_element?(v, "#show-latest", "1 new exchange")
      refute has_element?(v, "#turn-#{incoming.id}")
      v |> element("#show-latest") |> render_click()
      assert has_element?(v, "#session-timeline > #turn-#{incoming.id}:first-child")
      refute has_element?(v, "#show-latest")
    end

    test "oldest first notifies when the next exchange goes to a new page", %{
      conn: conn,
      router: router
    } do
      for _ <- 1..100, do: LogsFixtures.log_with_session(router, "full")
      {:ok, v, _} = live(conn, ~p"/routers/#{router.id}/sessions/full?order=oldest")
      incoming = LogsFixtures.log_with_session(router, "full")
      assert has_element?(v, "#show-latest", "1 new exchange")
      v |> element("#show-latest") |> render_click()
      assert has_element?(v, "#session-timeline > #turn-#{incoming.id}:first-child")
    end

    test "shows session name from logs", %{conn: conn, router: router} do
      session_id = "test-session"
      session_name = "My Test Session"
      LogsFixtures.log_with_session(router, session_id, %{session_name: session_name})

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert html =~ session_name
    end

    test "shows total spend and per-request cost", %{conn: conn, router: router} do
      session_id = "cost-session"

      LogsFixtures.log_with_session(router, session_id, %{
        estimated_cost_usd: Decimal.new("1.00"),
        list_cost_usd: Decimal.new("1.00")
      })

      LogsFixtures.log_with_session(router, session_id, %{
        estimated_cost_usd: Decimal.new("1.50"),
        list_cost_usd: Decimal.new("1.50")
      })

      {:ok, live, html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert html =~ "Cost"
      # Session total
      assert has_element?(live, "#session-cost", "$2.50")
      # Per-request cost on the timeline
      assert html =~ "$1.50"
    end

    test "shows would-be cost when traffic is plan-covered", %{conn: conn, router: router} do
      session_id = "plan-cost-session"

      LogsFixtures.log_with_session(router, session_id, %{
        estimated_cost_usd: Decimal.new("0"),
        list_cost_usd: Decimal.new("12.00")
      })

      {:ok, live, html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert has_element?(live, "#session-cost", "$0")
      assert html =~ "~$12.00"
      assert html =~ "at API rates"
    end

    test "session percentiles use the full population and interpolate like the dashboard", %{
      conn: conn,
      router: router
    } do
      for i <- 1..102 do
        LogsFixtures.log_with_session(router, "long", %{latency_ms: i * 4})
      end

      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/long")
      assert has_element?(view, "#session-latency", "388ms")
      assert has_element?(view, "#session-latency", "p50 206ms")
    end

    test "latency stat shows p95 with p50 subtext, not a bare mean", %{conn: conn, router: router} do
      session_id = "latency-session"

      for _ <- 1..20 do
        LogsFixtures.log_with_session(router, session_id, %{latency_ms: 100})
      end

      LogsFixtures.log_with_session(router, session_id, %{latency_ms: 10_000})

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert html =~ "p95 Latency"
      refute html =~ "Avg Latency"
    end

    test "sessions with no request latency show unavailable", %{conn: conn, router: router} do
      LogsFixtures.log_with_session(router, "no-latency", %{latency_ms: nil})
      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/no-latency")
      assert has_element?(view, "#session-latency", "Unavailable")
      refute has_element?(view, "#session-latency", "0ms")
    end

    test "KPI row renders via the shared stat_tile component", %{conn: conn, router: router} do
      session_id = "stat-tile-session"
      LogsFixtures.log_with_session(router, session_id)

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      assert has_element?(live, "#session-requests")
      assert has_element?(live, "#session-cost")
      assert has_element?(live, "#session-tokens")
      assert has_element?(live, "#session-latency")
      assert has_element?(live, "#session-success")
      refute has_element?(live, ".stat")
    end

    test "allows editing session name", %{conn: conn, router: router} do
      session_id = "test-session"
      LogsFixtures.log_with_session(router, session_id)

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions/#{session_id}")

      # Click edit button (has icon, no text)
      assert live |> element("button[phx-click='edit_name']") |> render_click()

      # Fill in new name
      new_name = "Updated Session Name"

      assert live
             |> form("form", %{"session_name" => new_name})
             |> render_submit()

      # Verify the name was updated
      assert render(live) =~ new_name

      # Verify in database
      logs = DodoRouter.Logs.list_logs_by_session(router, session_id)
      assert Enum.all?(logs, &(&1.session_name == new_name))
    end

    test "existing GPT realtime turns show the conversation, including bridged timeline fragments",
         %{conn: conn, router: router} do
      logs =
        for index <- 1..6 do
          timeline =
            if index == 1,
              do: [],
              else: [
                %{type: "input_transcript", text: "Question #{index}", offset_ms: 0},
                %{type: "output_transcript", text: "Answer #{index}", offset_ms: 10}
              ]

          LogsFixtures.log_with_session(router, "gpt-reader", %{
            final_provider: "openai",
            final_model: "gpt-realtime-2.1",
            call_type: "realtime",
            request_body:
              Jason.encode!(%{setup: %{systemInstruction: %{parts: [%{text: "Be brief"}]}}}),
            response_body:
              Jason.encode!(%{
                timeline: timeline,
                transcript: %{input: "Question #{index}", output: "Answer #{index}"}
              })
          })
        end

      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/gpt-reader")
      assert has_element?(view, "#voice-session[data-view=conversation]")
      assert has_element?(view, ".voice-turn-count", "6 turns")

      for {log, i} <- Enum.with_index(logs, 1) do
        assert has_element?(view, "#turn-#{log.id} [data-speaker=You]", "Question #{i}")
        assert has_element?(view, "#turn-#{log.id} [data-speaker=OpenAI]", "Answer #{i}")
      end

      refute has_element?(view, "[data-speaker=Gemini]")
    end

    test "voice sessions open in reading mode and preserve the selected view when inspecting a log",
         %{
           conn: conn,
           router: router
         } do
      log =
        LogsFixtures.log_with_session(router, "voice-reader", %{
          call_type: "realtime",
          final_provider: "google",
          latency_ms: nil,
          response_body: Jason.encode!(%{transcript: %{output: "Hello"}})
        })

      path = ~p"/routers/#{router.id}/sessions/voice-reader"
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               "#voice-session[data-view=conversation] h1",
               "Gemini Live session"
             )

      assert has_element?(view, "a[aria-current=page]", "Conversation")
      assert has_element?(view, "#session-details")
      refute has_element?(view, "#session-latency", "0ms")
      view |> element("#view-events") |> render_click()
      assert_patch(view, path <> "?view=events")

      assert has_element?(
               view,
               "#voice-session[data-view=events] #view-events[aria-current=page]"
             )

      assert has_element?(
               view,
               "#turn-#{log.id} a[href='#{~p"/logs/#{log.id}?#{[return_to: path <> "?view=events#turn-#{log.id}"]}"}']"
             )

      {:ok, direct, _} = live(conn, path <> "?view=events")
      assert has_element?(direct, "#voice-session[data-view=events]")
    end
  end

  describe "cache regression" do
    # Reads pinned at 38k while the conversation grows — the AGENTS.md
    # breakpoint signature.
    defp regressed_session(router, session_id) do
      turn(router, session_id, 20_000, 400, ["hello"])
      turn(router, session_id, 38_000, 400, ["hello", "and now the long part"])

      for {prompt, turns} <- [
            {9_000, ["hello", "and now the LONG part"]},
            {12_000, ["hello", "and now the LONG part", "more"]},
            {15_000, ["hello", "and now the LONG part", "more", "still more"]},
            {18_000, ["hello", "and now the LONG part", "more", "still more", "yet more"]}
          ] do
        turn(router, session_id, 38_000, prompt, turns)
      end
    end

    defp healthy_session(router, session_id) do
      for {read, n} <- Enum.with_index([10_000, 12_000, 14_000, 16_000]) do
        turn(router, session_id, read, 300, Enum.map(0..n, &"turn #{&1}"))
      end
    end

    defp turn(router, session_id, read, prompt, contents) do
      body =
        Jason.encode!(%{
          "messages" => Enum.map(contents, &%{"role" => "user", "content" => &1})
        })

      LogsFixtures.log_with_session(router, session_id, %{
        prompt_tokens: prompt,
        cache_read_tokens: read,
        final_provider: "anthropic",
        final_model: "claude-opus-5",
        request_body: body
      })
    end

    test "a regressed session is marked in the list", %{conn: conn, router: router} do
      regressed_session(router, "broken-session")

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      assert html =~ "Cache stopped hitting"
    end

    test "a healthy session is not marked", %{conn: conn, router: router} do
      healthy_session(router, "fine-session")

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions")

      refute html =~ "Cache stopped hitting"
    end

    test "the session view explains what happened and where", %{conn: conn, router: router} do
      regressed_session(router, "broken-session")

      {:ok, live, html} = live(conn, ~p"/routers/#{router.id}/sessions/broken-session")

      assert html =~ "The prompt cache stopped hitting"
      # The turn that diverged carries the marker, and the notice links to it.
      diverged = Enum.at(DodoRouter.Logs.list_logs_by_session(router, "broken-session"), 2)
      assert has_element?(live, "a[href='#turn-#{diverged.id}']")
      assert has_element?(live, "#turn-#{diverged.id}.ring-warning\\/60")
    end

    test "the notice shows what changed inside the shared prefix", %{conn: conn, router: router} do
      regressed_session(router, "broken-session")

      {:ok, live, _html} = live(conn, ~p"/routers/#{router.id}/sessions/broken-session")

      assert has_element?(live, "details summary", "What changed in the cached prefix")
      assert has_element?(live, "details ins", "LONG")
      assert has_element?(live, "details del", "long")
    end

    test "a healthy session view says nothing about the cache", %{conn: conn, router: router} do
      healthy_session(router, "fine-session")

      {:ok, _live, html} = live(conn, ~p"/routers/#{router.id}/sessions/fine-session")

      refute html =~ "The prompt cache stopped hitting"
    end

    test "explains a structural change even after bodies have been removed", %{
      conn: conn,
      router: router
    } do
      regressed_session(router, "fingerprinted-session")
      logs = DodoRouter.Logs.list_logs_by_session(router, "fingerprinted-session")

      for {log, index} <- Enum.with_index(logs) do
        diagnosis =
          if index == 2,
            do: %{
              "message" => "User message 2 changed or was removed.",
              "cause" => "prefix_changed"
            }

        log
        |> Ecto.Changeset.change(
          request_body: nil,
          response_body: nil,
          cache_diagnosis: diagnosis
        )
        |> DodoRouter.Repo.update!()
      end

      {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/fingerprinted-session")
      assert has_element?(view, "#cache-diagnosis", "User message 2 changed")
    end
  end
end
