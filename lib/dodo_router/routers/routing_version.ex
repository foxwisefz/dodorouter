defmodule DodoRouter.Routers.RoutingVersion do
  @moduledoc """
  Snapshot of the previous live chain. Store provider key IDs only. Recheck ownership,
  key compatibility and the draft's baseline inside the same transaction as the change.
  """
  use Ecto.Schema
  import Ecto.Query

  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Providers.ProviderKey
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouter.Repo
  alias DodoRouter.Routers.{Router, RoutingStep}

  @primary_key {:id, :binary_id, autogenerate: true}
  @fields ~w(id position provider model plan_type temperature max_tokens thinking_enabled reasoning_effort provider_key_id)a

  schema "routing_versions" do
    belongs_to :router, Router, type: :binary_id
    field :steps, {:array, :map}
    field :fail_on_context_overflow, :boolean
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def snapshot(router, steps) do
    %__MODULE__{
      router_id: router.id,
      fail_on_context_overflow: router.fail_on_context_overflow,
      steps:
        Enum.map(steps, fn step ->
          Map.new(@fields, &{to_string(&1), Map.fetch!(step, &1)})
        end)
    }
  end

  def steps(version) do
    Enum.map(version.steps, fn attrs ->
      fields = Map.new(@fields, &{&1, attrs[to_string(&1)]})
      struct!(%RoutingStep{router_id: version.router_id}, fields)
    end)
  end

  def history(%Scope{user: user}, router_id) do
    Repo.all(
      from v in __MODULE__,
        join: r in assoc(v, :router),
        where: r.user_id == ^user.id and r.id == ^router_id,
        order_by: [desc: v.inserted_at],
        limit: 10
    )
  end

  def matching_keys(keys, step) do
    slugs =
      case Registry.all_adapters()[step.provider] do
        %{key_slugs: key_slugs} -> key_slugs
        _ -> [step.provider]
      end

    Enum.filter(keys, fn key ->
      key.provider_slug in slugs and
        plan_type_for_slug(key.provider_slug) == (step.plan_type || "standard")
    end)
  end

  def plan_type_for_slug(slug),
    do: if(String.contains?(slug, "coding"), do: "coding", else: "standard")

  def publish(%Scope{user: user}, baseline, %__MODULE__{router_id: id} = draft) do
    Repo.transaction(fn ->
      router =
        Repo.one(
          from r in Router, where: r.id == ^id and r.user_id == ^user.id, lock: "FOR UPDATE"
        ) || Repo.rollback(:stale)

      current =
        Repo.all(
          from s in RoutingStep,
            where: s.router_id == ^id,
            order_by: s.position,
            lock: "FOR UPDATE"
        )

      if snapshot(router, current) != baseline, do: Repo.rollback(:stale)
      proposed = steps(draft)
      keys = Repo.all(from k in ProviderKey, where: k.user_id == ^user.id, lock: "FOR SHARE")

      for step <- proposed, step.provider_key_id != nil do
        unless Enum.any?(matching_keys(keys, step), &(&1.id == step.provider_key_id)),
          do: Repo.rollback(:invalid_key)
      end

      Repo.insert!(baseline)

      # Free every live position before reordering. Surviving IDs stay stable for traffic attribution.
      Repo.update_all(
        from(s in RoutingStep,
          where: s.router_id == ^id,
          update: [set: [position: -1 - s.position]]
        ),
        []
      )

      by_id = Map.new(current, &{&1.id, &1})
      ids = Enum.map(proposed, & &1.id)
      Repo.delete_all(from s in RoutingStep, where: s.router_id == ^id and s.id not in ^ids)

      proposed
      |> Enum.with_index()
      |> Enum.each(fn {step, position} ->
        original = Map.get(by_id, step.id, %RoutingStep{id: step.id})
        attrs = Map.take(step, @fields -- [:id])

        original
        |> RoutingStep.create_changeset(attrs, id, position)
        |> Ecto.Changeset.force_change(:position, position)
        |> Ecto.Changeset.validate_length(:model, max: 255)
        |> Repo.insert_or_update()
        |> case do
          {:ok, _} -> :ok
          {:error, _} -> Repo.rollback(:invalid_step)
        end
      end)

      router
      |> Ecto.Changeset.change(fail_on_context_overflow: draft.fail_on_context_overflow)
      |> Repo.update!()
    end)
  end
end
