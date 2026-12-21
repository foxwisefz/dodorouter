defmodule DodoRouterWeb.ImprovementLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Applications, Repo, RoutersFixtures}
  alias DodoRouter.Pipelines.{Experiment, Run}
  setup :register_and_log_in_user

  setup c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, app} = Applications.save(c.scope, nil, "Walkbot", [r.id])
    %{r: r, app: app}
  end

  defp study(route, status, ids) do
    Repo.insert!(%Experiment{
      router_id: route.id,
      name: "Compare secret-writer",
      status: status,
      source_router_ids: ids,
      definition: %{"max_cost_usd" => 5}
    })
  end

  defp take(exp, n, v, status, ratings \\ []) do
    Repo.insert!(%Run{
      experiment_id: exp.id,
      name: "secret-writer",
      scenario: n,
      variant: v,
      label: "#{n}-#{if v == 1, do: "A", else: "B"}",
      status: status,
      ratings: ratings,
      stages: [%{"elapsed_ms" => 100, "cost_usd" => 0.001, "output" => "A sample story."}]
    })
  end

  test "resume a partial blind review across history pages without opening unrelated studies",
       c do
    e = study(c.r, "failed", [c.r.id])
    {other, _} = RoutersFixtures.router_fixture(c.user)
    hidden = study(c.r, "completed", [c.r.id, other.id])

    for v <- [1, 2] do
      take(e, 1, v, "completed", [%{"source" => "preference", "choice" => "tie"}])
      take(e, 2, v, "completed")
      take(e, 3, v, "failed")
      take(hidden, 1, v, "completed")
    end

    for _ <- 1..21, do: study(c.r, "draft", [])
    {:ok, v, _} = live(c.conn, ~p"/applications/#{c.app.id}/experiments")
    render_async(v, 5000)
    assert has_element?(v, "#resume-#{e.id}", "1 of 2 reviewed")
    assert has_element?(v, "#resume-#{e.id}", "1 incomplete")
    refute has_element?(v, "#resume-#{hidden.id}")
    refute has_element?(v, "#review-queue", "secret-writer")

    {:ok, review, _} =
      v |> element("#resume-#{e.id}") |> render_click() |> follow_redirect(c.conn)

    assert has_element?(review, "#experience-review")
    refute render(review) =~ "secret-writer"
    review |> element("#tie-2") |> render_click()
    {:ok, next, _} = live(c.conn, ~p"/applications/#{c.app.id}/experiments")
    refute has_element?(next, "#resume-#{e.id}")
  end

  test "running studies show progress without displaying outputs or revealing variants", c do
    e = study(c.r, "running", [c.r.id])
    take(e, 1, 1, "completed")
    take(e, 1, 2, "running")
    {:ok, v, _} = live(c.conn, ~p"/experiments/pipelines/#{e.id}?application_id=#{c.app.id}")
    assert has_element?(v, "#study-progress", "1 of 2")
    refute has_element?(v, "#pipeline-reveal")
    refute render(v) =~ "secret-writer"
    refute render(v) =~ "Rate the results"
  end
end
