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
  @provider_values @codes ++
                     [
                       400,
                       401,
                       403,
                       404,
                       408,
                       409,
                       412,
                       413,
                       415,
                       422,
                       429,
                       500,
                       501,
                       502,
                       503,
                       504
                     ]
  @provider_codes ["credit_balance_exhausted" | @provider_values]

  # Only protocol field names emitted by Live setup, never application-defined
  # tool names, schema properties, array indexes, or substrings of messages.
  @session_fields ~w(type model store instructions output_modalities tools tool_choice
    delegation delegation.type delegation.responses delegation.responses.model
    delegation.responses.tools delegation.responses.tool_choice delegation.responses.instructions
    audio audio.format audio.format.type audio.format.rate audio.input audio.input.format
    audio.input.format.type audio.input.format.rate audio.input.transcription
    audio.input.transcription.model audio.input.turn_detection audio.input.turn_detection.type
    audio.input.turn_detection.create_response audio.input.turn_detection.interrupt_response
    audio.input.turn_detection.prefix_padding_ms audio.input.turn_detection.silence_duration_ms
    audio.output audio.output.format audio.output.format.type audio.output.format.rate
    audio.output.voice)
  @params ["session" | @session_fields] ++ Enum.map(@session_fields, &("session." <> &1))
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

    with_provider_error(failure(stage, "delegation_failed"), error)
  end

  def event(stage, %{"error" => error}),
    do: with_provider_error(failure(stage, "provider_error"), error)

  def event(stage, %{"type" => "error"} = event),
    do: with_provider_error(failure(stage, "provider_error"), event)

  def event(stage, %{"event_type" => "error"} = event),
    do: with_provider_error(failure(stage, "provider_error"), event)

  def event(stage, _), do: failure(stage, "invalid_frame")

  defp with_provider_error(failure, error) when is_map(error) do
    failure
    |> provider_fields(error["code"], error["type"], error["status"], error["param"])
    |> Map.put("provider_code_state", code_state(error["code"]))
  end

  defp with_provider_error(failure, _), do: failure

  defp code_state(nil), do: "absent"
  defp code_state(code) when code in @provider_codes, do: "reported"
  defp code_state(_), do: "unlisted"

  defp provider_fields(map, code, type, status, param) do
    map
    |> maybe_put("provider_code", code, @provider_codes)
    |> maybe_put("provider_type", type, @codes)
    |> maybe_put("provider_status", status, @provider_values)
    |> maybe_put("provider_param", param, @params)
  end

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
    |> provider_fields(
      f["provider_code"],
      f["provider_type"],
      f["provider_status"],
      f["provider_param"]
    )
    |> stored_code_state(f["provider_code_state"])
    |> maybe_put("close_code", f["close_code"], 1000..4999)
    |> maybe_put("http_status", f["http_status"], 200..599)
  end

  # v0.1.194 chose the first recognized code, status or type. Preserve the
  # historical field for compatibility, without guessing which one it was.
  defp stored_code_state(%{"provider_code" => _} = fields, state),
    do:
      Map.put(
        fields,
        "provider_code_state",
        if(state == "reported", do: "reported", else: "legacy")
      )

  defp stored_code_state(fields, state),
    do: maybe_put(fields, "provider_code_state", state, ~w(absent unlisted))

  defp maybe_put(map, key, value, allowed),
    do: if(value in allowed, do: Map.put(map, key, value), else: map)
end
