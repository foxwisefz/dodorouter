defmodule DodoRouter.EvaluationsApplyVerdictTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.AccountsFixtures
  alias DodoRouter.Evaluations
  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Routers.RoutingVersion
  alias DodoRouter.LogsFixtures
  alias DodoRouter.ProvidersFixtures
  alias DodoRouter.Routers
  alias DodoRouter.RoutersFixtures

  defp setup_verdict(_context) do
    user = AccountsFixtures.user_fixture()
    {router, _api_key} = RoutersFixtures.router_fixture(user)
    incumbent_key = ProvidersFixtures.provider_key_fixture(user, %{"label" => "Incumbent key"})
    candidate_key = ProvidersFixtures.provider_key_fixture(user, %{"label" => "Candidate key"})

    {:ok, step} =
      Routers.create_routing_step(router, %{
        "provider" => "test_provider",
        "model" => "incumbent-model",
        "provider_key_id" => incumbent_key.id
      })

    log =
      LogsFixtures.log_fixture(router, %{
        final_model: "incumbent-model",
        attempted_steps: [
          %{
            "status" => "success",
            "provider_key_id" => incumbent_key.id,
            "model" => "incumbent-model"
          }
        ]
      })

    {:ok, evaluation} =
      Evaluations.create_evaluation(user, log, %{
        name: "Downgrade check",
        criteria: "Answer accurately",
        judge_model: "judge-model",
        judge_provider_key_id: candidate_key.id,
        candidate_targets: [
          %{
            "provider_key_id" => candidate_key.id,
            "provider" => "test_provider",
            "model" => "cheap-model"
          }
        ]
      })

    %{
      user: user,
      router: router,
      step: step,
      evaluation: evaluation,
      incumbent_key: incumbent_key,
      candidate_key: candidate_key
    }
  end

  setup :setup_verdict

  test "applying updates the incumbent's step and records the auditable link", %{
    user: user,
    router: router,
    step: step,
    evaluation: evaluation,
    candidate_key: candidate_key
  } do
    assert {:ok, updated, event} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => candidate_key.id,
               "model" => "cheap-model"
             })

    assert updated.id == step.id
    assert updated.model == "cheap-model"
    assert updated.provider_key_id == candidate_key.id
    # Knobs the benchmark did not measure stay untouched.
    assert updated.reasoning_effort == step.reasoning_effort
    assert updated.temperature == step.temperature

    assert event.router_id == router.id
    assert event.evaluation_id == evaluation.id
    assert event.before_step["model"] == "incumbent-model"
    assert event.before_step["provider_key_label"] == "Incumbent key"
    assert event.after_step["model"] == "cheap-model"
    assert event.after_step["provider_key_label"] == "Candidate key"

    assert [%{id: listed_id}] = Evaluations.list_applied_changes(evaluation)
    assert listed_id == event.id
  end

  test "reverting restores the recorded before-state exactly once", %{
    user: user,
    step: step,
    evaluation: evaluation,
    candidate_key: candidate_key,
    incumbent_key: incumbent_key
  } do
    {:ok, _updated, event} =
      Evaluations.apply_verdict(user, evaluation, %{
        "provider_key_id" => candidate_key.id,
        "model" => "cheap-model"
      })

    assert {:ok, reverted} = Evaluations.revert_verdict(user, event.id)
    assert reverted.id == step.id
    assert reverted.model == "incumbent-model"
    assert reverted.provider_key_id == incumbent_key.id
    assert [undo, version] = RoutingVersion.history(Scope.for_user(user), event.router_id)
    assert undo.source == "rollback"
    assert undo.source_id == version.id
    assert RoutingVersion.after_snapshot(undo) == RoutingVersion.before_snapshot(version)

    assert [%{reverted_at: %DateTime{}}] = Evaluations.list_applied_changes(evaluation)
    assert {:error, :already_reverted} = Evaluations.revert_verdict(user, event.id)

    # Someone else's event is indistinguishable from a missing one.
    other = AccountsFixtures.user_fixture()
    assert {:error, :not_found} = Evaluations.revert_verdict(other, event.id)
  end

  test "a direct undo keeps the evaluation audit consistent", c do
    scope = Scope.for_user(c.user)

    {:ok, _, event} =
      Evaluations.apply_verdict(c.user, c.evaluation, %{
        "provider_key_id" => c.candidate_key.id,
        "model" => "B"
      })

    [version] = RoutingVersion.history(scope, c.router.id)
    assert version.source == "automated"
    assert version.source_id == c.evaluation.id
    assert version.source_run_id == event.id

    assert {:ok, _} =
             RoutingVersion.publish(
               scope,
               RoutingVersion.live(scope, c.router.id),
               RoutingVersion.before_snapshot(version),
               source: "rollback",
               source_id: version.id
             )

    assert {:error, :already_reverted} = Evaluations.revert_verdict(c.user, event.id)
  end

  test "legacy events revert only the captured fields and record a new version", c do
    scope = Scope.for_user(c.user)

    {:ok, step, event} =
      Evaluations.apply_verdict(c.user, c.evaluation, %{
        "provider_key_id" => c.candidate_key.id,
        "model" => "B"
      })

    [version] = RoutingVersion.history(scope, c.router.id)
    Repo.delete!(version)
    {:ok, _} = Routers.update_routing_step(step, %{temperature: 0.3})
    assert {:ok, restored} = Evaluations.revert_verdict(c.user, event.id)
    assert restored.temperature == 0.3
    assert restored.model == c.step.model
    assert [%{source: "rollback", source_id: nil}] = RoutingVersion.history(scope, c.router.id)
  end

  test "a retired connection leaves the live configuration and event untouched", c do
    scope = Scope.for_user(c.user)

    {:ok, _, event} =
      Evaluations.apply_verdict(c.user, c.evaluation, %{
        "provider_key_id" => c.candidate_key.id,
        "model" => "B"
      })

    Repo.delete!(c.incumbent_key)
    assert {:error, :invalid_key} = Evaluations.revert_verdict(c.user, event.id)
    assert [%{model: "B"}] = Routers.list_routing_steps(c.router)
    assert [_] = RoutingVersion.history(scope, c.router.id)
    assert [%{reverted_at: nil}] = Evaluations.list_applied_changes(c.evaluation)
  end

  test "a stale evaluation undo cannot overwrite newer changes", c do
    scope = Scope.for_user(c.user)

    {:ok, updated, event} =
      Evaluations.apply_verdict(c.user, c.evaluation, %{
        "provider_key_id" => c.candidate_key.id,
        "model" => "B"
      })

    {:ok, _} = Routers.update_routing_step(updated, %{temperature: 0.7})
    assert {:error, :stale} = Evaluations.revert_verdict(c.user, event.id)
    assert [%{model: "B"}] = Routers.list_routing_steps(c.router)
    assert [_] = RoutingVersion.history(scope, c.router.id)
    assert [%{reverted_at: nil}] = Evaluations.list_applied_changes(c.evaluation)
  end

  test "refuses when no step, or more than one, serves the incumbent", %{
    user: user,
    router: router,
    step: step,
    evaluation: evaluation,
    candidate_key: candidate_key,
    incumbent_key: incumbent_key
  } do
    # A second identical step makes the target ambiguous.
    {:ok, _twin} =
      Routers.create_routing_step(router, %{
        "provider" => "test_provider",
        "model" => "incumbent-model",
        "provider_key_id" => incumbent_key.id
      })

    assert {:error, :ambiguous_step} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => candidate_key.id,
               "model" => "cheap-model"
             })

    # With the routing edited away from the incumbent, there is no safe target.
    for s <- Routers.list_routing_steps(router), do: {:ok, _} = Routers.delete_routing_step(s)

    {:ok, _other} =
      Routers.create_routing_step(router, %{
        "provider" => "test_provider",
        "model" => "some-other-model",
        "provider_key_id" => incumbent_key.id
      })

    assert {:error, :no_matching_step} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => candidate_key.id,
               "model" => "cheap-model"
             })

    _ = step
  end

  test "refuses variants, foreign keys, and no-op applies", %{
    user: user,
    evaluation: evaluation,
    candidate_key: candidate_key,
    incumbent_key: incumbent_key
  } do
    assert {:error, :variant_not_applicable} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => candidate_key.id,
               "model" => "cheap-model",
               "variant" => "terse"
             })

    other = AccountsFixtures.user_fixture()
    foreign_key = ProvidersFixtures.provider_key_fixture(other)

    assert {:error, :unknown_key} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => foreign_key.id,
               "model" => "cheap-model"
             })

    assert {:error, :already_serving} =
             Evaluations.apply_verdict(user, evaluation, %{
               "provider_key_id" => incumbent_key.id,
               "model" => "incumbent-model"
             })
  end
end
