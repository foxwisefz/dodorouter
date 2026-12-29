defmodule DodoRouter.Proxy.Realtime do
  @moduledoc "Selects configured speech-to-speech models for native OpenAI and Gemini WebSockets."

  alias DodoRouter.{OpenAICodexOAuth, Providers, Routers}
  alias DodoRouter.Proxy.{Adapter, Fidelity, RealtimeConnection}

  @openai_endpoint "wss://api.openai.com/v1/realtime"
  @gemini_endpoint "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  # The audio modality also covers Chat Completions, transcription and translation
  # models. Those models cannot serve a speech-to-speech Realtime session.
  @openai_model ~r/\Agpt-(?:realtime(?:-(?:mini|\d)[\w.-]*)?|4o(?:-mini)?-realtime-preview(?:-[\d-]+)?)\z/
  @gemini_model ~r/\Agemini-(?:[\w.-]+-)?(?:live|native-audio)(?:-[\w.-]+)?\z/

  # The Codex text adapter expects encoded credentials. Realtime takes only
  # the current bearer, including when the OAuth helper refreshes it.
  def bearer(%{provider_slug: "openai-codex"} = key) do
    raw = Providers.get_raw_api_key(key)

    with {:ok, %{"access" => access}} when is_binary(access) and access != "" <-
           OpenAICodexOAuth.decode_credentials(raw),
         {:ok, token, _} when is_binary(token) and token != "" <-
           OpenAICodexOAuth.ensure_access_token(key, raw) do
      token
    else
      _ -> {:error, "Reconnect the Codex account before using Realtime voice."}
    end
  end

  def bearer(key), do: Providers.resolve_api_key(key)

  # Keep the actual credential slug on attempts. Usage, catalog pricing and
  # late transcript updates are keyed by the serving protocol provider.
  def serving_provider("openai-codex"), do: "openai"
  def serving_provider(slug), do: slug

  @doc "Native voice protocol available for this provider key slug and model, or nil."
  def protocol(provider, "gpt-live-1.2") when provider in ["openai", "openai-codex"],
    do: :gpt_live

  def protocol("openai-codex", model), do: protocol("openai", model)

  def protocol("openai", model) when is_binary(model),
    do: if(Regex.match?(@openai_model, model), do: :openai)

  def protocol("google", "gemini-live-duplex-1"), do: :duplex

  def protocol("google", model) when is_binary(model),
    do: if(Regex.match?(@gemini_model, model), do: :gemini)

  def protocol(_key_slug, _model), do: nil

  def playground_protocol(provider, model) do
    case protocol(provider, model) do
      family when family in [:gpt_live, :duplex] -> :gemini
      other -> other
    end
  end

  def steps(router, requested_protocol \\ :openai) do
    router
    |> Routers.list_routing_steps()
    |> Enum.filter(fn
      %{
        provider: provider,
        provider_key: %{provider_slug: provider, user_id: owner},
        model: model
      } ->
        family = protocol(provider, model)

        owner == router.user_id and
          (family == requested_protocol or
             (requested_protocol == :gemini and family in [:openai, :gpt_live, :duplex]))

      _ ->
        false
    end)
  end

  def connect(steps, client_headers, dial \\ &RealtimeConnection.connect/2) do
    endpoint = Application.get_env(:dodo_router, :openai_realtime_url, @openai_endpoint)

    connect_steps(
      steps,
      fn step -> endpoint <> "?" <> URI.encode_query(%{"model" => step.model}) end,
      fn _step, url, api_key ->
        headers =
          Adapter.build_forwarded_headers(client_headers, [
            {"authorization", "Bearer " <> api_key}
          ])

        dial.(url, headers)
      end
    )
  end

  def connect_bridge(steps, headers, dial) do
    live =
      Application.get_env(:dodo_router, :gpt_live_url, "wss://api.openai.com/v1/live/sessions")

    realtime = Application.get_env(:dodo_router, :openai_realtime_url, @openai_endpoint)

    connect_steps(
      steps,
      fn step ->
        case protocol(step.provider, step.model) do
          :duplex ->
            Application.get_env(
              :dodo_router,
              :duplex_url,
              "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
            )

          :gpt_live ->
            live

          :openai ->
            realtime <> "?" <> URI.encode_query(%{"model" => step.model})
        end
      end,
      fn step, url, token ->
        auth = [{"authorization", "Bearer " <> token}]

        case protocol(step.provider, step.model) do
          :duplex -> dial.(:duplex, url, [{"x-goog-api-key", token}])
          :gpt_live -> dial.(:gpt_live, url, auth)
          :openai -> dial.(:openai, url, Adapter.build_forwarded_headers(headers, auth))
        end
      end
    )
  end

  def connect_gemini(steps, client_headers, target, setup) do
    endpoint = Application.get_env(:dodo_router, :gemini_live_url, @gemini_endpoint)

    steps
    |> resume_steps(target)
    |> connect_steps(fn _step -> endpoint end, fn step, url, api_key ->
      headers = Adapter.build_forwarded_headers(client_headers, [{"x-goog-api-key", api_key}])

      with {:ok, conn} <- RealtimeConnection.connect(url, headers),
           {:ok, upstream, frames} <- setup.(conn, step.model) do
        {:ok, {upstream, frames}}
      end
    end)
  end

  defp resume_steps(steps, nil), do: steps

  defp resume_steps(steps, %{model: model, provider_key_id: id}),
    do: Enum.filter(steps, &(&1.model == model and &1.provider_key_id == id))

  defp connect_steps(steps, endpoint_for, connect) do
    Enum.reduce_while(steps, {:error, []}, fn step, {:error, previous} ->
      started = System.monotonic_time(:millisecond)
      url = endpoint_for.(step)
      Fidelity.reset()

      result =
        case bearer(step.provider_key) do
          api_key when is_binary(api_key) and api_key != "" ->
            connect.(step, url, api_key)

          _ ->
            {:error, :missing_key}
        end

      fidelity = Fidelity.take()

      attempt = %{
        step_id: step.id,
        position: step.position,
        provider: step.provider,
        model: step.model,
        endpoint: url,
        provider_key_id: step.provider_key_id,
        provider_key_label: step.provider_key.label,
        provider_key_slug: step.provider_key.provider_slug,
        latency_ms: System.monotonic_time(:millisecond) - started,
        fidelity_changes: fidelity.changes
      }

      case result do
        {:ok, connection} ->
          attempts = previous ++ [Map.put(attempt, :status, "success")]
          {:halt, {:ok, connection, step, attempts}}

        {:error, reason} when reason in [:backend_required, :unsupported_setup] ->
          {:halt, {:error, reason}}

        {:error, reason} ->
          failed =
            Map.merge(attempt, %{
              status: "error",
              error: "realtime_connection_failed",
              http_status: http_status(reason)
            })

          {:cont, {:error, previous ++ [failed]}}
      end
    end)
  end

  defp http_status({:http, status}), do: status
  defp http_status(_), do: nil
end
