defmodule DodoRouter.Routers do
  @moduledoc """
  The Routers context - API keys, routing configuration.
  """

  import Ecto.Query
  alias DodoRouter.Repo
  alias DodoRouter.Routers.{ApiKey, Router, RoutingStep}
  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Accounts.User

  # Router CRUD

  def list_routers(%User{} = user) do
    Repo.all(from r in Router, where: r.user_id == ^user.id, order_by: [desc: r.inserted_at])
  end

  @router_colors ~w(blue purple amber rose emerald sky orange indigo)

  def list_routers_with_step_count(%User{} = user) do
    from(r in Router,
      left_join: s in assoc(r, :routing_steps),
      where: r.user_id == ^user.id,
      group_by: r.id,
      order_by: [desc: r.inserted_at],
      select: %{id: r.id, name: r.name, slug: r.slug, step_count: count(s.id)}
    )
    |> Repo.all()
    |> Enum.with_index()
    |> Enum.map(fn {router, idx} ->
      Map.put(router, :color, Enum.at(@router_colors, rem(idx, length(@router_colors))))
    end)
  end

  def get_router!(%User{} = user, id) do
    Repo.get_by!(Router, id: id, user_id: user.id)
  end

  def get_router(%User{} = user, id) do
    Repo.get_by(Router, id: id, user_id: user.id)
  end

  def get_router_by_slug(%User{} = user, slug) do
    Repo.get_by(Router, slug: slug, user_id: user.id)
  end

  def get_router_by_slug(slug) do
    Repo.get_by(Router, slug: slug)
  end

  def get_router_by_api_key(api_key) do
    hash = Router.hash_api_key(api_key)

    Repo.one(
      from r in Router,
        join: k in ApiKey,
        on: k.router_id == r.id,
        where: k.api_key_hash == ^hash and is_nil(k.revoked_at),
        join: u in assoc(r, :user),
        preload: [user: u]
    )
  end

  def create_router(%User{} = user, attrs), do: insert_router(user, attrs, nil)

  @doc "Create a router, client key and first model together, checking ownership at commit."
  def create_configured_router(%Scope{user: user}, name, key_id, model) do
    insert_router(user, %{name: name}, {key_id, model})
  end

  @doc "Add a named route and grant access to its selected application atomically."
  def create_route(%Scope{user: user}, app_id, attrs, initial \\ nil) when is_binary(app_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(app_id) do
      insert_router(user, attrs, initial, uuid)
    else
      _ -> {:error, :missing_application}
    end
  end

  defp insert_router(user, attrs, initial, app_id \\ nil) do
    # The old route table still requires a unique non-null hash and prefix.
    # A non-digest placeholder cannot authenticate and generates no credential.
    {api_key, hash, prefix} =
      if app_id, do: {nil, "app:" <> Ecto.UUID.generate(), "app"}, else: generate_api_key()

    changeset =
      %Router{}
      |> Router.changeset(attrs)
      |> Ecto.Changeset.put_change(:user_id, user.id)
      |> Ecto.Changeset.put_change(:api_key_hash, hash)
      |> Ecto.Changeset.put_change(:api_key_prefix, prefix)

    result =
      Ecto.Multi.new()
      |> Ecto.Multi.run(:application, fn
        _, _ when is_nil(app_id) ->
          {:ok, nil}

        repo, _ ->
          case repo.one(
                 from a in DodoRouter.Applications.ClientApp,
                   where: a.user_id == ^user.id and a.id == ^app_id,
                   lock: "FOR UPDATE"
               ) do
            nil -> {:error, :missing_application}
            app -> {:ok, app}
          end
      end)
      |> Ecto.Multi.insert(:router, changeset)
      |> Ecto.Multi.run(:membership, fn
        _, %{application: nil} ->
          {:ok, nil}

        repo, %{application: app, router: router} ->
          repo.insert_all("client_app_routers", [
            %{client_app_id: Ecto.UUID.dump!(app.id), router_id: Ecto.UUID.dump!(router.id)}
          ])

          app
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.optimistic_lock(:lock_version)
          |> repo.update()
      end)
      |> Ecto.Multi.run(:key, fn
        repo, %{router: router, membership: nil} ->
          case %ApiKey{router_id: router.id, api_key_hash: hash, api_key_prefix: prefix}
               |> ApiKey.changeset(%{name: "Default"})
               |> repo.insert() do
            {:ok, _} -> {:ok, api_key}
            error -> error
          end

        repo, %{router: router, membership: app} ->
          # The application is locked until commit, so concurrent additions
          # cannot both become the first route.
          if repo.exists?(from r in Ecto.assoc(app, :routers), where: r.id != ^router.id) do
            {:ok, nil}
          else
            case DodoRouter.Applications.Keys.issue(Scope.for_user(user), app.id, router.slug, [
                   router.id
                 ]) do
              {:ok, _, token} -> {:ok, token}
              :error -> {:error, :application_key_failed}
            end
          end
      end)
      |> Ecto.Multi.run(:initial, fn _, %{router: router} ->
        install_initial(user, router, initial)
      end)
      |> Repo.transaction()

    case result do
      {:ok, %{router: router, membership: app, key: secret}} ->
        if app, do: DodoRouter.Applications.notify(app)
        broadcast_router_change(router, :router_created)
        {:ok, router, secret}

      {:error, _operation, changeset, _changes} ->
        {:error, changeset}
    end
  end

  defp install_initial(_user, _router, nil), do: {:ok, nil}

  defp install_initial(user, router, {key_id, model}) do
    with {:ok, id} <- Ecto.UUID.cast(key_id),
         %{} = key <-
           Repo.one(
             from k in DodoRouter.Providers.ProviderKey,
               where: k.id == ^id and k.user_id == ^user.id,
               lock: "FOR SHARE"
           ) do
      attrs = %{
        provider: DodoRouter.Proxy.Adapter.Registry.adapter_provider(key.provider_slug),
        plan_type: DodoRouter.Routers.RoutingVersion.plan_type_for_slug(key.provider_slug),
        provider_key_id: key.id,
        model: model
      }

      %RoutingStep{}
      |> RoutingStep.create_changeset(attrs, router.id, 0)
      |> Ecto.Changeset.validate_length(:model, max: 255)
      |> Repo.insert()
    else
      _ -> {:error, :missing_key}
    end
  end

  def update_router(%Router{} = router, attrs) do
    router
    |> change_router(attrs)
    |> Repo.update()
    |> tap_broadcast(:router_updated)
  end

  def delete_router(%Router{} = router) do
    router
    |> Repo.delete()
    |> tap_broadcast(:router_deleted)
  end

  @doc """
  Topic carrying `{:router_created | :router_updated | :router_deleted, router}`
  messages for all routers belonging to a user (used by the sidebar).
  """
  def user_routers_topic(user_id), do: "user:#{user_id}:routers"

  defp tap_broadcast({:ok, router} = result, event) do
    broadcast_router_change(router, event)
    result
  end

  defp tap_broadcast(result, _event), do: result

  defp broadcast_router_change(%Router{} = router, event) do
    Phoenix.PubSub.broadcast(
      DodoRouter.PubSub,
      user_routers_topic(router.user_id),
      {event, router}
    )
  end

  def change_router(%Router{} = router, attrs \\ %{}) do
    changeset = Router.changeset(router, attrs)

    if router.id do
      changeset
      |> Ecto.Changeset.cast(attrs, [:speech_provider_key_id, :gpt_live_backend])
      |> Ecto.Changeset.validate_format(
        :gpt_live_backend,
        ~r/\A[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}\z/, message: "Enter an OpenAI Responses model ID.")
      |> Ecto.Changeset.validate_change(:speech_provider_key_id, fn field, key_id ->
        if is_nil(key_id) or
             Repo.exists?(
               from k in DodoRouter.Providers.ProviderKey,
                 where:
                   k.id == ^key_id and k.user_id == ^router.user_id and
                     k.provider_slug == "elevenlabs"
             ) do
          []
        else
          [{field, "Choose one of your ElevenLabs connections."}]
        end
      end)
      |> Ecto.Changeset.foreign_key_constraint(:speech_provider_key_id)
    else
      changeset
    end
  end

  @doc "Lists active keys for a router owned by the scope's user."
  def list_api_keys(%Scope{} = scope, router_id) do
    router = get_router!(scope.user, router_id)

    Repo.all(
      from k in ApiKey,
        where: k.router_id == ^router.id and is_nil(k.revoked_at),
        order_by: [asc: k.inserted_at, asc: k.id]
    )
  end

  @doc "Creates an additional key. The plaintext secret is returned only here."
  def create_api_key(%Scope{} = scope, router_id, attrs) do
    router = get_router!(scope.user, router_id)
    {api_key, hash, prefix} = generate_api_key()

    result =
      %ApiKey{router_id: router.id, api_key_hash: hash, api_key_prefix: prefix}
      |> ApiKey.changeset(attrs)
      |> Repo.insert()

    case result do
      {:ok, key} -> {:ok, key, api_key}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc "Revokes only the selected key; other clients keep working."
  def revoke_api_key(%Scope{} = scope, router_id, key_id) do
    router = get_router!(scope.user, router_id)

    case Repo.get_by(ApiKey, id: key_id, router_id: router.id) do
      nil ->
        {:error, :not_found}

      %ApiKey{revoked_at: nil} = key ->
        key
        |> Ecto.Changeset.change(revoked_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update()

      key ->
        {:ok, key}
    end
  end

  defp generate_api_key do
    prefix = "sk-dodo-"

    random_part =
      :crypto.strong_rand_bytes(24)
      |> Base.url_encode64(padding: false)

    full_key = prefix <> random_part
    hash = Router.hash_api_key(full_key)
    display_prefix = String.slice(full_key, 0, 12)

    {full_key, hash, display_prefix}
  end

  # Routing Steps

  def list_routing_steps(%Router{} = router) do
    Repo.all(
      from s in RoutingStep,
        where: s.router_id == ^router.id,
        order_by: [asc: s.position],
        preload: [:provider_key]
    )
  end

  def get_routing_step!(router, id) do
    Repo.get_by!(RoutingStep, id: id, router_id: router.id)
  end

  def create_routing_step(%Router{} = router, attrs) do
    next_position = get_next_position(router)

    %RoutingStep{}
    |> RoutingStep.create_changeset(attrs, router.id, next_position)
    |> Repo.insert()
  end

  def update_routing_step(%RoutingStep{} = step, attrs) do
    step
    |> RoutingStep.changeset(attrs)
    |> Repo.update()
  end

  def delete_routing_step(%RoutingStep{} = step) do
    Repo.delete(step)
  end

  def reorder_routing_steps(%Router{} = router, step_ids) when is_list(step_ids) do
    Repo.transaction(fn ->
      # First, shift all positions to temporary negative values to avoid
      # unique constraint collisions when swapping positions
      step_ids
      |> Enum.with_index()
      |> Enum.each(fn {step_id, idx} ->
        from(s in RoutingStep, where: s.id == ^step_id and s.router_id == ^router.id)
        |> Repo.update_all(set: [position: -(idx + 1)])
      end)

      # Then set the final positions
      step_ids
      |> Enum.with_index()
      |> Enum.each(fn {step_id, idx} ->
        from(s in RoutingStep, where: s.id == ^step_id and s.router_id == ^router.id)
        |> Repo.update_all(set: [position: -(idx + 1)])
      end)

      step_ids
      |> Enum.with_index()
      |> Enum.each(fn {step_id, position} ->
        from(s in RoutingStep, where: s.id == ^step_id and s.router_id == ^router.id)
        |> Repo.update_all(set: [position: position])
      end)
    end)
  end

  def change_routing_step(%RoutingStep{} = step, attrs \\ %{}) do
    RoutingStep.changeset(step, attrs)
  end

  defp get_next_position(%Router{} = router) do
    query =
      from s in RoutingStep,
        where: s.router_id == ^router.id,
        select: max(s.position)

    case Repo.one(query) do
      nil -> 0
      max -> max + 1
    end
  end

  # Preloading

  def with_routing_steps(%Router{} = router) do
    Repo.preload(router,
      routing_steps: from(s in RoutingStep, order_by: [asc: s.position], preload: [:provider_key])
    )
  end
end
