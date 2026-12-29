defmodule DodoRouter.Routers.RoutingStep do
  use Ecto.Schema
  import Ecto.Changeset

  alias DodoRouter.Proxy.Adapter.Registry

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @plan_types ~w(standard coding)

  # Canonical reasoning effort levels offered by the UI when the model's
  # actual supported set is unknown (see Models.reasoning_efforts_for/2).
  # nil (unset) means "don't inject any reasoning control" — providers use
  # their own defaults or honor a client-supplied value instead.
  # Any string is accepted and forwarded verbatim; this list is not a
  # validation whitelist.
  @reasoning_efforts ~w(none minimal low medium high xhigh max)

  schema "routing_steps" do
    field :position, :integer
    field :provider, :string
    field :model, :string
    field :plan_type, :string, default: "standard"
    field :temperature, :float
    field :max_tokens, :integer
    field :thinking_enabled, :boolean
    field :reasoning_effort, :string

    belongs_to :router, DodoRouter.Routers.Router
    belongs_to :provider_key, DodoRouter.Providers.ProviderKey

    timestamps()
  end

  def changeset(step, attrs) do
    step
    |> cast(attrs, [
      :position,
      :provider,
      :model,
      :plan_type,
      :temperature,
      :max_tokens,
      :thinking_enabled,
      :reasoning_effort,
      :router_id,
      :provider_key_id
    ])
    |> validate_required([:provider, :model])
    |> validate_inclusion(:provider, Registry.providers())
    |> validate_inclusion(:plan_type, @plan_types)
    |> validate_live_transport()
    |> validate_number(:position, greater_than_or_equal_to: 0)
    |> validate_number(:temperature, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 2.0)
    |> validate_number(:max_tokens, greater_than: 0)
    |> validate_length(:reasoning_effort, max: 32)
    |> foreign_key_constraint(:router_id)
    |> foreign_key_constraint(:provider_key_id)
    |> unique_constraint([:router_id, :position])
  end

  def live_transport_warning(provider, "gpt-live-1.2")
      when provider in ["openai", "openai-codex"], do: nil

  def live_transport_warning(provider, model)
      when provider in ["openai", "openai-codex"] and is_binary(model) do
    if String.starts_with?(String.trim(model), "gpt-live-") do
      "GPT-Live version unavailable. Choose gpt-live-1.2 on the Gemini Live bridge or gpt-realtime-2.1 for OpenAI Realtime."
    end
  end

  def live_transport_warning(_, _), do: nil

  defp validate_live_transport(changeset) do
    case live_transport_warning(get_field(changeset, :provider), get_field(changeset, :model)) do
      nil -> changeset
      warning -> add_error(changeset, :model, warning)
    end
  end

  def create_changeset(step, attrs, router_id, position) do
    step
    |> changeset(attrs)
    |> put_change(:router_id, router_id)
    |> put_change(:position, position)
    |> validate_required([:position, :router_id])
  end

  def providers, do: Registry.providers()
  def plan_types, do: @plan_types
  def reasoning_efforts, do: @reasoning_efforts

  def available_models(provider), do: Registry.available_models(provider)
end
