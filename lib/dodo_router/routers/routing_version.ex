defmodule DodoRouter.Routers.RoutingVersion do
  @moduledoc """
  Before and after snapshots of a routing decision. Store provider key IDs only. Recheck ownership,
  key compatibility and the draft's baseline inside the same transaction as the change.
  """
  use Ecto.Schema
  import Ecto.Query

  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Providers.ProviderKey
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouter.Repo
  alias DodoRouter.Routers.{Router, RoutingChangeEvent, RoutingStep}

  @primary_key {:id, :binary_id, autogenerate: true}
  @fields ~w(id position provider model plan_type temperature max_tokens thinking_enabled reasoning_effort provider_key_id)a

  schema "routing_versions" do
    belongs_to :router, Router, type: :binary_id
    field :steps, {:array, :map}
    field :fail_on_context_overflow, :boolean
    field :after_steps, {:array, :map}
    field :after_fail_on_context_overflow, :boolean
    field :source, :string, default: "manual"
    field :source_id, :binary_id
    field :source_run_id, :binary_id
    field :evidence, :map
    field :actor_id, :binary_id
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

  def before_snapshot(nil), do: nil

  def before_snapshot(%__MODULE__{} = v) do
    %__MODULE__{
      router_id: v.router_id,
      steps: v.steps,
      fail_on_context_overflow: v.fail_on_context_overflow
    }
  end

  def after_snapshot(
        %__MODULE__{after_steps: steps, after_fail_on_context_overflow: overflow} = v
      )
      when is_list(steps) and is_boolean(overflow) do
    %__MODULE__{router_id: v.router_id, steps: steps, fail_on_context_overflow: overflow}
  end

  def after_snapshot(_), do: nil

  def live(%Scope{user: user}, router_id) do
    with {:ok, id} <- Ecto.UUID.cast(router_id),
         %Router{} = router <-
           Repo.one(
             from r in Router,
               left_join: step in assoc(r, :routing_steps),
               where: r.id == ^id and r.user_id == ^user.id,
               order_by: step.position,
               preload: [routing_steps: step]
           ) do
      snapshot(router, router.routing_steps)
    else
      _ -> nil
    end
  end

  defp owned(%Scope{user: user}) do
    from v in __MODULE__, join: r in assoc(v, :router), where: r.user_id == ^user.id
  end

  def get(scope, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(owned(scope), uuid)
      :error -> nil
    end
  end

  def list(scope, ids, page) when is_list(ids) and is_integer(page) and page >= 1 do
    Repo.all(
      from v in owned(scope),
        where: v.router_id in ^ids,
        order_by: [desc: v.inserted_at, desc: v.id],
        limit: 21,
        offset: ^((page - 1) * 20)
    )
  end

  def history(scope, router_id) do
    Repo.all(
      from v in owned(scope),
        where: v.router_id == ^router_id,
        order_by: [desc: v.inserted_at, desc: v.id],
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

  def publish(scope, baseline, draft, opts \\ []) do
    with {:ok, {router, _}} <- publish_change(scope, baseline, draft, opts), do: {:ok, router}
  end

  def publish_with_version(scope, baseline, draft, opts) do
    with {:ok, {_, version}} <- publish_change(scope, baseline, draft, opts), do: {:ok, version}
  end

  defp publish_change(scope, baseline, %__MODULE__{router_id: id} = draft, opts) do
    change(scope, id, fn router, current ->
      if snapshot(router, current) != baseline, do: Repo.rollback(:stale)
      source = Keyword.get(opts, :source, "manual")
      unless source in ~w(manual experiment rollback), do: Repo.rollback(:invalid_step)

      if source == "rollback" do
        target = get(scope, opts[:source_id])

        unless target && after_snapshot(target) == baseline &&
                 before_snapshot(target) == before_snapshot(draft),
               do: Repo.rollback(:stale)
      end

      proposed = steps(draft)
      if not is_boolean(draft.fail_on_context_overflow), do: Repo.rollback(:invalid_step)
      validate_keys!(scope, proposed, source)
      persist_steps!(id, current, proposed, source)

      updated =
        router
        |> Ecto.Changeset.change(fail_on_context_overflow: draft.fail_on_context_overflow)
        |> Repo.update!()

      {updated, opts}
    end)
  end

  # Evaluations update a single incumbent and their legacy event under this
  # same lock. Always read the persisted result, including generated IDs,
  # normalized step positions and any changeset coercions.
  @doc false
  def change(%Scope{user: user} = scope, id, fun) do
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

      baseline = snapshot(router, current)
      {value, opts} = fun.(router, current)
      result = live(scope, id)
      if result == baseline, do: Repo.rollback(:noop)
      source = Keyword.get(opts, :source, "manual")

      if source == "rollback" && opts[:source_id] do
        verify_undo!(scope, opts[:source_id], baseline, result)
      end

      version =
        Repo.insert!(%{
          baseline
          | after_steps: result.steps,
            after_fail_on_context_overflow: result.fail_on_context_overflow,
            source: source,
            actor_id: user.id,
            source_id: opts[:source_id],
            source_run_id: opts[:source_run_id],
            evidence: opts[:evidence]
        })

      {value, version}
    end)
  end

  # A route can change away and then back to the same settings. An old
  # confirmation must not undo that newer decision, even if values match.
  defp verify_undo!(scope, id, baseline, result) do
    version = get(scope, id)

    unless version && after_snapshot(version) == baseline && before_snapshot(version) == result,
      do: Repo.rollback(:stale)

    if Repo.exists?(
         from v in __MODULE__,
           where:
             v.router_id == ^version.router_id and v.inserted_at >= ^version.inserted_at and
               v.id != ^version.id
       ),
       do: Repo.rollback(:stale)

    if version.source == "automated" && version.source_run_id do
      events =
        from e in RoutingChangeEvent,
          where:
            e.router_id == ^version.router_id and e.id == ^version.source_run_id and
              is_nil(e.reverted_at)

      Repo.update_all(events, set: [reverted_at: DateTime.utc_now()])
    end
  end

  @doc false
  def validate_keys!(scope, steps, source) do
    ids = Enum.map(steps, & &1.provider_key_id) |> Enum.reject(&is_nil/1)

    keys =
      Repo.all(
        from k in ProviderKey,
          where: k.user_id == ^scope.user.id and k.id in ^ids,
          lock: "FOR SHARE"
      )

    for step <- steps, step.provider_key_id != nil do
      key = Enum.find(matching_keys(keys, step), &(&1.id == step.provider_key_id))

      if is_nil(key) or (source != "manual" and key.status in ["invalid", "quota_exceeded"]),
        do: Repo.rollback(:invalid_key)
    end
  end

  defp persist_steps!(id, current, proposed, source) do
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
      position = if source == "rollback", do: step.position, else: position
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
  end
end
