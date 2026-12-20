defmodule DodoRouterWeb.ExperimentLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, Repo, RoutersFixtures, Traces.Experiment}
  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router}
  end

  defp saved(ctx, result, mode) do
    Repo.insert!(%Experiment{
      user_id: ctx.user.id,
      router_ids: [ctx.router.id],
      session_id: "bedtime",
      mode: mode,
      model: "v2",
      name: "Bedtime",
      result: result
    })
  end

  test "the saved view leads with a measured change, excluding errors", ctx do
    good = %{
      "original_status" => "success",
      "replay_status" => "success",
      "original_latency_ms" => 960,
      "replay_latency_ms" => 120
    }

    bad = %{good | "replay_status" => "error", "replay_latency_ms" => 10}
    run = saved(ctx, %{"comparisons" => [good, bad]}, "independent")
    scope = DodoRouter.AccountsFixtures.user_scope_fixture(ctx.user)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Story", [ctx.router.id])
    {other, _} = RoutersFixtures.router_fixture(ctx.user)

    for route <- [ctx.router, other] do
      log = LogsFixtures.log_fixture(route)

      Repo.insert!(%DodoRouter.Logs.Evaluation{
        name: "Rubric " <> route.slug,
        evaluated_by_id: ctx.user.id,
        request_log_id: log.id
      })

      Repo.insert!(%DodoRouter.Pipelines.Experiment{
        name: "Listening " <> route.slug,
        router_id: route.id,
        definition: %{},
        status: "draft"
      })
    end

    {:ok, v, _} = live(ctx.conn, ~p"/applications/#{app.id}/experiments")
    assert has_element?(v, "#app-studies a", "840ms faster")
    assert has_element?(v, "#app-studies a[href^='/evals/']", "Rubric " <> ctx.router.slug)

    assert has_element?(
             v,
             "#app-studies a[href^='/experiments/pipelines/']",
             "Listening " <> ctx.router.slug
           )

    refute has_element?(v, "#app-studies a", other.slug)

    assert {:error, {:redirect, %{to: path}}} =
             live(ctx.conn, ~p"/experiments?application_id=#{app.id}")

    assert path == ~p"/applications/#{app.id}/experiments"
    {:ok, d, _} = live(ctx.conn, ~p"/experiments/#{run.id}")
    assert has_element?(d, "#experiment-highlight", "1 of 2")
    assert has_element?(d, "#saved-results", "No comparison")
  end

  test "older results remain reachable in the application with a stable order", ctx do
    scope = DodoRouter.AccountsFixtures.user_scope_fixture(ctx.user)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Archive", [ctx.router.id])
    first = saved(ctx, %{"comparisons" => []}, "independent")
    for _ <- 1..20, do: saved(ctx, %{"comparisons" => []}, "independent")
    {:ok, v, _} = live(ctx.conn, ~p"/applications/#{app.id}/experiments")
    refute has_element?(v, "#history-replay-#{first.id}")
    v |> element("a", "Older") |> render_click()
    assert has_element?(v, "#history-replay-#{first.id}")
    refute has_element?(v, "a", "Older")

    assert {:error, {:redirect, %{to: path}}} =
             live(ctx.conn, ~p"/experiments/pipelines?application_id=#{app.id}")

    assert path == ~p"/applications/#{app.id}/experiments"
  end

  test "missing simulated playback takes precedence over other changes", ctx do
    run =
      saved(
        ctx,
        %{
          "comparison" => %{
            "first_playback_ms" => %{"observed" => 7000, "alternative" => nil, "delta" => nil}
          },
          "lost_playback" => true
        },
        "counterfactual"
      )

    {:ok, v, _} = live(ctx.conn, ~p"/experiments/#{run.id}")
    assert has_element?(v, "#experiment-highlight", "No playback reported")
    assert has_element?(v, "#application-results", "First playback")
  end

  test "selection survives search and shows the paid scope", ctx do
    log = LogsFixtures.log_with_session(ctx.router, "bedtime", %{request_body: "{}"})
    {:ok, v, _} = live(ctx.conn, ~p"/experiments?view=batch")
    v |> element("#open-batch") |> render_click()
    assert has_element?(v, "#batch-form input[type=checkbox][value='#{log.id}']")
    v |> form("#batch-form", batch: %{logs: [log.id]}) |> render_change()
    v |> form("#batch-search", %{"q" => "elsewhere"}) |> render_submit()
    assert has_element?(v, "#batch-form input[checked][value='#{log.id}']")
    assert has_element?(v, "#batch-scope", "1 request")
    v |> element("#batch-clear") |> render_click()
    refute has_element?(v, "#batch-form input[checked]")
  end

  test "compare answer previews on demand, including an unavailable log", ctx do
    {foreign, _} = RoutersFixtures.router_fixture()

    original =
      LogsFixtures.log_with_session(ctx.router, "bedtime", %{
        response_body: ~s({"output_text":"The rabbit stayed."})
      })

    candidate =
      LogsFixtures.log_with_session(ctx.router, "bedtime", %{
        response_body: ~s({"output_text":"The rabbit flew."})
      })

    hidden =
      LogsFixtures.log_with_session(foreign, "bedtime", %{
        response_body: ~s({"output_text":"Foreign reply"})
      })

    run =
      saved(
        ctx,
        %{
          "comparisons" => [
            %{"original_id" => original.id, "replay_id" => candidate.id},
            %{"original_id" => hidden.id}
          ]
        },
        "independent"
      )

    {:ok, v, html} = live(ctx.conn, ~p"/experiments/#{run.id}")
    refute html =~ "The rabbit"
    html = v |> element("#experiment-replies") |> render_click()
    assert html =~ "The rabbit stayed."
    assert html =~ "The rabbit flew."
    refute html =~ "Foreign reply"
    refute v |> element("#experiment-replies") |> render_click() =~ "The rabbit"
  end
end
