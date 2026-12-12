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

  defp branch_turn(router, second, history, answer) do
    messages = Enum.map(history, fn {role, content} -> %{role: role, content: content} end)
    response = %{choices: [%{message: %{role: "assistant", content: answer}}]}

    source(router, %{
      request_body: Jason.encode!(%{messages: messages}),
      response_body: Jason.encode!(response)
    })
    |> change(inserted_at: DateTime.add(~U[2026-01-01 10:00:00.000000Z], second))
    |> Repo.update!()
  end

  test "a stateful fork propagates all changed replies, retaining user text and patching before prompt insertion",
       ctx do
    one = [user: "first"]
    two = one ++ [assistant: "old A", user: "old A"]
    three = two ++ [assistant: "old B", user: "third"]
    a = branch_turn(ctx.a, 0, one, "old A")
    b = branch_turn(ctx.b, 30, two, "old B")
    c = branch_turn(ctx.a, 65, three, "old C")
    target = Map.put(ctx.target, :mode, "stateful")

    assert {:ok, %{comparisons: [first, second, third]} = run} =
             Fork.run(ctx.scope, "bedtime", [c.id, a.id, b.id], target, ctx.allowed)

    assert [first.offset_ms, second.offset_ms, third.offset_ms] == [0, 30_000, 65_000]
    assert third.dispatched_ms < third.offset_ms
    assert third.replay_status == "success"
    replay = Logs.get_log(ctx.scope.user, third.replay_id)
    assert replay.replayed_from_id == c.id

    assert Enum.map(Jason.decode!(replay.request_body)["messages"], & &1["content"]) ==
             [
               "Be concise.",
               "first",
               "Hello from test-model",
               "old A",
               "Hello from test-model",
               "third"
             ]

    refute Jason.encode!(run) =~ "Hello from test-model"
    refute Logs.get_log(ctx.scope.user, c.id).request_body =~ "Hello from test-model"
  end

  test "stateful replay rejects gaps and conflicting histories before charging", ctx do
    a = branch_turn(ctx.a, 0, [user: "first"], "old")
    b = branch_turn(ctx.a, 1, [user: "first", assistant: "old", user: "second"], "ok")

    for history <- [
          [user: "unrelated"],
          [user: "first", assistant: "old", user: "second", assistant: "wrong", user: "third"],
          [user: "first", assistant: "old", user: "second", assistant: "ok", tool: "result"],
          [
            user: "first",
            assistant: "old",
            user: "second",
            assistant: "ok",
            user: "third",
            assistant: "skipped",
            user: "fourth"
          ]
        ] do
      c = branch_turn(ctx.b, 2, history, "last")

      assert {:error, _} =
               Fork.run(
                 ctx.scope,
                 "bedtime",
                 [a.id, b.id, c.id],
                 Map.put(ctx.target, :mode, "stateful"),
                 ctx.allowed
               )

      assert Logs.list_replays(a) == []
    end

    assert {:error, _} =
             Fork.run(
               ctx.scope,
               "bedtime",
               [a.id],
               Map.put(ctx.target, :mode, "bogus"),
               ctx.allowed
             )

    assert Logs.list_replays(a) == []
  end

  test "stateful replay refuses requests with tool definitions or audio output", ctx do
    target = Map.put(ctx.target, :mode, "stateful")

    for options <- [
          %{tools: [%{type: "function"}]},
          %{modalities: ["audio", "text"]},
          %{previous_response_id: "resp_1"}
        ] do
      body = Map.put(options, :messages, [%{role: "user", content: "hi"}])
      a = source(ctx.a, %{request_body: Jason.encode!(body)})
      assert {:error, _} = Fork.run(ctx.scope, "bedtime", [a.id], target, ctx.allowed)
      assert Logs.list_replays(a) == []
    end
  end

  test "stateful replay stops when a dependency fails and accounts for skipped calls", ctx do
    a = branch_turn(ctx.a, 0, [user: "first"], "old")
    b = branch_turn(ctx.a, 1, [user: "first", assistant: "old", user: "second"], "ok")
    target = Map.merge(ctx.target, %{mode: "stateful", model: "fail-model"})

    assert {:ok, %{comparisons: [failed, skipped]}} =
             Fork.run(ctx.scope, "bedtime", [a.id, b.id], target, ctx.allowed)

    assert failed.replay_status == "error"
    assert failed.replay_id
    assert skipped.replay_status == "skipped"
    assert is_nil(skipped.dispatched_ms)
    assert is_nil(skipped.replay_id)
    assert Logs.list_replays(b) == []
  end
end
