defmodule DodoRouterWeb.ExperiencePlanTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{RoutersFixtures, LogsFixtures, Models, ProvidersFixtures}

  setup :register_and_log_in_user

  test "review the observed cases, controlled changes and estimate before spending", %{
    user: user,
    conn: conn
  } do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})

    for {id, efforts} <- [
          {"story-v1", ~w(low high)},
          {"story-v2", ~w(high)},
          {"story-v3", ~w(low)}
        ] do
      {:ok, _} =
        Models.create_model(%{
          provider_slug: "openai",
          model_id: id,
          display_name: id,
          input_price_per_million: 1,
          output_price_per_million: 2,
          reasoning_efforts: efforts
        })
    end

    log =
      LogsFixtures.log_with_session(router, "lunchbox", %{
        final_provider: "openai",
        final_model: "story-v1",
        attempted_steps: [
          %{"provider_key_id" => key.id, "status" => "success", "reasoning_effort" => "high"}
        ],
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "Tell me a story"}]})
      })

    {:ok, v, _} =
      live(conn, "/experiments/pipelines/from-traffic?session_id=lunchbox&goal=quality")

    render_async(v, 5_000)
    assert has_element?(v, "#plan-cases a[href^='/logs/#{log.id}']")
    assert has_element?(v, "#plan-cases", "Tell me a story")
    assert has_element?(v, "#plan-reason", "story-v2")
    refute has_element?(v, "#plan_reasoning_effort option[value='low']")
    v |> form("#experience-form", plan: %{model: "story-v3"}) |> render_change()
    assert has_element?(v, "#plan_reasoning_effort option[value='low']")
    refute has_element?(v, "#plan_reasoning_effort option[value='high']")
    assert has_element?(v, "#plan-reason", "Provider default")
    v |> element("#goal-speed") |> render_click()
    v |> form("#experience-form") |> render_submit()
    assert has_element?(v, "#plan-changes", "high")
    assert has_element?(v, "#plan-changes", "low")
    assert has_element?(v, "#plan-fixed", "story-v1")
    assert has_element?(v, "#plan-fixed", key.label)
    assert has_element?(v, "#plan-cases", "lunchbox")
    assert has_element?(v, "#experience-proposal", "Live routing stays unchanged")
  end
end
