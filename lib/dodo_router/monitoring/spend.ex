defmodule DodoRouter.Monitoring.Spend do
  @moduledoc """
  Aggregate spend comparisons for the dashboard. Currency is stored as
  decimal. These descriptive estimates operate on grouped values in USD.
  """
  import Ecto.Query
  alias DodoRouter.Models.Model
  alias DodoRouter.Repo

  # Normalize cache-inclusive and cache-exclusive providers per request,
  # matching Usage.total_input_tokens/3 before grouping.
  def models(periods, start) do
    grouped =
      from(l in periods,
        group_by: [l.final_provider, l.final_model, selected_as(:current)],
        select: %{
          model: l.final_model,
          provider: l.final_provider,
          current: selected_as(l.inserted_at >= ^start, :current),
          total_requests: count(),
          total_tokens: sum(l.total_tokens),
          priced: count(l.estimated_cost_usd),
          listed: count(l.list_cost_usd),
          cost_usd: sum(l.estimated_cost_usd),
          list_cost_usd: sum(l.list_cost_usd),
          metered:
            filter(count(), l.list_cost_usd == l.estimated_cost_usd and l.estimated_cost_usd > 0),
          documented:
            filter(
              count(),
              not is_nil(l.prompt_tokens) and not is_nil(l.completion_tokens) and
                not is_nil(l.cache_read_tokens) and l.call_type != "realtime" and
                is_nil(l.idempotent_replay_of_id)
            ),
          input:
            sum(
              fragment(
                "CASE WHEN coalesce(?,0) + coalesce(?,0) > ? THEN ? + coalesce(?,0) + coalesce(?,0) ELSE ? END",
                l.cache_read_tokens,
                l.cache_write_tokens,
                l.prompt_tokens,
                l.prompt_tokens,
                l.cache_read_tokens,
                l.cache_write_tokens,
                l.prompt_tokens
              )
            ),
          reads: sum(l.cache_read_tokens),
          writes: sum(l.cache_write_tokens),
          output: sum(l.completion_tokens)
        }
      )

    from(g in subquery(grouped),
      left_join: m in Model,
      on: m.provider_slug == g.provider and m.model_id == g.model,
      select:
        {g,
         %{
           input: m.input_price_per_million,
           output: m.output_price_per_million,
           read: m.cache_read_price_per_million,
           write: m.cache_write_price_per_million
         }}
    )
    |> Repo.all()
    |> Enum.map(fn {group, rates} -> Map.put(group, :rates, rates) end)
  end

  def explain(snapshot, basis) do
    [row] = snapshot.rows

    {amount, priced, total} =
      if basis == "list",
        do: {:list_cost_usd, :listed, :total_list_cost_usd},
        else: {:cost_usd, :priced, :total_cost_usd}

    %{current: current, prior: prior} = row
    hours = DateTime.diff(snapshot.until, snapshot.since, :hour)

    scale =
      if hours >= 24 and current.total_requests >= 20 and
           current[priced] == current.total_requests and
           DateTime.diff(current.latest, current.earliest, :second) >= hours * 1800,
         do: 720 / hours

    monthly = if scale, do: scale * number(current[total])

    comparison =
      if prior.total_requests > 0 and prior[priced] == prior.total_requests and
           current[priced] == current.total_requests and
           Enum.all?(snapshot.models, &(&1[priced] == &1.total_requests)) and
           Enum.sum(Enum.map(snapshot.models, & &1.total_requests)) ==
             current.total_requests + prior.total_requests do
        split(snapshot.models, amount, prior, current, total)
      end

    %{monthly: monthly, scale: scale, comparison: comparison}
  end

  defp split(rows, amount, prior, current, total) do
    previous = number(prior[total])
    current_cost = number(current[total])
    # Hold the old unit cost fixed, then substitute the current model mix.
    # Entrants have no old cost, so their own current rate is the reference.
    at_prior_avg = previous * current.total_requests / prior.total_requests
    {now, before} = Enum.split_with(rows, & &1.current)
    index = Map.new(before, &{{&1.provider, &1.model}, &1})

    pieces =
      for row <- now do
        old = index[{row.provider, row.model}]
        ref = old || row
        baseline = number(ref[amount]) * row.total_requests / ref.total_requests

        inputs =
          if old && eligible?(old, amount) && eligible?(row, amount),
            do: input_effects(row, old, amount)

        {baseline, inputs}
      end

    remixed = Enum.sum(for {ref, _} <- pieces, do: ref)
    evidence = for {_, data} <- pieces, data != nil, do: data
    context = Enum.sum(Enum.map(evidence, & &1.context))
    cache = Enum.sum(Enum.map(evidence, & &1.cache))

    opportunity =
      evidence
      |> Enum.filter(&(&1.opportunity > 0.000001))
      |> Enum.max_by(& &1.opportunity, fn -> nil end)

    %{
      volume: at_prior_avg - previous,
      mix: remixed - at_prior_avg,
      context: context,
      cache: cache,
      other: current_cost - remixed - context - cache,
      delta: current_cost - previous,
      coverage: Enum.sum(Enum.map(evidence, & &1.count)),
      calls: current.total_requests,
      old_calls: prior.total_requests,
      opportunity: opportunity
    }
  end

  defp eligible?(row, amount) do
    rates = row.rates

    row.total_requests >= 20 and row.documented == row.total_requests and
      (amount == :list_cost_usd or row.metered == row.total_requests) and
      row.input > 0 and not is_nil(rates.input) and not is_nil(rates.read) and
      not is_nil(rates.output) and ((row.writes || 0) == 0 or not is_nil(rates.write)) and
      abs(input_cost(row) + row.output * number(rates.output) / 1_000_000 - number(row[amount])) <=
        row.total_requests * 0.00000001
  end

  defp input_cost(row) do
    writes = row.writes || 0
    fresh = row.input - row.reads - writes

    (fresh * number(row.rates.input) + row.reads * number(row.rates.read) +
       writes * number(row.rates.write)) / 1_000_000
  end

  defp input_effects(now, old, amount) do
    prior_blend = input_cost(old) / old.input
    context = (now.input - old.input * now.total_requests / old.total_requests) * prior_blend
    cache = input_cost(now) - now.input * prior_blend
    # A conditional read-only scenario. Do not count writes as replaceable
    # input or turn subscription-equivalent list prices into actual savings.
    lost =
      max(
        0,
        min(
          div(old.reads * now.input, old.input) - now.reads,
          now.input - now.reads - (now.writes || 0)
        )
      )

    discount = number(now.rates.input) - number(now.rates.read)

    opportunity =
      if amount == :cost_usd and
           10 * (old.reads * now.input - now.reads * old.input) >= old.input * now.input and
           discount > 0, do: lost * discount / 1_000_000, else: 0

    %{
      context: context,
      cache: cache,
      count: now.total_requests,
      opportunity: opportunity,
      provider: now.provider,
      model: now.model,
      previous_rate: old.reads / old.input,
      current_rate: now.reads / now.input,
      lost: lost
    }
  end

  defp number(nil), do: 0.0
  defp number(decimal), do: Decimal.to_float(decimal)
end
