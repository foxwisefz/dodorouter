defmodule DodoRouterWeb.PipelineLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{ProvidersFixtures, Repo, RoutersFixtures}
  alias DodoRouter.Pipelines.{Experiment, Run}
  setup :register_and_log_in_user

  test "pipeline studio starts with the six-way template and limits the connection list to its owner",
       %{conn: conn, user: user} do
    RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    tts = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "elevenlabs"})
    other = ProvidersFixtures.provider_key_fixture(DodoRouter.AccountsFixtures.user_fixture())
    {:ok, home, _} = live(conn, ~p"/experiments")
    assert has_element?(home, "#open-pipelines")
    {:ok, v, _} = live(conn, ~p"/experiments/pipelines")
    assert has_element?(v, "#pipeline-story-form option[value='#{key.id}']")
    assert has_element?(v, "#pipeline-story-form option[value='#{tts.id}']")
    refute has_element?(v, "#pipeline-story-form option[value='#{other.id}']")
    assert has_element?(v, "#pipeline-story-form", "6 variations")

    v
    |> form("#pipeline-story-form",
      experiment: %{
        input: "A lighthouse at night",
        writer_1: key.id,
        writer_2: key.id,
        writer_3: key.id,
        speech: tts.id,
        voice: "reader",
        voice_1: "fox",
        voice_2: "star"
      }
    )
    |> put_submitter("#pipeline-to-json")
    |> render_submit()

    assert has_element?(v, "#pipeline-json textarea", "A lighthouse at night")
    assert has_element?(v, "#pipeline-json textarea", "kimi-k3.1-pro")
    assert has_element?(v, "#pipeline-json textarea", "fox")

    assert {:error, {:live_redirect, %{to: path}}} =
             v
             |> form("#pipeline-json")
             |> put_submitter("button[value='save']")
             |> render_submit()

    {:ok, draft, _} = live(conn, path)
    assert has_element?(draft, "#pipeline-rerun", "Run draft")
    assert has_element?(draft, "#pipeline-reveal", "Review setup")
  end

  test "invalid JSON keeps the editor open", %{conn: conn, user: user} do
    RoutersFixtures.router_fixture(user)
    {:ok, v, _} = live(conn, ~p"/experiments/pipelines")
    v |> element("#pipeline-custom") |> render_click()
    v |> form("#pipeline-json", experiment: %{definition: "{"}) |> render_submit()
    assert has_element?(v, "#pipeline-error", "JSON")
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

  test "listen and rate blind, then reveal the model and edit a copy", %{conn: conn, user: user} do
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
    assert has_element?(v, "#pipeline-copy")
    {:ok, copy, _} = live(conn, ~p"/experiments/pipelines?#{[copy: exp.id]}")
    assert has_element?(copy, "#pipeline-json textarea", "Write a story about a lighthouse.")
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
