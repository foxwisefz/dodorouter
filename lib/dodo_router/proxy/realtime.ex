defmodule DodoRouter.Proxy.Realtime do
  @moduledoc "Selects configured speech-to-speech models for an OpenAI Realtime WebSocket."

  alias DodoRouter.{Providers, Routers}
  alias DodoRouter.Proxy.{Adapter, Fidelity, RealtimeConnection}

  @endpoint "wss://api.openai.com/v1/realtime"
  # The audio modality also covers Chat Completions, transcription and translation
  # models. Those models cannot serve a speech-to-speech Realtime session.
  @model ~r/\Agpt-(?:realtime(?:-(?:mini|\d)[\w.-]*)?|4o(?:-mini)?-realtime-preview(?:-[\d-]+)?)\z/

  def steps(router) do
    router
    |> Routers.list_routing_steps()
    |> Enum.filter(fn
      %{
        provider: "openai",
        provider_key: %{provider_slug: "openai", user_id: owner},
        model: model
      } ->
        owner == router.user_id and Regex.match?(@model, model)

      _ ->
        false
    end)
  end

  def connect(steps, client_headers, dial \\ &RealtimeConnection.connect/2) do
    endpoint = Application.get_env(:dodo_router, :openai_realtime_url, @endpoint)

    Enum.reduce_while(steps, {:error, []}, fn step, {:error, previous} ->
      started = System.monotonic_time(:millisecond)
      url = endpoint <> "?" <> URI.encode_query(%{"model" => step.model})
      Fidelity.reset()

      result =
        case Providers.resolve_api_key(step.provider_key) do
          api_key when is_binary(api_key) and api_key != "" ->
            headers =
              Adapter.build_forwarded_headers(client_headers, [
                {"authorization", "Bearer " <> api_key}
              ])

            dial.(url, headers)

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
