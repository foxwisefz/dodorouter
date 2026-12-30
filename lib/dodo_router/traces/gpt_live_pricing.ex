defmodule DodoRouter.Traces.GPTLivePricing do
  @moduledoc "Reconstructs missing GPT-Live estimates without modifying historical request logs."
  import Ecto.Query
  alias DodoRouter.Models.{AudioCost, Model}
  alias DodoRouter.Repo

  def price(logs) do
    turns =
      for %{
            call_type: "realtime",
            final_model: "gpt-live-1.2",
            body: %{"usage" => %{"seconds" => seconds} = usage}
          } = log <- logs,
          is_number(seconds) and seconds >= 0,
          do: {log, usage}

    rates = rates(turns)

    priced =
      Map.new(turns, fn {log, usage} ->
        parts = AudioCost.gpt_live_parts(usage, rates[usage["backend"]])
        # Persisted prices win even if a catalog entry has changed or disappeared.
        parts =
          if log.cost do
            delegation = Decimal.max(0, Decimal.sub(log.cost, Decimal.round(parts.audio, 8)))
            %{parts | delegation: delegation, total: log.cost}
          else
            parts
          end

        {log.id, parts}
      end)

    other =
      for %{id: id, cost: cost} <- logs, not is_map_key(priced, id) and cost != nil, do: cost

    logs =
      Enum.map(logs, fn log ->
        case priced[log.id] do
          nil -> log
          %{total: total} -> %{log | cost: total, list_cost: log.list_cost || total}
        end
      end)

    {logs, summary(turns, Map.values(priced), other)}
  end

  defp rates(turns) do
    ids =
      for {%{cost: nil}, %{"backend" => id, "backend_tokens" => tokens}} <- turns,
          is_binary(id) and is_map(tokens) and map_size(tokens) > 0,
          uniq: true,
          do: id

    if ids == [] do
      %{}
    else
      Repo.all(from m in Model, where: m.provider_slug == "openai" and m.model_id in ^ids)
      |> Map.new(&{&1.model_id, &1})
    end
  end

  defp summary([], [], _), do: {nil, nil}

  defp summary(turns, parts, other) do
    usage = Enum.map(turns, &elem(&1, 1))
    unpriced = Enum.filter(parts, &is_nil(&1.total))
    backend = for %{"backend" => id} <- usage, is_binary(id), uniq: true, do: id
    delegation = for %{delegation: cost} <- parts, cost != nil, do: cost

    summary = %{
      seconds: Enum.sum(Enum.map(usage, & &1["seconds"])),
      audio_usd: parts |> Enum.map(& &1.audio) |> sum() |> Decimal.to_float(),
      delegation_usd:
        if(unpriced == [] or Enum.any?(delegation, &Decimal.positive?/1),
          do: Decimal.to_float(sum(delegation))
        ),
      delegation_incomplete: unpriced != [],
      backends: backend,
      other_usd: if(other != [], do: Decimal.to_float(sum(other))),
      input_tokens: count(usage, "input_tokens"),
      output_tokens: count(usage, "output_tokens"),
      provisional: provisional?(turns)
    }

    # Include known audio exactly once even when a delegation rate is missing.
    partial = if unpriced != [], do: sum(Enum.map(unpriced, & &1.audio))
    {summary, partial}
  end

  defp count(usage, key) do
    Enum.sum(for %{"backend_tokens" => %{^key => n}} <- usage, is_integer(n) and n >= 0, do: n)
  end

  defp sum(costs), do: Enum.reduce(costs, Decimal.new(0), &Decimal.add/2)

  # Each receipt finalizes earlier incremental rows on its own connection.
  # Older rows only identify the router, so retain any unconfirmed close.
  defp provisional?(turns) do
    turns
    |> Enum.group_by(fn {log, u} -> {log.router_id, u["connection_id"]} end, &elem(&1, 1))
    |> Enum.any?(fn {_, group} ->
      List.last(group)["finalized"] != true or
        Enum.any?(group, &(&1["boundary"] == "socket_close" and &1["finalized"] != true))
    end)
  end
end
