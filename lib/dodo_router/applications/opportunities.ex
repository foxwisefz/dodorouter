defmodule DodoRouter.Applications.Opportunities do
  @moduledoc "Rank production changes separately from comparisons worth trying. Never calls a provider."
  import Ecto.Query

  alias DodoRouter.{
    Applications,
    Applications.Signals,
    Pipelines.Experiences,
    Repo,
    Routers.RoutingVersion
  }

  def list(scope, application_id, ids, opts) do
    with %{routers: routes, id: app} <- Applications.get(scope, application_id),
         [_ | _] = allowed <- Enum.map(routes, & &1.id) |> Enum.filter(&(&1 in ids)) do
      signals = Signals.detect(scope, allowed) |> Enum.take(5)
      changes = recent_changes(Enum.map(signals, & &1["router_id"]))
      measured = Enum.map(signals, &investigation(&1, app, changes[&1["router_id"]]))
      trials? = Keyword.fetch!(opts, :include_trials)

      with {:ok, paths} <- discover(scope, allowed, trials?) do
        trials = trials(paths, signals, app)

        measured =
          Enum.map(measured, fn item ->
            case Enum.find(trials, &(&1["evidence"]["related"] == item["id"])) do
              nil -> item
              trial -> Map.put(item, "trial_id", trial["id"])
            end
          end)

        {:ok,
         %{
           "application_id" => app,
           "trial_access" => trials?,
           "opportunities" => measured ++ trials,
           "guidance" => guidance(measured, trials, trials?),
           "manual_path" => manual_path(paths, trials)
         }}
      end
    else
      _ -> :error
    end
  end

  defp discover(_, _, false), do: {:ok, []}
  defp discover(scope, ids, true), do: Experiences.discover(scope, ids, %{})

  defp guidance([_ | _], _, _),
    do:
      "Inspect the affected requests first. Compare traffic mix and recent routing changes before attributing a cause."

  defp guidance([], [_ | _], _),
    do:
      "These are hypotheses. Estimate first, then compare the same examples blind before deciding."

  defp guidance([], [], false),
    do:
      "No qualifying production shifts. To find trial candidates, authorize logs:read_bodies and evals:read."

  defp guidance([], [], true),
    do:
      "No qualifying shifts or automatic comparisons. Check traffic volume and eligible captured text requests."

  defp manual_path([path | _], []),
    do: %{
      "id" => path["id"],
      "router" => path["router"],
      "model" => path["model"],
      "count" => length(path["cases"])
    }

  defp manual_path(_, _), do: nil

  defp recent_changes([]), do: %{}

  defp recent_changes(ids) do
    since = DateTime.add(DateTime.utc_now(), -24, :hour)

    Repo.all(
      from v in RoutingVersion,
        where: v.router_id in ^ids and v.inserted_at >= ^since,
        distinct: v.router_id,
        order_by: [asc: v.router_id, desc: v.inserted_at, desc: v.id],
        select: {v.router_id, v.id}
    )
    |> Map.new()
  end

  defp investigation(s, app, change) do
    e = s["evidence"]
    status = %{"failure" => "error", "fallback" => "fallback"}[s["kind"]]
    filters = if status, do: %{"status" => status}, else: %{}

    args =
      Map.merge(filters, %{"router" => s["router"], "since" => e["from"], "until" => e["to"]})

    query =
      Map.merge(filters, %{
        "application_id" => app,
        "router_id" => s["router_id"],
        "from" => e["from"],
        "to" => e["to"]
      })

    item =
      Map.merge(s, %{
        "id" => s["kind"] <> "-" <> s["router_id"],
        "next_call" => call("list_logs", args),
        "previous_call" =>
          call("list_logs", %{args | "since" => e["previous_from"], "until" => e["from"]}),
        "url" => url("/logs", query)
      })

    if change do
      Map.put(
        item,
        "impact_call",
        call("get_routing_change_impact", %{"application_id" => app, "change_id" => change})
      )
    else
      item
    end
  end

  defp trials(paths, signals, app) do
    opportunities =
      for path <- paths, s <- path["suggestions"], s["goal"] in ~w(speed cost model) do
        goal = s["goal"]

        related =
          Enum.find(
            signals,
            &(&1["router_id"] == path["router_id"] &&
                &1["kind"] == %{"speed" => "latency", "cost" => "cost"}[goal])
          )

        {path, s, related}
      end

    opportunities
    |> Enum.sort_by(fn {path, s, related} ->
      {is_nil(related), -length(path["cases"]),
       %{"speed" => 1, "cost" => 2, "model" => 3}[s["goal"]], path["id"]}
    end)
    |> Enum.uniq_by(fn {path, s, _} -> {path["id"], s["model"], s["reasoning_effort"]} end)
    |> Enum.uniq_by(fn {_, s, _} -> s["goal"] end)
    |> Enum.flat_map(fn {path, s, related} ->
      case Experiences.plan(path, %{"goal" => s["goal"]}) do
        {:ok, plan} -> [trial(path, s, plan, app, related)]
        _ -> []
      end
    end)
  end

  defp trial(path, s, plan, app, related) do
    goal = s["goal"]

    title =
      case goal do
        "speed" -> "Would less reasoning shorten the wait?"
        "cost" -> "Could #{s["model"]} lower the cost per answer?"
        "model" -> "Would #{s["model"]} work better than #{path["model"]}?"
      end

    decision =
      case goal do
        "speed" ->
          "Compare wait times on matched examples. Check that faster answers still win blind."

        "cost" ->
          "Compare list cost per completed run and blind preference. Lower rates can be offset by longer answers."

        "model" ->
          "Review the same examples blind. Compare preference, wait and cost before changing routing."
      end

    candidates = Enum.map(plan["candidates"], &Map.reject(&1, fn {_, v} -> is_nil(v) end))
    args = Map.merge(plan, %{"action" => "estimate", "candidates" => candidates})

    fingerprint =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({path["id"], goal, candidates}, [:deterministic])
      )
      |> Base.url_encode64(padding: false)

    %{
      "id" => "trial-" <> goal <> "-" <> fingerprint,
      "kind" => "trial",
      "router" => path["router"],
      "router_id" => path["router_id"],
      "title" => title,
      "reason" => s["reason"],
      "decision" => decision,
      "evidence" => %{
        "goal" => goal,
        "path" => path["id"],
        "count" => length(path["cases"]),
        "selected" => length(plan["cases"]),
        "model" => path["model"],
        "candidate" => s["model"],
        "effort" => path["reasoning_effort"],
        "next_effort" => s["reasoning_effort"],
        "speech" => get_in(path, ["speech", "model"]),
        "related" => related && related["kind"] <> "-" <> path["router_id"]
      },
      "next_call" => call("trial_from_traffic", args),
      "url" =>
        url("/experiments/pipelines/from-traffic", %{
          "application_id" => app,
          "path" => path["id"],
          "goal" => goal
        })
    }
  end

  defp url(path, params),
    do: DodoRouterWeb.Endpoint.url() <> path <> "?" <> URI.encode_query(params)

  defp call(tool, args), do: %{"tool" => tool, "arguments" => args}
end
