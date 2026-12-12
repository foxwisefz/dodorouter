defmodule DodoRouter.Logs.SessionInsights do
  @moduledoc "Bounded display data for a session. Never sends the conversation to a model."
  alias DodoRouter.{Accounts.Scope, Repo}
  alias DodoRouter.Logs.RequestLog
  import Ecto.Query

  # Fetch only the first request for a local title. Never persist a prompt in the
  # session name, page title, navigation, API response or browser storage.
  def title(%Scope{user: user}, %{user_id: owner} = router, session_id) when owner == user.id do
    log =
      Repo.one(
        from l in RequestLog,
          where: l.router_id == ^router.id and l.session_id == ^session_id,
          order_by: [asc: l.inserted_at, asc: l.id],
          limit: 1,
          select: %{
            request_body: l.request_body,
            response_body: l.response_body,
            call_type: l.call_type
          }
      )

    with text when is_binary(text) <- log && prompt(log) do
      text
      |> String.split("\n", parts: 2)
      |> hd()
      |> String.replace(~r/\s+/u, " ")
      |> String.slice(0, 64)
    end
  end

  def prompt(log) do
    request = decode(log.request_body)
    value = request["messages"] || request["contents"] || request["input"]

    cond do
      is_binary(value) ->
        clean(value)

      is_list(value) ->
        value
        |> Enum.reverse()
        |> Enum.find_value(fn
          %{"role" => "user"} = item -> text(item["content"] || item["parts"])
          %{"type" => "input_text", "text" => line} -> clean(line)
          _ -> nil
        end)

      log.call_type == "realtime" ->
        transcript(decode(log.response_body), "input")

      true ->
        clean(request["prompt"])
    end
  end

  def response(log) do
    body = decode(log.response_body)

    case body do
      %{"choices" => [first | _]} when is_map(first) ->
        text(first["message"] || first["delta"] || first["text"])

      %{"candidates" => [%{"content" => content} | _]} ->
        text(content)

      _ ->
        text(body["content"] || body["output"] || body["output_text"]) ||
          transcript(body, "output")
    end
  end

  defp transcript(%{"transcript" => transcript}, key) when is_map(transcript),
    do: clean(transcript[key])

  defp transcript(_, _), do: nil

  defp text(list) when is_list(list),
    do: list |> Enum.map(&text/1) |> Enum.reject(&is_nil/1) |> Enum.join(" ") |> clean()

  defp text(%{"thought" => true}), do: nil

  defp text(%{"type" => type}) when type not in ["text", "message", "output_text", "input_text"],
    do: nil

  defp text(%{} = part),
    do: text(part["text"] || part["parts"] || part["content"]) || tool_name(part["tool_calls"])

  defp text(value), do: clean(value)

  defp tool_name([%{"function" => %{"name" => name}} | _]) when is_binary(name),
    do: "Tool call · " <> name

  defp tool_name(_), do: nil

  defp clean(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean(_), do: nil

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  # The elapsed time includes any client and transport delay. Parallel calls
  # must never be paired by position, or added to produce a total.
  def waits(%{call_type: "realtime"} = log) do
    case decode(log.response_body)["timeline"] do
      events when is_list(events) ->
        {_, pairs} =
          Enum.reduce(events, {%{}, []}, fn
            %{"id" => id, "type" => "tool_call", "name" => name, "offset_ms" => ms}, {open, pairs}
            when is_binary(id) and id != "" and is_binary(name) and is_number(ms) ->
              {Map.put(open, id, {name, ms}), pairs}

            %{"type" => "tool_response", "id" => id, "offset_ms" => ms}, {open, pairs}
            when is_number(ms) ->
              case Map.pop(open, id) do
                {{name, start}, rest} when start <= ms ->
                  {rest, [%{id: log.id, name: name, ms: ms - start} | pairs]}

                {_, rest} ->
                  {rest, pairs}
              end

            _, acc ->
              acc
          end)

        pairs

      _ ->
        []
    end
  end

  def waits(_), do: []

  # At most 100 columns, regardless of session length. For each metric link
  # to the actual peak request, not an arbitrary representative of a group.
  def overview(%Scope{user: user}, router, session_id) do
    result =
      Repo.query!(
        """
        WITH numbered AS (
          SELECT l.id, l.estimated_cost_usd AS cost, l.prompt_tokens AS context,
                 l.latency_ms AS latency, l.cache_read_tokens AS cache, l.status,
                 row_number() OVER w AS idx, ntile(100) OVER w AS bucket
            FROM request_logs l JOIN routers r ON r.id=l.router_id
           WHERE r.user_id=$1 AND l.router_id=$2 AND l.session_id=$3
          WINDOW w AS (ORDER BY l.inserted_at,l.id)
        )
        SELECT DISTINCT ON (bucket,metric) bucket,metric,idx,id::text,value,status
        FROM numbered CROSS JOIN LATERAL (VALUES ('cost',cost::float8),('context',context::float8),
                       ('latency',latency::float8),('cache',cache::float8)) v(metric,value)
        ORDER BY bucket, metric, value DESC NULLS LAST, idx
        """,
        [Ecto.UUID.dump!(user.id), Ecto.UUID.dump!(router.id), session_id]
      )

    result.rows
    |> Enum.group_by(fn [_, metric | _] -> metric end, fn [_, _, index, id, value, status] ->
      %{index: index, id: id, value: value, status: status}
    end)
  end
end
