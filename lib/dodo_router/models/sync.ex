defmodule DodoRouter.Models.Sync do
  @moduledoc """
  Syncs chat and realtime model capabilities, limits and prices from models.dev v2.
  """

  require Logger
  import Ecto.Query

  alias DodoRouter.Models

  @models_dev_url "https://models.dev/experimental/v2.0/api.json"

  # Keys are models.dev provider ids, values are our adapter slugs.
  # models.dev keys Moonshot under "moonshotai" — a bare "moonshot" key
  # doesn't exist there and silently dropped every Kimi model.
  @provider_slug_map %{
    "elevenlabs" => "elevenlabs",
    "anthropic" => "anthropic",
    "openai" => "openai",
    "google" => "google",
    "groq" => "groq",
    "mistral" => "mistral",
    "xai" => "xai",
    "deepseek" => "deepseek",
    "cohere" => "cohere",
    "moonshotai" => "moonshot",
    "zai" => "zai",
    # models.dev keys Wafer under "wafer.ai" — the dot stays on their side;
    # our slug is the bare "wafer".
    "wafer.ai" => "wafer",
    # Coding-plan catalogs live under the provider-KEY slug so their model
    # ids/pricing don't collide with the provider's global entries
    "kimi-code-plan-global" => "moonshot_coding",
    "zai-coding-plan" => "zai_coding"
  }

  @doc """
  Maps a models.dev provider key to our adapter slug (nil = not synced).
  """
  def dodo_slug_for(models_dev_key), do: Map.get(@provider_slug_map, models_dev_key)

  @doc """
  Mapped models.dev keys absent from a fetched payload — a rename upstream
  would otherwise silently drop that provider's whole catalog.
  """
  def missing_upstream_keys(providers) when is_map(providers) do
    @provider_slug_map
    |> Map.keys()
    |> Enum.reject(&Map.has_key?(providers, &1))
  end

  @doc """
  Fetches the v2 catalog and upserts chat and realtime models for supported providers.
  Returns {:ok, count} or {:error, reason}.
  """
  def sync_from_models_dev(request_options \\ []) do
    case fetch_models(request_options) do
      {:ok, providers} ->
        case missing_upstream_keys(providers) do
          [] ->
            :ok

          missing ->
            Logger.warning(
              "models.dev no longer has provider key(s) #{inspect(missing)} — " <>
                "their catalogs will not sync (upstream rename?)"
            )
        end

        # One timestamp for the whole run, so "seen in the latest sync" is a
        # single comparable value rather than a spread of write times.
        seen_at = DateTime.utc_now()

        count =
          providers
          |> Enum.flat_map(&parse_provider_models/1)
          |> Enum.filter(&(&1 != nil))
          |> Enum.map(&Map.put(&1, :last_seen_at, seen_at))
          |> Enum.count(fn attrs ->
            case Models.upsert_model(attrs) do
              {:ok, _} ->
                true

              {:error, changeset} ->
                Logger.warning(
                  "Failed to upsert model #{inspect(attrs[:model_id])}: #{inspect(changeset.errors)}"
                )

                false
            end
          end)

        {:ok, mirrored} = mirror_subscription_catalogs()

        log_vanished(seen_at)

        {:ok, count + mirrored}

      {:error, reason} ->
        Logger.error("Failed to fetch model catalog: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Models we hold that this run did not see. Not deleted — their prices are
  # still needed by anything in flight, and an upstream hiccup must not
  # destroy a catalog — but named in the log, because a model disappearing
  # upstream is the only retirement notice we ever get.
  defp log_vanished(seen_at) do
    vanished =
      DodoRouter.Repo.all(
        from(m in DodoRouter.Models.Model,
          where: is_nil(m.last_seen_at) or m.last_seen_at < ^seen_at,
          select: {m.provider_slug, m.model_id}
        )
      )

    case vanished do
      [] ->
        :ok

      list ->
        Logger.info(
          "models.dev no longer lists #{length(list)} model(s) we hold; they will not be " <>
            "offered: #{Enum.map_join(Enum.take(list, 20), ", ", fn {p, m} -> "#{p}/#{m}" end)}"
        )
    end
  end

  # Subscription surfaces (Claude Pro/Max setup-tokens, ChatGPT-plan Codex)
  # have no models.dev entry. Mirror the platform catalog into them with
  # zeroed pricing — model ids/limits/capabilities stay synced upstream,
  # the pricing is ours: flat plan fee, no marginal per-token cost.
  @subscription_mirrors [
    {"anthropic", "anthropic_oauth"},
    {"openai", "openai-codex"}
  ]

  @mirrored_fields [
    # Carried from the source model, so a platform model that upstream
    # stopped listing is stale in its subscription mirror too. Without it
    # every mirrored row is unstamped, and unstamped means "always offer".
    :last_seen_at,
    :display_name,
    :max_input_tokens,
    :max_output_tokens,
    :supports_vision,
    :supports_audio_input,
    :supports_audio_output,
    :supports_function_calling,
    :supports_streaming,
    :supports_system_messages,
    :supports_response_schema,
    :supports_reasoning,
    :supports_prompt_caching,
    :reasoning_efforts,
    :metadata
  ]

  @doc """
  Upserts zero-priced copies of the relevant platform models under the
  subscription provider slugs. Runs as part of `sync_from_models_dev/0`.
  """
  def mirror_subscription_catalogs do
    count =
      Enum.reduce(@subscription_mirrors, 0, fn {source_slug, subscription_slug}, acc ->
        mirrored =
          source_slug
          |> Models.list_models_by_provider()
          |> Enum.filter(&mirrored_model?(subscription_slug, &1.model_id))
          |> Enum.count(fn model ->
            attrs =
              model
              |> Map.take(@mirrored_fields)
              |> Map.merge(%{
                provider_slug: subscription_slug,
                model_id: model.model_id,
                input_price_per_million: Decimal.new(0),
                output_price_per_million: Decimal.new(0),
                cache_read_price_per_million: Decimal.new(0),
                cache_write_price_per_million: Decimal.new(0)
              })

            match?({:ok, _}, Models.upsert_model(attrs))
          end)

        acc + mirrored
      end)

    {:ok, count}
  end

  defp mirrored_model?("anthropic_oauth", model_id), do: String.starts_with?(model_id, "claude")
  defp mirrored_model?("openai-codex", model_id), do: String.contains?(model_id, "codex")
  defp mirrored_model?(_subscription_slug, _model_id), do: false

  defp fetch_models(request_options) do
    options = Keyword.put_new(request_options, :receive_timeout, 30_000)

    case Req.get(@models_dev_url, options) do
      {:ok, %{status: 200, body: body}} when is_map(body) and map_size(body) > 0 ->
        {:ok, body}

      {:ok, %{status: 200}} ->
        {:error, {@models_dev_url, :invalid_catalog}}

      {:ok, %{status: status}} ->
        {:error, {@models_dev_url, {:http_error, status}}}

      {:error, reason} ->
        {:error, {@models_dev_url, reason}}
    end
  end

  defp parse_provider_models({provider_key, provider_data}) do
    for slug <- List.wrap(dodo_slug_for(provider_key)),
        {id, %{"type" => type} = model} <- provider_data["models"] || %{},
        type in ["chat", "realtime"] do
      parse_model(slug, id, model)
    end
  end

  @doc false
  def parse_model(provider_slug, model_id, data) do
    cost = data["cost"] || %{}
    limit = data["limit"] || %{}

    modalities =
      Map.new(data["modalities"] || %{}, fn {direction, formats} ->
        {direction, Enum.uniq(Enum.map(formats, &modality/1))}
      end)

    caps = data["capabilities"] || %{}
    text_input = token_rate(cost, "text", "input")
    cache = text_input["cache"] || %{}

    %{
      provider_slug: provider_slug,
      model_id: model_id,
      display_name: data["name"] || model_id,
      max_input_tokens: limit["context"],
      max_output_tokens: limit["output"],
      input_price_per_million: to_decimal(text_input["price"]),
      output_price_per_million: to_decimal(token_rate(cost, "text", "output")["price"]),
      audio_input_price_per_million: to_decimal(token_rate(cost, "audio", "input")["price"]),
      audio_output_price_per_million: to_decimal(token_rate(cost, "audio", "output")["price"]),
      cache_read_price_per_million: to_decimal(cache["read"]),
      cache_write_price_per_million: to_decimal(default_write_rate(cache["write"])),
      supports_vision: "image" in (modalities["input"] || []),
      supports_audio_input: "audio" in (modalities["input"] || []),
      supports_audio_output: "audio" in (modalities["output"] || []),
      # Keep the published directions as evidence for routing. Older catalog
      # rows default both booleans to false even when a direction was unknown.
      metadata: %{"modalities" => modalities},
      supports_function_calling: get_in(caps, ["tools", "supported"]) == true,
      supports_streaming: true,
      supports_system_messages: true,
      supports_reasoning: get_in(caps, ["reasoning", "supported"]) == true,
      supports_response_schema: caps["structured_output"] == true,
      supports_prompt_caching:
        caps["cache"] == true or is_map(caps["cache"]) or map_size(cache) > 0,
      reasoning_efforts: get_in(caps, ["reasoning", "effort"]) || []
    }
  end

  defp modality("application/pdf"), do: "pdf"
  defp modality(mime), do: mime |> String.split("/", parts: 2) |> hd()

  # A v2 rate with no unit is denominated in USD per million tokens. The
  # model schema cannot store prices quoted per minute, image, or character.
  defp token_rate(cost, kind, direction) do
    rate = get_in(cost, [kind, direction]) || %{}
    if rate["unit"] in [nil, "token"], do: rate, else: %{}
  end

  # The catalog retains TTL-specific write prices. Our single cache-write
  # column represents the shortest published TTL, as in the v1 projection.
  defp default_write_rate(rates) when is_map(rates) do
    Enum.find_value(~w(5m 30m 1h 12h), &rates[&1])
  end

  defp default_write_rate(rate), do: rate

  defp to_decimal(nil), do: nil
  defp to_decimal(number) when is_number(number), do: Decimal.new("#{number}")

  defp to_decimal(string) when is_binary(string) do
    case Decimal.parse(string) do
      {decimal, ""} -> decimal
      _ -> nil
    end
  end
end
