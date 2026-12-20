defmodule DodoRouterWeb.PipelineLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{ProvidersFixtures, Repo, RoutersFixtures}
  alias DodoRouter.Pipelines.{Experiment, Run}
  setup :register_and_log_in_user

  test "one experiment entry point preserves application context and retires the JSON builder",
       c do
    {router, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = DodoRouter.Applications.save(c.scope, nil, "Stories", [router.id])
    {:ok, home, _} = live(c.conn, ~p"/applications/#{app.id}/experiments")
    render_async(home, 5000)
    refute has_element?(home, "#experiment-goals")
    refute has_element?(home, "#open-pipelines")
    assert has_element?(home, "#new-experiment", "New experiment")

    {:ok, editor, _} =
      home |> element("#new-experiment") |> render_click() |> follow_redirect(c.conn)

    render_async(editor, 5000)

    assert has_element?(
             editor,
             "#review-automated[href*='application_id=#{app.id}'][href*='review=automated']"
           )

    assert has_element?(
             editor,
             "#choose-requests[href*='application_id=#{app.id}'][href*='view=batch']"
           )

    assert has_element?(
             editor,
             "#experiment-collections[href*='/applications/#{app.id}/collections']"
           )

    refute has_element?(editor, "#pipeline-json")

    assert {:error, {:redirect, %{to: new}}} =
             live(c.conn, ~p"/experiments/pipelines?new=1&application_id=#{app.id}")

    assert new == ~p"/experiments/pipelines/from-traffic?application_id=#{app.id}"
  end

  test "traffic is scoped by session and an explicit connection is required", %{
    conn: conn,
    user: user
  } do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    other = ProvidersFixtures.provider_key_fixture(DodoRouter.AccountsFixtures.user_fixture())

    for model <- ~w(studio-control studio-new) do
      {:ok, _} =
        DodoRouter.Models.create_model(%{
          provider_slug: "openai",
          model_id: model,
          display_name: model,
          input_price_per_million: 1,
          output_price_per_million: 1
        })
    end

    [first, _] =
      for session <- ~w(lunchbox lighthouse) do
        DodoRouter.LogsFixtures.log_with_session(router, session, %{
          final_provider: "openai",
          final_model: "studio-control",
          attempted_steps: [
            %{
              "provider_key_id" => key.id,
              "status" => "success",
              "provider" => "openai",
              "model" => "studio-control"
            }
          ],
          request_body:
            Jason.encode!(%{messages: [%{role: "user", content: "Write about a #{session}"}]})
        })
      end

    scope = DodoRouter.Accounts.Scope.for_user(user)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Story app", [router.id])
    {:ok, home, _} = live(conn, ~p"/applications/#{app.id}/experiments")
    render_async(home, 5000)
    assert has_element?(home, "#suggest-model[href*='path='][href*='goal=model']", "studio-new")
    assert has_element?(home, "#experiment-discovery", "2 examples")

    {:ok, recommended, _} =
      home |> element("#suggest-model") |> render_click() |> follow_redirect(conn)

    render_async(recommended, 5000)
    assert has_element?(recommended, "#experience-path", "studio-control")
    {:ok, overview, _} = live(conn, ~p"/applications/#{app.id}")
    render_async(overview, 5000)
    assert render(overview) =~ "Would studio-new work better than studio-control?"
    assert has_element?(overview, "#compare-application[href*='path=']")

    {:ok, plan, _} =
      overview |> element("#compare-application") |> render_click() |> follow_redirect(conn)

    render_async(plan, 5000)
    assert has_element?(plan, "#experience-path", "studio-control")

    for goal <- ~w(speed cost quality model) do
      {:ok, p, _} =
        live(
          conn,
          ~p"/experiments/pipelines/from-traffic?#{[application_id: app.id, goal: goal]}"
        )

      render_async(p, 5000)
      assert has_element?(p, "#goal-#{goal}[aria-pressed=true]")

      if goal == "quality" do
        p |> form("#experience-form", plan: %{model: "studio-new"}) |> render_submit()
        assert has_element?(p, "#experience-proposal", "Which reply best answers the request?")
      end
    end

    {narration, _} = RoutersFixtures.router_fixture(user)
    tts = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "elevenlabs"})

    clip =
      DodoRouter.LogsFixtures.log_with_session(narration, "lunchbox", %{
        call_type: "speech",
        final_provider: "elevenlabs",
        final_model: "eleven_flash_v2_5",
        attempted_steps: [%{"provider_key_id" => tts.id, "status" => "success"}],
        request_body: Jason.encode!(%{voice: "narrator", input: "Once upon a time"})
      })

    {:ok, v, _} = live(conn, ~p"/experiments/pipelines/from-traffic?session_id=lunchbox")
    render_async(v, 5000)
    assert has_element?(v, "#experience-path", "studio-control")
    assert has_element?(v, "#experience-path", "Writing only")
    refute has_element?(v, "#experience-path", "narrator")
    assert has_element?(v, "#plan_voice_log_id option[value='#{clip.id}']", "narrator")
    refute has_element?(v, "#plan_voice_log_id option[value='#{clip.id}'][selected]")

    v
    |> form("#experience-form", plan: %{voice_log_id: clip.id, model: "studio-new"})
    |> render_submit()

    assert has_element?(v, "#experience-proposal", "Test voice")

    assert {:error, {:live_redirect, %{to: saved_path}}} =
             v |> element("#save-plan") |> render_click()

    {:ok, saved_view, _} = live(conn, saved_path)

    assert {:error, {:live_redirect, %{to: edit_path}}} =
             saved_view |> element("#study-reuse") |> render_click()

    {:ok, manual, _} = live(conn, edit_path)
    assert has_element?(manual, "#saved-voice", "narrator")
    manual |> form("#study-form") |> put_submitter("button[value=estimate]") |> render_submit()
    assert has_element?(manual, "#study-estimate")
    {:ok, v, _} = live(conn, ~p"/experiments/pipelines/from-traffic?session_id=lunchbox")
    render_async(v, 5000)

    v
    |> form("#experience-form", plan: %{model: "studio-new", max_cost_usd: "3"})
    |> render_change()

    v |> element("#choose-manually") |> render_click()
    assert has_element?(v, "#candidate_1_model[value='studio-new']")
    assert has_element?(v, "#study_max_cost_usd[value='3']")
    refute has_element?(v, "#experience-form")
    assert has_element?(v, "#study-inputs", "Write about a lunchbox")
    refute has_element?(v, "#study-inputs", "Write about a lighthouse")
    assert has_element?(v, "#study-inputs", "studio-control")
    assert has_element?(v, "#study-form option[value='#{key.id}']")
    refute has_element?(v, "#study-form option[value='#{other.id}']")
    assert has_element?(v, "#study-count", "2 runs")
    assert has_element?(v, ".study-case option[value='#{clip.id}']", "Same session only")
    refute has_element?(v, ".study-case option[value='#{clip.id}'][selected]")
    v |> element("#study-add") |> render_click()
    assert has_element?(v, "#study-count", "3 runs")
    v |> element("#challenger-2 button") |> render_click()

    fields = %{
      "study" => %{
        "speech" => %{first.id => clip.id},
        "objective" => "Hear a livelier voice",
        "candidate" => %{"1" => %{"provider_key_id" => key.id, "model" => "studio-new"}}
      }
    }

    v |> form("#study-form", fields) |> put_submitter("button[value=estimate]") |> render_submit()
    assert has_element?(v, "#study-estimate")

    assert {:error, {:live_redirect, %{to: path}}} =
             v
             |> form("#study-form", fields)
             |> put_submitter("button[value=save]")
             |> render_submit()

    {:ok, draft, _} = live(conn, path)
    assert has_element?(draft, "#study-reuse")
    refute has_element?(draft, "#pipeline-rerun")

    assert {:error, {:live_redirect, %{to: copy}}} =
             draft |> element("#study-reuse") |> render_click()

    # The saved clip is no longer one of the ten most recent suggestions.
    for i <- 1..12 do
      newer = Ecto.put_meta(clip, state: :built)

      Repo.insert!(%{
        newer
        | id: Ecto.UUID.generate(),
          request_id: Ecto.UUID.generate(),
          inserted_at: DateTime.add(clip.inserted_at, i, :second)
      })
    end

    {:ok, reused, _} = live(conn, copy)
    assert has_element?(reused, ".study-case option[value='#{clip.id}'][selected]")
    assert has_element?(reused, "#study-count", "2 runs")
    assert has_element?(reused, "#candidate_1_model[value=studio-new]")
    assert has_element?(reused, "#study-inputs", "Write about a lighthouse")
  end

  test "traffic review groups scenarios, conceals challengers and opens a draft after reveal", %{
    conn: conn,
    user: user
  } do
    {router, _} = RoutersFixtures.router_fixture(user)

    exp =
      Repo.insert!(%Experiment{
        router_id: router.id,
        source_router_ids: [router.id],
        name: "Blind review",
        definition: %{"max_cost_usd" => 2},
        status: "completed"
      })

    for scenario <- 1..2, variant <- 0..1 do
      Repo.insert!(%Run{
        experiment_id: exp.id,
        scenario: scenario,
        variant: variant,
        name: if(variant == 0, do: "Baseline", else: "New model"),
        label: "#{scenario}-#{variant}",
        status: "completed",
        ratings: [%{"source" => "human", "score" => 3 + variant}],
        stages: [
          %{
            "execution_id" => Ecto.UUID.generate(),
            "type" => "text",
            "elapsed_ms" => 1000 - 500 * variant,
            "cost_usd" => 0.001,
            "output" => "A story"
          }
        ]
      })
    end

    {:ok, v, html} = live(conn, ~p"/experiments/pipelines/#{exp.id}")
    assert has_element?(v, "#scenario-1")
    assert has_element?(v, "#scenario-2")
    refute html =~ "New model"
    refute has_element?(v, "#study-results")
    v |> element("#pipeline-reveal") |> render_click()
    assert has_element?(v, "#study-results", "New model")
    assert has_element?(v, "#study-results", "2 of 2 pairs")
    assert has_element?(v, "#study-results", "-50%")

    assert has_element?(
             v,
             "#study-review-1[href*='#{router.id}'][href*='#{exp.id}'][href$='#routing-draft']"
           )

    refute has_element?(v, "#pipeline-copy")
  end

  test "legacy manual setup remains scoped and editable", c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = DodoRouter.Applications.save(c.scope, nil, "Story", [r.id])

    {:ok, v, _} =
      live(c.conn, ~p"/experiments/pipelines/from-traffic?manual=1&application_id=#{app.id}")

    assert has_element?(v, "#study-form")
    refute has_element?(v, "#pipeline-json")
  end

  defp review_fixture(user) do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})

    definition = %{
      "name" => "Seaside",
      "input" => "Write a story about a lighthouse.",
      "concurrency" => 1,
      "max_cost_usd" => 2,
      "stages" => [
        %{"id" => "write", "type" => "text", "model" => "gpt-4o", "provider_key_id" => key.id}
      ]
    }

    exp =
      Repo.insert!(%Experiment{
        router_id: router.id,
        name: "Seaside",
        status: "completed",
        definition: definition
      })

    run =
      Repo.insert!(%Run{
        experiment_id: exp.id,
        name: "Hidden writer",
        label: "A",
        status: "completed",
        wav: "RIFFWAVE"
      })

    {exp, run, key}
  end

  test "only the owner can seek within a pipeline WAV", %{conn: conn, user: user} do
    {exp, run, _} = review_fixture(user)
    path = ~p"/experiments/pipelines/#{exp.id}/audio/#{run.id}"
    partial = conn |> put_req_header("range", "bytes=4-7") |> get(path)
    assert response(partial, 206) == "WAVE"
    assert get_resp_header(partial, "content-range") == ["bytes 4-7/8"]
    assert get_resp_header(partial, "content-type") == ["audio/wav"]
    assert get_resp_header(partial, "cache-control") == ["private, no-store"]
    assert conn |> put_req_header("range", "bytes=20-") |> get(path) |> response(416) == ""

    other = build_conn() |> log_in_user(DodoRouter.AccountsFixtures.user_fixture())
    assert other |> get(path) |> response(404) == ""
  end

  test "custom results retain blind review and read-only setup, and copy bookmarks return to results",
       %{conn: conn, user: user} do
    {exp, run, key} = review_fixture(user)
    {:ok, v, html} = live(conn, ~p"/experiments/pipelines/#{exp.id}")
    refute html =~ "Hidden writer"
    refute html =~ key.id
    assert has_element?(v, "audio#take-#{run.id}")

    v
    |> form("#rating-#{run.id}", rating: %{score: "4", note: "Warm delivery"})
    |> render_submit()

    assert has_element?(v, "#rating-#{run.id}", "Saved rating")

    assert [%{"score" => 4, "note" => "Warm delivery", "source" => "human"}] =
             Repo.get!(Run, run.id).ratings

    v |> element("#pipeline-reveal") |> render_click()
    assert has_element?(v, "#candidate-#{run.id}", "Hidden writer")
    assert has_element?(v, "#experiment-decision-header")
    assert has_element?(v, "#pipeline-timing [data-experiment-verdict]", "No comparison yet")
    refute has_element?(v, "#pipeline-copy")
    assert has_element?(v, "#experiment-definition", "Write a story about a lighthouse.")

    assert {:error, {:redirect, %{to: to}}} =
             live(conn, ~p"/experiments/pipelines?#{[copy: exp.id]}")

    assert to == ~p"/experiments/pipelines/#{exp.id}"
  end

  test "reveal separates sentence, first PCM, both queues and estimated playback gaps", %{
    conn: conn,
    user: user
  } do
    {exp, run, _} = review_fixture(user)

    metrics = %{
      "wall_ms" => 4200,
      "first_sentence_ms" => 400,
      "first_audio_ms" => 650,
      "writer_queue_ms" => 1400,
      "speech_queue_ms" => 250,
      "duration_ms" => 30000,
      "interrupt_after_ms" => 3000,
      "discarded_ms" => 1200,
      "starvation_ms" => 375
    }

    stage = %{
      "id" => "speak",
      "type" => "speech",
      "elapsed_ms" => 700,
      "cost_usd" => 0.01,
      "metrics" => metrics
    }

    Repo.update!(Ecto.Changeset.change(run, stages: [stage]))
    {:ok, v, _} = live(conn, ~p"/experiments/pipelines/#{exp.id}")
    refute has_element?(v, "#pipeline-timing")
    refute has_element?(v, ".pipe-metrics")

    v |> element("#pipeline-reveal") |> render_click()
    assert has_element?(v, "#pipeline-timing", "First sentence")
    assert has_element?(v, "#pipeline-timing", "0.40 s")
    assert has_element?(v, "#pipeline-timing", "0.65 s")
    assert has_element?(v, "#pipeline-timing", "1.40 s")
    assert has_element?(v, "#pipeline-timing", "0.25 s")
    assert has_element?(v, "#pipeline-timing", "0.38 s")
    assert has_element?(v, "#pipeline-timing", "1.20 s buffered at 3.00 s")
    assert has_element?(v, "#pipeline-timing", "30.00 s")
    assert has_element?(v, ".pipe-metrics", "4.20 s")
  end

  test "a missing experiment never reveals its definition", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/experiments/pipelines"}}} =
             live(conn, ~p"/experiments/pipelines/#{Ecto.UUID.generate()}")
  end
end
