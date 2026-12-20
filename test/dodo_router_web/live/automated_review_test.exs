defmodule DodoRouterWeb.AutomatedReviewTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Accounts.Scope,
    Applications,
    Evaluations,
    LogsFixtures,
    ProvidersFixtures,
    RoutersFixtures
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    scope = Scope.for_user(user)
    {:ok, app} = Applications.save(scope, nil, "Story", [router.id])
    {:ok, _} = Applications.save(scope, nil, "Also story", [router.id])

    log =
      LogsFixtures.log_fixture(router, %{
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "A story"}]})
      })

    %{router: router, app: app, log: log}
  end

  test "choosing a source preserves filters and application, and explains exclusions", c do
    speech = LogsFixtures.log_fixture(c.router, %{call_type: "speech"})
    {:ok, v, _} = live(c.conn, ~p"/logs?application_id=#{c.app.id}&review=automated")
    assert has_element?(v, "#automated-review-back[href='/applications/#{c.app.id}/experiments']")
    assert has_element?(v, "#logs-#{speech.id}", "Speech synthesis")
    refute has_element?(v, "#score-#{speech.id}")
    v |> form("#logs-filters", filters: %{status: "success"}) |> render_change()
    path = assert_patch(v)
    assert path =~ "review=automated"
    {:ok, details, _} = live(c.conn, path)

    {:ok, detail, _} =
      details |> element("#logs-#{c.log.id}-open") |> render_click() |> follow_redirect(c.conn)

    assert has_element?(detail, "#use-review-request[href*='application_id=#{c.app.id}']")

    assert {:error, {:live_redirect, %{to: to}}} =
             v |> element("#score-#{c.log.id}") |> render_click()

    assert URI.parse(to).path == "/logs/#{c.log.id}/evals/new"
    {:ok, edit, _} = live(c.conn, to)
    assert has_element?(edit, "#eval-back-link[href='#{path}']")
    assert has_element?(edit, "#review-experiments[href='/applications/#{c.app.id}/experiments']")
    assert has_element?(edit, "#eval-form", "Run automated review")
    assert Evaluations.list_for_log(c.user, c.log.id) == []
  end

  test "a request and its reviews keep the selected app even for a shared router", c do
    key = ProvidersFixtures.provider_key_fixture(c.user)

    {:ok, evaluation} =
      Evaluations.create_evaluation(c.user, c.log, %{
        name: "Quality",
        criteria: "Be correct",
        judge_model: "test-model",
        judge_provider_key_id: key.id,
        candidate_targets: [
          %{"provider_key_id" => key.id, "provider" => "test_provider", "model" => "test-model"}
        ]
      })

    {:ok, v, _} = live(c.conn, ~p"/logs/#{c.log.id}?application_id=#{c.app.id}")

    assert has_element?(
             v,
             "#create-eval-button[href='/logs/#{c.log.id}/evals/new?application_id=#{c.app.id}']"
           )

    path = ~p"/evals/#{evaluation.id}?application_id=#{c.app.id}"
    assert has_element?(v, "#log-evaluations a[href='#{path}']")
    {:ok, result, _} = live(c.conn, path)
    assert has_element?(result, "a[href='/applications/#{c.app.id}/experiments']", "Experiments")
    assert has_element?(result, "#duplicate-eval-button[href*='application_id=#{c.app.id}']")
    assert has_element?(result, "#experiment-decision-header", "Automated review")
    assert has_element?(result, "#run-eval-button", "Run automated review")
  end

  test "a mismatched application and external return path are never propagated", c do
    {elsewhere, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, other} = Applications.save(Scope.for_user(c.user), nil, "Another", [elsewhere.id])

    {:ok, v, _} =
      live(
        c.conn,
        ~p"/logs/#{c.log.id}/evals/new?application_id=#{other.id}&return_to=https://example.org/logs"
      )

    assert has_element?(v, "#eval-back-link[href='/logs/#{c.log.id}']")
    refute has_element?(v, "#review-experiments[href='/applications/#{other.id}/experiments']")
  end
end
