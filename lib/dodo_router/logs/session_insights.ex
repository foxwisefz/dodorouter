defmodule DodoRouter.Logs.SessionInsights do
  @moduledoc "Bounded display data for a session. Never sends the conversation to a model."
  alias DodoRouter.{Accounts.Scope, Repo}
  alias DodoRouter.Logs.{CacheRegression, RequestLog, VoiceClip}
  import Ecto.Query

  # Keep display text out of the shared list_sessions query used by MCP.
  # Reuse the chronological cache scan for activity, model and error counts.
  def overviews(%Scope{user: user}, %{user_id: owner} = router, session_ids, previews?)
      when owner == user.id do
    groups =
      from(l in RequestLog,
        as: :turn,
        where: l.router_id == ^router.id and l.session_id in ^session_ids,
        order_by: [asc: l.inserted_at, asc: l.id],
        select: %{
          id: l.id,
          session_id: l.session_id,
          inserted_at: l.inserted_at,
          status: l.status,
          prompt_tokens: l.prompt_tokens,
          cache_read_tokens: l.cache_read_tokens,
          cache_write_tokens: l.cache_write_tokens,
          final_provider: l.final_provider,
          final_model: l.final_model,
          call_type: l.call_type,
          end_user_id: l.end_user_id,
          audio: exists(from c in VoiceClip, where: c.log_id == parent_as(:turn).id, select: 1)
        }
      )
      |> Repo.all()
      |> Enum.group_by(& &1.session_id)

    excerpts = if previews?, do: excerpts([router.id], groups), else: %{}

    Map.new(groups, fn {id, logs} ->
      latest = List.last(logs)

      {id,
       %{
         preview: excerpts[id],
         model: latest.final_model,
         caller: latest.end_user_id,
         type: latest.call_type,
         audio?: Enum.any?(logs, & &1.audio),
         errors: Enum.count(logs, &(&1.status == "error")),
         span: DateTime.diff(latest.inserted_at, hd(logs).inserted_at),
         regressed?: match?({:regressed, _}, CacheRegression.classify(logs))
       }}
    end)
  end

  # Same excerpt policy across routers. Rank IDs first so only four bodies
  # per displayed conversation can cross the database boundary.
  def conversation_previews(%Scope{user: user}, session_ids, ids \\ :all) do
    routers =
      Repo.all(from r in DodoRouter.Routers.Router, where: r.user_id == ^user.id, select: r.id)

    routers = if ids == :all, do: routers, else: Enum.filter(routers, &(&1 in ids))

    ranked =
      from l in RequestLog,
        where: l.router_id in ^routers and l.session_id in ^session_ids,
        select: %{
          id: l.id,
          session_id: l.session_id,
          position:
            over(row_number(),
              partition_by: l.session_id,
              order_by: [asc: l.inserted_at, asc: l.id]
            ),
          total: over(count(), partition_by: l.session_id)
        }

    groups =
      from(l in subquery(ranked),
        where: l.position <= 3 or l.position == l.total,
        order_by: l.position
      )
      |> Repo.all()
      |> Enum.group_by(& &1.session_id)

    excerpts(routers, groups)
  end

  # Sample the opening turns (a greeting may come first) and the latest one.
  # Only fetch the side used for the excerpt. Skip oversized or malformed JSON.
  defp excerpts(router_ids, groups) do
    ids =
      Enum.flat_map(groups, fn {_, logs} ->
        Enum.map(Enum.take(logs, 3) ++ [List.last(logs)], & &1.id)
      end)

    from(l in RequestLog,
      where: l.router_id in ^router_ids and l.id in ^ids,
      order_by: [asc: l.inserted_at, asc: l.id],
      select: %{
        session_id: l.session_id,
        call_type: l.call_type,
        final_provider: l.final_provider,
        request_body:
          fragment(
            "CASE WHEN ? IS DISTINCT FROM 'realtime' AND octet_length(?) <= 131072 THEN ? END",
            l.call_type,
            l.request_body,
            l.request_body
          ),
        response_body:
          fragment(
            "CASE WHEN ? = 'realtime' AND octet_length(?) <= 393216 THEN ? END",
            l.call_type,
            l.response_body,
            l.response_body
          )
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.session_id)
    |> Map.new(fn {id, logs} ->
      inputs = logs |> Enum.map(&prompt/1) |> Enum.reject(&is_nil/1)

      text =
        Enum.find(inputs, &(String.length(&1) >= 16)) || List.first(inputs) ||
          Enum.find_value(logs, &spoken_reply/1)

      {id,
       text && text |> String.slice(0, 160) |> String.replace(~r/\s+/u, " ") |> :binary.copy()}
    end)
  end

  defp spoken_reply(%{call_type: "realtime"} = log) do
    if reply = transcript(decode(log.response_body), "output") do
      speaker = if log.final_provider == "google", do: "Gemini", else: "Assistant"
      speaker <> " · " <> reply
    end
  end

  defp spoken_reply(_), do: nil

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
