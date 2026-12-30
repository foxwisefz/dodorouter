defmodule DodoRouter.Proxy.VoiceDiagnostics do
  @moduledoc """
  Content-free failure evidence for realtime attempts. Only fixed vocabulary
  and bounded numeric statuses may cross into log metadata.
  """

  @codes ~w(invalid_request_error server_error model_not_found invalid_api_key
    authentication_error permission_denied insufficient_quota rate_limit_exceeded
    rate_limit_error invalid_model unsupported_model invalid_value invalid_parameter
    unknown_parameter missing_required_parameter session_expired session_timeout
    context_length_exceeded internal_server_error service_unavailable
    INVALID_ARGUMENT FAILED_PRECONDITION UNAUTHENTICATED PERMISSION_DENIED
    NOT_FOUND RESOURCE_EXHAUSTED DEADLINE_EXCEEDED INTERNAL UNAVAILABLE CANCELLED)
  @stages ~w(connect upgrade setup_write provider_ack active_session shutdown)
  @outcomes ~w(completed cancelled unconfirmed error timeout)
  @reasons ~w(missing_key connection_failed upgrade_failed http_rejected write_failed
    read_failed timeout provider_closed provider_error delegation_failed invalid_frame)

  def failure(stage, reason) when stage in @stages and reason in @reasons,
    do: %{"stage" => stage, "reason" => reason}

  def connection({:http, status}) when status in 200..599,
    do: Map.put(failure("upgrade", "http_rejected"), "http_status", status)

  def connection(:upgrade_failed), do: failure("upgrade", "upgrade_failed")
  def connection(:missing_key), do: failure("connect", "missing_key")

  def connection(%{"stage" => stage, "reason" => reason} = failure)
      when stage in @stages and reason in @reasons, do: safe_fields(failure)

  def connection(_), do: failure("connect", "connection_failed")

  def closed(stage, code) do
    failure = failure(stage, "provider_closed")
    if code in 1000..4999, do: Map.put(failure, "close_code", code), else: failure
  end

  def event(stage, %{"type" => "response.event", "event" => nested}) when is_map(nested) do
    error =
      case nested do
        %{"response" => %{"error" => error}} -> error
        _ -> nested["error"]
      end

    with_code(failure(stage, "delegation_failed"), error)
  end

  def event(stage, %{"error" => error}), do: with_code(failure(stage, "provider_error"), error)

  def event(stage, %{"type" => "error"} = event),
    do: with_code(failure(stage, "provider_error"), event)

  def event(stage, %{"event_type" => "error"} = event),
    do: with_code(failure(stage, "provider_error"), event)

  def event(stage, _), do: failure(stage, "invalid_frame")

  defp with_code(failure, error) when is_map(error) do
    case Enum.find([error["code"], error["status"], error["type"]], &(&1 in @codes)) do
      nil -> failure
      code -> Map.put(failure, "provider_code", code)
    end
  end

  defp with_code(failure, _), do: failure

  def stage(%{end_deadline: _}), do: "shutdown"
  def stage(_), do: "active_session"

  # Never return raw attempts (headers, endpoints, or provider key labels)
  # to metadata-only callers, even for records written by an older release.
  def summary(%{call_type: "realtime", attempted_steps: [_ | _] = attempts}) do
    failures =
      for {%{"voice_failure" => %{"stage" => stage, "reason" => reason} = f}, index} <-
            Enum.with_index(attempts, 1),
          stage in @stages,
          reason in @reasons do
        Map.put(safe_fields(f), "attempt", index)
      end

    last = List.last(attempts)
    outcome = last["voice_outcome"]
    usage = last["voice_usage"]

    if failures != [] or outcome in @outcomes do
      %{
        failures: failures,
        outcome: if(outcome in @outcomes, do: outcome),
        usage: if(usage in ~w(final provisional unavailable), do: usage)
      }
    end
  end

  def summary(_), do: nil

  defp safe_fields(f) do
    failure(f["stage"], f["reason"])
    |> maybe_put("provider_code", f["provider_code"], @codes)
    |> maybe_put("close_code", f["close_code"], 1000..4999)
    |> maybe_put("http_status", f["http_status"], 200..599)
  end

  defp maybe_put(map, key, value, allowed),
    do: if(value in allowed, do: Map.put(map, key, value), else: map)
end
