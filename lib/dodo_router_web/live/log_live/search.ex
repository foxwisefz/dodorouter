defmodule DodoRouterWeb.LogLive.Search do
  @moduledoc false

  @fields ~w(recording_id request_id session_id provider model from to before)

  def parse(params) do
    for {key, value} <- Map.take(params, @fields),
        is_binary(value),
        value = String.trim(value),
        value != "",
        into: %{},
        do: {key, value}
  end

  def cursor({id, time}), do: DateTime.to_iso8601(time) <> "/" <> id

  def before(%{"before" => encoded}) do
    with [iso, key] <- String.split(encoded, "/", parts: 2),
         %DateTime{} = time <- parse_time(iso),
         {:ok, id} <- Ecto.UUID.cast(key) do
      {time, id}
    else
      _ -> nil
    end
  end

  def before(_), do: nil

  def parse_time(nil), do: nil

  def parse_time(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> date
      _ -> nil
    end
  end

  def options(search) do
    [
      recording_id: search["recording_id"],
      request_id: search["request_id"],
      session_id: search["session_id"],
      provider: search["provider"],
      model: search["model"],
      before: before(search)
    ]
  end

  def matches?(log, search) do
    is_nil(search["before"]) and
      matches_value?(Map.get(log, :recording_id), search["recording_id"]) and
      matches_value?(log.request_id, search["request_id"]) and
      matches_value?(Map.get(log, :session_id), search["session_id"]) and
      matches_value?(Map.get(log, :final_provider), search["provider"]) and
      matches_value?(Map.get(log, :final_model), search["model"]) and
      before_end?(log.inserted_at, parse_time(search["to"]))
  end

  defp matches_value?(_, nil), do: true
  defp matches_value?(value, target), do: value == target
  defp before_end?(_, nil), do: true
  defp before_end?(time, ending), do: DateTime.before?(time, ending)

  def failure(%{status: status} = log) when status in ~w(error fallback) do
    steps = log.attempted_steps || []
    failed = Enum.find(steps, &(&1["status"] == "error")) || %{}
    code = failed["http_status"] || if(status == "error", do: log.http_status)

    reason =
      case {failed["error"], code} do
        {"timeout", _} -> "Timed out"
        {"context_length_exceeded", _} -> "Context limit exceeded"
        {"rate_limited", _} -> "Rate limited"
        {"auth_error", _} -> "Authentication failed"
        {"exception", _} -> "Internal proxy exception"
        {_, 429} -> "Rate limited"
        {_, 401} -> "Authentication failed"
        {_, 403} -> "Access denied"
        {_, 400} -> "Invalid request"
        {_, 503} -> "Service unavailable"
        {_, 504} -> "Gateway timed out"
        _ -> nil
      end

    [failed["provider"], if(is_integer(code) && code >= 400, do: "HTTP #{code}"), reason]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  def failure(_), do: ""
end
