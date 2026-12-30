defmodule DodoRouterWeb.ConversationLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures, ProvidersFixtures, Traces.Events}

  # Replays persist results before LiveView can render their links.
  @replay_timeout 5_000

  setup :register_and_log_in_user

  setup %{user: user} do
    {voice, _} = RoutersFixtures.router_fixture(user)
    {writer, _} = RoutersFixtures.router_fixture(user)
    {foreign, _} = RoutersFixtures.router_fixture()

    log =
      LogsFixtures.log_with_session(writer, "kids", %{
        session_name: "Kids bedtime story",
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "Tell me a story"}]})
      })

    Events.ingest(voice, [%{"name" => "speech.detected"}], "kids")
    Events.ingest(foreign, [%{"name" => "hidden.name"}], "kids")
    %{voice: voice, writer: writer, log: log}
  end

  test "historical GPT-Live costs include zero-second delegation and refresh on final usage",
       ctx do
    DodoRouter.Repo.insert!(%DodoRouter.Models.Model{
      provider_slug: "openai",
      model_id: "gpt-6-luna",
      display_name: "Luna",
      input_price_per_million: Decimal.new("0.1"),
      output_price_per_million: Decimal.new("0.5")
    })

    record = fn seconds, tokens, final ->
      usage = %{
        seconds: seconds,
        backend: "gpt-6-luna",
        backend_tokens: tokens,
        finalized: final,
        boundary: if(final, do: "socket_close", else: "output_gap")
      }

      LogsFixtures.log_with_session(ctx.voice, "live-cost", %{
        final_provider: "openai",
        final_model: "gpt-live-1.2",
        call_type: "realtime",
        response_body: Jason.encode!(%{bridge: "gemini_live_to_gpt_live", usage: usage})
      })
    end

    record.(216, %{}, false)
    record.(15, %{input_tokens: 14263, output_tokens: 90}, false)
    record.(0, %{input_tokens: 28985, output_tokens: 281}, false)
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/live-cost/timeline")
    assert has_element?(v, "#session-cost", "$0.197")
    assert has_element?(v, "#session-cost", "Provisional")
    assert has_element?(v, "#session-cost", "$0.1925")
    assert has_element?(v, "#session-cost", "$0.0045")
    assert has_element?(v, "#session-cost", "gpt-6-luna")
    record.(0, %{}, true)
    v |> element("#refresh-trace") |> render_click()
    refute has_element?(v, "#session-cost", "Provisional")
    assert has_element?(v, "#session-cost", "$0.197")
    refute has_element?(v, "span", "unpriced")
    assert has_element?(v, "#session-cost", "Estimated session cost")
  end

  test "workspace groups the two routers and refreshes only on demand", ctx do
    {:ok, view, _} = live(ctx.conn, redirected_to(get(ctx.conn, ~p"/conversations")))
    assert has_element?(view, "#replay-lab[phx-hook=ReplayLab]")

    assert has_element?(
             view,
             "#app-conversations a[href^='/sessions/kids/timeline']",
             ctx.voice.slug
           )

    assert has_element?(view, "#app-conversations a", ctx.writer.slug)
    {:ok, v, html} = live(ctx.conn, ~p"/sessions/kids/timeline")
    assert html =~ "Kids bedtime story"

    assert has_element?(
             v,
             "#compare-session[href='/experiments/pipelines/from-traffic?session_id=kids']"
           )

    assert html =~ "speech.detected"
    refute html =~ "hidden.name"
    assert has_element?(v, "#conversation-player[phx-hook='ConversationTimeline']")
    Events.ingest(ctx.voice, [%{"name" => "playback.interrupted"}], "kids")
    assert has_element?(v, "#refresh-trace")
    assert v |> element("#refresh-trace") |> render_click() =~ "playback.interrupted"
    conn = get(ctx.conn, ~p"/sessions/kids/trace")
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert %{"session_id" => "kids", "events" => [_, _, _]} = Jason.decode!(response(conn, 200))
    assert response(get(ctx.conn, ~p"/sessions/nothing/trace"), 404)
    assert redirected_to(get(build_conn(), ~p"/sessions/kids/trace")) == "/users/log-in"
  end

  test "interruption links land on a focused timeline and preserve the interruption markers",
       ctx do
    Events.ingest(ctx.voice, [%{"name" => "playback.interrupted"}], "kids")
    {:ok, view, html} = live(ctx.conn, ~p"/sessions/kids/timeline?focus=interruptions")
    assert has_element?(view, "#conversation-player[data-focus='interruptions']")
    assert html =~ "interruption"
    assert has_element?(view, "#trace-fork input[type=checkbox]")
    refute has_element?(view, "#trace-fork select[multiple]")
  end

  test "fork after the last request explains the empty selection and preserves settings", ctx do
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/kids/timeline")
    v |> form("#trace-fork", fork: %{model: "candidate"}) |> render_change()
    render_hook(v, "fork_here", %{"ms" => 999_999})
    assert has_element?(v, "#fork-panel[open]", "No text requests start here")
    assert has_element?(v, "#trace-fork input[value='candidate']")
    assert has_element?(v, "#trace-fork button[type='submit'][disabled]")
  end

  test "an explicit fork compares two linked logs", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user)
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/kids/timeline")

    v
    |> form("#trace-fork", fork: %{log_ids: [ctx.log.id], key: key.id, model: "test-model"})
    |> render_submit()

    render_async(v, @replay_timeout)
    assert has_element?(v, "#fork-results a[href='/logs/#{ctx.log.id}']")
    assert has_element?(v, "#fork-results a", "success")
  end

  test "app-only conversations are discoverable", ctx do
    Events.ingest(ctx.voice, [%{"name" => "playback.discarded"}], "new-session")

    {:ok, view, _} =
      live(ctx.conn, redirected_to(get(ctx.conn, ~p"/conversations?q=new-session")))

    assert has_element?(
             view,
             "#app-conversations a[href^='/sessions/new-session/timeline'][href*='q=new-session']",
             "1 event"
           )

    refute has_element?(view, "a[href^='/sessions/kids/timeline']")
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/new-session/timeline")
    refute has_element?(v, "#trace-fork")
  end

  test "fork here selects the next text turn and supports stateful mode", ctx do
    {:ok, v, _} = live(ctx.conn, ~p"/sessions/kids/timeline")
    render_hook(v, "fork_here", %{"ms" => 0})
    assert has_element?(v, "#trace-fork option[value='stateful'][selected]")
    assert has_element?(v, "#trace-fork input[value='#{ctx.log.id}'][checked]")
  end

  test "a batch stores separate experiments with durable result links", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user)

    second =
      LogsFixtures.log_with_session(ctx.writer, "next", %{request_body: ctx.log.request_body})

    {:ok, v, _} = live(ctx.conn, ~p"/experiments?view=batch")
    refute has_element?(v, "#experiment-compare")

    v
    |> form("#batch-form",
      batch: %{name: "Story", logs: [ctx.log.id, second.id], key: key.id, model: "test-model"}
    )
    |> render_submit()

    render_async(v, @replay_timeout)
    assert has_element?(v, "#batch-summary a", "kids")
    assert has_element?(v, "#batch-summary a", "next")
    assert has_element?(v, "#batch-summary a[href^='/experiments/']")

    {:ok, detail, _} =
      v |> element("#batch-summary a", "kids") |> render_click() |> follow_redirect(ctx.conn)

    assert has_element?(detail, "#saved-results a[href='/logs/#{ctx.log.id}']")
  end

  test "voice replay uses the microphone router and owner's Google connections", ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{"provider_slug" => "google"})

    log =
      LogsFixtures.log_with_session(ctx.voice, "mic", %{
        call_type: "realtime",
        response_body: "{}"
      })

    DodoRouter.Repo.insert_all(DodoRouter.Logs.VoiceClip, [
      %{
        log_id: log.id,
        side: "input",
        wav: "test",
        duration_ms: 150,
        started_at_ms: DateTime.to_unix(log.inserted_at, :millisecond)
      }
    ])

    {:ok, v, _} = live(ctx.conn, ~p"/sessions/mic/timeline")
    assert has_element?(v, "#voice-replay[data-router='#{ctx.voice.id}']")
    assert has_element?(v, "#live-trial-form option[value='#{key.id}']")
    assert has_element?(v, "#live-trial-form #review-voice-trial[disabled]")

    assert has_element?(
             v,
             "#live-trial-form [data-review][hidden] #start-voice-trial[type=button]"
           )

    assert has_element?(v, "#live-trial-form [data-status][role=status]")
    assert has_element?(v, "#live-trial-form input[name='voice[model]'][value='gemini-3.8-live']")
    assert has_element?(v, "#voice-trial a[href$='#continuous-replay-with-live-tools']")
    assert has_element?(v, "#voice-pair #experiment-compare")
  end
end
