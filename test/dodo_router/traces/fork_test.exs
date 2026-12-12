defmodule DodoRouter.Traces.ForkTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    Accounts.Scope,
    AccountsFixtures,
    Logs,
    LogsFixtures,
    ProvidersFixtures,
    RoutersFixtures,
    Traces.Fork
  }

  setup do
    user = AccountsFixtures.user_fixture()
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user)
    target = %{provider_key_id: key.id, model: "test-model", system_prompt: "Be concise."}
    %{a: a, b: b, scope: Scope.for_user(user), target: target, allowed: [a.id, b.id]}
  end

  defp source(router, attrs) do
    LogsFixtures.log_fixture(
      router,
      Map.merge(
        %{
          session_id: "bedtime",
          request_body: Jason.encode!(%{messages: [%{role: "user", content: "Tell me a story"}]})
        },
        attrs
      )
    )
  end

  test "recreates original start offsets across routers, even when calls finished in reverse",
       ctx do
    # A started 50 ms before B and finished 150 ms after it.
    at = ~U[2026-01-01 10:00:00.000000Z]
    a = source(ctx.a, %{latency_ms: 300}) |> change(inserted_at: at) |> Repo.update!()

    b =
      source(ctx.b, %{latency_ms: 100})
      |> change(inserted_at: DateTime.add(at, -150, :millisecond))
      |> Repo.update!()

    assert {:ok, %{comparisons: [first, second]} = run} =
             Fork.run(ctx.scope, "bedtime", [b.id, a.id], ctx.target, ctx.allowed)

    assert first.original_id == a.id
    assert first.offset_ms == 0
    assert second.original_id == b.id
    assert second.offset_ms == 50
    assert second.dispatched_ms >= 50
    assert run.elapsed_ms >= second.dispatched_ms

    for comparison <- run.comparisons do
      assert comparison.replay_status == "success"
      assert comparison.replay_model == ctx.target.model
      replay = Logs.get_log(ctx.scope.user, comparison.replay_id)
      assert replay.replayed_from_id == comparison.original_id
      assert is_nil(replay.session_id)
      assert replay.traffic_type != "proxy"

      assert [%{"role" => "system", "content" => "Be concise."} | _] =
               Jason.decode!(replay.request_body)["messages"]
    end

    refute Jason.encode!(run) =~ "Tell me a story"
  end

  test "rejects the whole selection before dispatch for missing, invalid or unauthorized requests",
       ctx do
    {foreign, _} = RoutersFixtures.router_fixture()
    good = source(ctx.a, %{})
    root = source(ctx.a, %{})

    for other <- [
          source(ctx.a, %{session_id: "elsewhere"}),
          source(ctx.b, %{}),
          source(foreign, %{}),
          source(ctx.a, %{call_type: "realtime"}),
          source(ctx.a, %{request_body: "unavailable"}),
          source(ctx.a, %{latency_ms: 60000}),
          source(ctx.a, %{replayed_from_id: root.id})
        ] do
      assert {:error, message} =
               Fork.run(ctx.scope, "bedtime", [good.id, other.id], ctx.target, [
                 ctx.a.id,
                 foreign.id
               ])

      assert is_binary(message)
      assert Logs.list_replays(good) == []
    end
  end

  test "rejects duplicates, large batches and invalid or unowned targets", ctx do
    log = source(ctx.a, %{})
    other_key = ProvidersFixtures.provider_key_fixture(AccountsFixtures.user_fixture())

    for ids <- [
          [],
          ["invalid"],
          [log.id, log.id],
          Enum.map(1..11, fn _ -> Ecto.UUID.generate() end)
        ] do
      assert {:error, _} = Fork.run(ctx.scope, "bedtime", ids, ctx.target, ctx.allowed)
    end

    for target <- [
          %{},
          %{ctx.target | model: " "},
          %{ctx.target | provider_key_id: other_key.id},
          %{ctx.target | system_prompt: 123}
        ] do
      assert {:error, _} = Fork.run(ctx.scope, "bedtime", [log.id], target, ctx.allowed)
    end

    assert Logs.list_replays(log) == []
  end

  test "provider failures remain linked and visible", ctx do
    log = source(ctx.a, %{})

    assert {:ok, %{comparisons: [result]}} =
             Fork.run(
               ctx.scope,
               "bedtime",
               [log.id],
               %{ctx.target | model: "fail-model"},
               ctx.allowed
             )

    assert result.replay_status == "error"
    assert result.replay_id
    assert Logs.get_log(ctx.scope.user, result.replay_id).replayed_from_id == log.id
  end
end
