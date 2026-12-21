defmodule DodoRouter.Routers.RoutingVersionTest do
  use DodoRouter.DataCase, async: true
  alias DodoRouter.{AccountsFixtures, Accounts.Scope, ProvidersFixtures, Routers, RoutersFixtures}
  alias DodoRouter.Routers.RoutingVersion, as: Version

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user)

    {:ok, _} =
      Routers.create_routing_step(router, %{
        provider: "test_provider",
        model: "A",
        provider_key_id: key.id
      })

    scope = Scope.for_user(user)
    %{scope: scope, router: router, key: key}
  end

  defp change_model(before, model) do
    %{before | steps: [%{hd(before.steps) | "model" => model}]}
  end

  test "captures the persisted order, author, origin and evidence and restores only an exact match",
       c do
    before = Version.live(c.scope, c.router.id)
    draft = %{change_model(before, "B") | fail_on_context_overflow: true}
    exp = Ecto.UUID.generate()
    run = Ecto.UUID.generate()

    assert {:ok, v} =
             Version.publish_with_version(c.scope, before, draft,
               source: "experiment",
               source_id: exp,
               source_run_id: run,
               evidence: %{"wins" => 2}
             )

    assert v.actor_id == c.scope.user.id
    assert v.source_id == exp
    assert v.source_run_id == run
    assert v.evidence == %{"wins" => 2}
    assert Version.before_snapshot(v) == before
    assert Version.after_snapshot(v) == draft
    assert Version.live(c.scope, c.router.id) == draft
    opts = [source: "rollback", source_id: v.id]
    assert {:error, :stale} = Version.publish(c.scope, draft, change_model(before, "C"), opts)
    assert {:ok, undo} = Version.publish_with_version(c.scope, draft, v, opts)
    assert undo.source == "rollback"
    assert undo.source_id == v.id
    assert Version.live(c.scope, c.router.id) == before
    assert {:error, :noop} = Version.publish(c.scope, before, before)
    assert [^undo, ^v] = Version.list(c.scope, [c.router.id], 1)
    assert Version.get(c.scope, v.id) == v
    other = Scope.for_user(AccountsFixtures.user_fixture())
    assert nil == Version.get(other, v.id)
    assert nil == Version.live(other, c.router.id)
    assert [] == Version.list(other, [c.router.id], 1)
  end

  test "rejects unsafe rollbacks even when the caller supplies today's live snapshot", c do
    before = Version.live(c.scope, c.router.id)
    b = change_model(before, "B")
    assert {:ok, v} = Version.publish_with_version(c.scope, before, b, [])
    opts = [source: "rollback", source_id: v.id]
    Repo.update!(Ecto.Changeset.change(c.key, status: "invalid"))
    assert {:error, :invalid_key} = Version.publish(c.scope, b, before, opts)
    Repo.update!(Ecto.Changeset.change(Repo.reload!(c.key), status: nil))
    newer = change_model(b, "C")
    assert {:ok, _} = Version.publish(c.scope, b, newer)
    assert {:error, :stale} = Version.publish(c.scope, newer, before, opts)
    assert Version.live(c.scope, c.router.id) == newer
    assert length(Version.history(c.scope, c.router.id)) == 2
  end

  test "a newer publication supersedes the review even when the same model returns", c do
    a = Version.live(c.scope, c.router.id)
    b = change_model(a, "B")
    {:ok, v} = Version.publish_with_version(c.scope, a, b, [])
    {:ok, _} = Version.publish(c.scope, b, change_model(b, "C"))
    {:ok, _} = Version.publish(c.scope, change_model(b, "C"), b)
    assert {:error, :stale} = Version.publish(c.scope, b, a, source: "rollback", source_id: v.id)
    assert Version.live(c.scope, c.router.id) == b
  end

  test "empty and reordered snapshots reflect persisted positions", c do
    {:ok, _} =
      Routers.create_routing_step(c.router, %{
        provider: "test_provider",
        model: "B",
        provider_key_id: c.key.id
      })

    before = Version.live(c.scope, c.router.id)

    {:ok, version} =
      Version.publish_with_version(
        c.scope,
        before,
        %{before | steps: Enum.reverse(before.steps)},
        []
      )

    swapped = Version.after_snapshot(version)
    assert Enum.map(swapped.steps, &{&1["model"], &1["position"]}) == [{"B", 0}, {"A", 1}]
    assert swapped == Version.live(c.scope, c.router.id)
    {:ok, empty} = Version.publish_with_version(c.scope, swapped, %{swapped | steps: []}, [])
    assert %{steps: []} = live = Version.live(c.scope, c.router.id)
    assert Version.after_snapshot(empty) == live

    assert {:ok, _} =
             Version.publish(c.scope, live, swapped, source: "rollback", source_id: empty.id)

    assert swapped == Version.live(c.scope, c.router.id)
  end

  test "old snapshots are readable and page boundaries have a stable overlap", c do
    baseline = Version.live(c.scope, c.router.id)
    for _ <- 1..22, do: Repo.insert!(baseline)
    first = Version.list(c.scope, [c.router.id], 1)
    second = Version.list(c.scope, [c.router.id], 2)
    assert length(first) == 21
    assert length(second) == 2
    assert List.last(first) == hd(second)
    assert Version.after_snapshot(hd(first)) == nil
    assert Version.before_snapshot(hd(first)) == baseline
  end
end
