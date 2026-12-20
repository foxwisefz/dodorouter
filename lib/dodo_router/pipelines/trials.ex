defmodule DodoRouter.Pipelines.Trials do
  @moduledoc "Replay captured cases with an independently blinded control per case."
  alias DodoRouter.{Pipelines, Repo, Routers, Replays}
  alias DodoRouter.Pipelines.{Definition, Experiment, Runner, Sources}
  alias DodoRouter.Routers.RoutingVersion
  @fields ~w(name objective max_cost_usd concurrency cases candidates seconds voice_log_id)

  def submit(scope, ids, attrs, action) when is_map(attrs) and action in ~w(estimate save run) do
    check(Map.keys(attrs) -- ["experiment_id" | @fields] == [], "Unknown trial option.")

    d =
      Map.merge(previous(scope, ids, attrs["experiment_id"]), Map.delete(attrs, "experiment_id"))

    check(
      is_list(d["cases"]) and length(d["cases"]) in 1..20,
      "Choose one to twenty captured requests."
    )

    check(
      is_list(d["candidates"]) and length(d["candidates"]) in 1..5,
      "Choose one to five challengers."
    )

    check(
      is_binary(d["objective"] || "") and byte_size(d["objective"] || "") <= 2000,
      "Keep the objective under 2000 bytes."
    )

    check(Map.get(d, "seconds", 30) in 1..60, "Choose 1 to 60 seconds.")

    voice =
      if Map.has_key?(d, "voice_log_id"),
        do: unwrap(Sources.voice_reference(scope, ids, d["voice_log_id"]))

    sources =
      for item <- d["cases"] do
        check(
          is_map(item) and Map.keys(item) -- ~w(writer_log_id speech_log_id) == [],
          "Check the source log IDs."
        )

        check(
          is_nil(voice) or not Map.has_key?(item, "speech_log_id"),
          "Choose linked narration or one test voice, not both."
        )

        source = unwrap(Sources.load(scope, ids, item["writer_log_id"], item["speech_log_id"]))
        if voice, do: attach_voice(source, voice), else: source
      end

    check(
      length(Enum.uniq_by(sources, & &1.source["writer_log_id"])) == length(sources),
      "Choose each writer request once."
    )

    check(
      length(Enum.uniq_by(sources, &{&1.router_id, is_nil(&1.speech)})) == 1,
      "Use one writer router and include speech for every case or none."
    )

    router = Routers.get_router(scope.user, hd(sources).router_id)

    variations =
      for c <- d["candidates"] do
        check(
          is_map(c) and
            Map.keys(c) -- ~w(name model provider_key_id reasoning_effort system_prompt) == [] and
            is_binary(c["model"]) and is_binary(c["provider_key_id"]),
          "Choose a writer model and connection."
        )

        %{"name" => c["name"], "overrides" => %{"write" => Map.delete(c, "name")}}
      end

    plans = Enum.map(sources, &compile(&1, d, variations))

    for c <- d["candidates"] do
      check(
        match?(
          {:ok, _},
          Replays.build_step(scope.user, router.id, c["provider_key_id"], c["model"])
        ),
        "Check the challenger connection."
      )
    end

    jobs =
      for {p, n} <- Enum.with_index(plans, 1), {c, v} <- Enum.with_index(p.candidates) do
        # Isolate shared execution prefixes by scenario, even for identical prompts.
        [first | rest] = c.stages
        %{name: c.name, scenario: n, variant: v, stages: [Map.put(first, :scenario, n) | rest]}
      end

    inputs = Map.new(Enum.with_index(plans, 1), fn {p, n} -> {n, p.input} end)
    plan = Map.merge(hd(plans), %{inputs: inputs, candidates: jobs})
    warnings = sources |> Enum.flat_map(& &1.source["warnings"]) |> Enum.uniq()
    source_ids = sources |> Enum.flat_map(& &1.source["router_ids"]) |> Enum.uniq()
    baseline = RoutingVersion.snapshot(router, Routers.list_routing_steps(router))

    provenance =
      for s <- sources do
        Map.merge(s.source, %{
          "writer" => Map.take(s.writer, ~w(provider_key_id model reasoning_effort max_tokens)),
          "speech" => s.speech
        })
      end

    exp = %Experiment{
      router_id: router.id,
      name: plan.name,
      definition: d,
      source_router_ids: source_ids,
      baseline: %{
        "steps" => baseline.steps,
        "overflow" => baseline.fail_on_context_overflow,
        "sources" => provenance
      }
    }

    case action do
      "estimate" ->
        with {:ok, _, total} <- Runner.reserve(scope, router, plan) do
          estimate = %{
            estimated_max_usd: total,
            max_cost_usd: plan.budget,
            candidates: length(jobs),
            cases: length(plans),
            warnings: warnings
          }

          {:ok, if(voice, do: Map.put(estimate, :voice, voice.summary), else: estimate)}
        end

      "save" ->
        Pipelines.link(Repo.insert!(%{exp | status: "draft"}))

      "run" ->
        Pipelines.launch(scope, router, plan, exp)
    end
  catch
    {:invalid, msg} -> {:error, msg}
  end

  def submit(_, _, _, _), do: {:error, "Choose estimate, save or run."}

  defp attach_voice(source, voice) do
    provenance = %{
      source.source
      | "relationship" => "experiment_voice",
        "speech_log_id" => voice.summary["id"],
        "router_ids" => Enum.uniq([source.router_id, voice.router_id]),
        "warnings" => [
          "This test voice was selected for the experiment. No production narration link was inferred."
          | source.source["warnings"] ++ voice.warnings
        ]
    }

    %{source | source: provenance, speech: voice.stage}
  end

  defp compile(s, d, variations) do
    stages =
      if s.speech,
        do: [s.writer, Map.put(s.speech, "seconds", Map.get(d, "seconds", 30))],
        else: [s.writer]

    plan =
      unwrap(
        Definition.compile(%{
          "name" => d["name"],
          "input" => s.input,
          "stages" => stages,
          "max_cost_usd" => d["max_cost_usd"],
          "concurrency" => Map.get(d, "concurrency", 2),
          "variations" => [%{"name" => "Recorded writer", "overrides" => %{}} | variations]
        })
      )

    check(
      length(Enum.uniq_by(plan.candidates, & &1.stages)) == length(plan.candidates),
      "Choose distinct writers or settings for each case."
    )

    plan
  end

  defp previous(_, _, nil), do: %{}

  defp previous(scope, ids, id) do
    exp = unwrap(Pipelines.find(scope, ids, id))
    check(exp.source_router_ids != [], "Choose a trial from traffic.")
    exp.definition
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: throw({:invalid, msg})
  defp unwrap({:ok, result}), do: result
  defp unwrap({:error, msg}), do: throw({:invalid, msg})

  def summary(rows, opts \\ []) do
    groups = Enum.group_by(rows, & &1["variant"])
    control = Map.new(Map.get(groups, 0, []), &{&1["scenario"], &1})

    expected = max(Keyword.get(opts, :cases, 0), length(Enum.uniq_by(rows, & &1["scenario"])))

    speech =
      opts[:speech] || Enum.any?(rows, &(&1["audio"] == true || is_number(&1["first_audio_ms"])))

    wait = if speech, do: "first_audio_ms", else: "elapsed_ms"

    for {v, samples} <- Enum.sort(groups) do
      done = Enum.filter(samples, &(&1["status"] == "completed"))

      matches =
        for r <- done,
            v != 0,
            %{"status" => "completed"} = baseline <- [control[r["scenario"]]],
            do: {baseline, r}

      pairs =
        for {baseline, r} <- matches, verdict = compare(r, baseline), do: {verdict, preference(r)}

      choices = Enum.count(pairs, fn {_, vote} -> not is_nil(vote) end)

      row = %{
        "variant" => v,
        "name" => hd(samples)["name"],
        "completed" => length(done),
        "total" => length(samples),
        "mean_first_audio_ms" => mean(done, & &1["first_audio_ms"]),
        "mean_elapsed_ms" => mean(done, & &1["elapsed_ms"]),
        "mean_cost_usd" => mean(done, & &1["cost_usd"]),
        "rating" => mean(done, &score/1),
        "wins" => Enum.count(pairs, &(elem(&1, 0) == :win)),
        "losses" => Enum.count(pairs, &(elem(&1, 0) == :loss)),
        "ties" => Enum.count(pairs, &(elem(&1, 0) == :tie)),
        "paired" => if(v == 0, do: 0, else: length(pairs)),
        "run_id" => get_in(List.first(done), ["id"])
      }

      if v == 0 do
        row
      else
        evidence = %{
          "expected" => expected,
          "matched" => length(matches),
          "choices" => choices,
          "scores" => length(pairs) - choices,
          "elapsed" => metric(matches, "elapsed_ms"),
          "wait" => metric(matches, wait),
          "cost" => metric(matches, "cost_usd")
        }

        action = recommend(row, evidence, Keyword.get(opts, :status, "completed"))
        Map.put(row, "evidence", Map.put(evidence, "recommendation", action))
      end
    end
  end

  # Pair each measurement independently. A missing timing must not change
  # the set of cases used for cost or leave a one-sided baseline.
  defp metric(matches, key) do
    observed = Enum.filter(matches, fn {b, r} -> is_number(b[key]) and is_number(r[key]) end)
    baseline = mean(observed, fn {b, _} -> b[key] end)
    challenger = mean(observed, fn {_, r} -> r[key] end)

    %{
      "metric" => key,
      "pairs" => length(observed),
      "baseline" => baseline,
      "challenger" => challenger,
      "delta" => if(baseline, do: challenger - baseline)
    }
  end

  defp recommend(row, evidence, status) do
    n = evidence["expected"]
    metrics = [evidence["cost"], evidence["wait"]]

    cond do
      status != "completed" or evidence["matched"] != n -> "incomplete"
      row["paired"] != n -> "review"
      row["wins"] == row["losses"] -> "tie"
      row["wins"] < row["losses"] -> "keep"
      Enum.any?(metrics, &(&1["pairs"] != n)) -> "measure"
      Enum.any?(metrics, &(&1["delta"] > 0)) -> "tradeoff"
      true -> "consider"
    end
  end

  defp compare(row, control) do
    case {preference(row), preference(control)} do
      {"preferred", "other"} ->
        :win

      {"other", "preferred"} ->
        :loss

      {"tie", "tie"} ->
        :tie

      {nil, nil} ->
        a = score(row)
        b = score(control)

        cond do
          is_nil(a) or is_nil(b) -> nil
          a > b -> :win
          a < b -> :loss
          true -> :tie
        end

      # With three or more choices the reviewer may have picked neither.
      _ ->
        nil
    end
  end

  defp preference(r),
    do: Enum.find_value(r["ratings"], fn x -> if x["source"] == "preference", do: x["choice"] end)

  defp score(r),
    do: Enum.find_value(r["ratings"], fn x -> if x["source"] == "human", do: x["score"] end)

  defp mean(rows, f) do
    values = Enum.map(rows, f) |> Enum.filter(&is_number/1)
    if values != [], do: Enum.sum(values) / length(values)
  end

  def proposal(scope, ids, id, run_id) do
    with {:ok, review} <- draft(scope, ids, id, run_id), do: {:ok, review.proposal}
  end

  def draft(scope, ids, id, run_id) do
    exp = unwrap(Pipelines.find(scope, ids, id))

    check(
      exp.source_router_ids != [] and exp.status == "completed" and is_map(exp.baseline),
      "Choose a completed traffic trial."
    )

    result = unwrap(Pipelines.get(scope, ids, id, true))
    run = Enum.find(result["runs"], &(&1["id"] == run_id))

    check(
      run != nil and run["status"] == "completed" and run["variant"] != 0,
      "Choose a completed challenger."
    )

    c = Enum.at(exp.definition["candidates"], run["variant"] - 1)

    check(
      not Map.has_key?(c, "system_prompt"),
      "Apply prompt changes in your application and retest the routing change separately."
    )

    router = Routers.get_router(scope.user, exp.router_id)
    live = RoutingVersion.snapshot(router, Routers.list_routing_steps(router))

    check(
      live.steps == exp.baseline["steps"] and
        live.fail_on_context_overflow == exp.baseline["overflow"],
      "Routing changed since the trial. Run a fresh comparison."
    )

    sources = exp.baseline["sources"]

    matches =
      Enum.filter(live.steps, fn step ->
        Enum.all?(sources, fn s ->
          w = s["writer"]

          (is_nil(s["step_id"]) or step["id"] == s["step_id"]) and
            step["provider_key_id"] == w["provider_key_id"] and step["model"] == w["model"] and
            step["reasoning_effort"] == w["reasoning_effort"]
        end)
      end)

    check(
      length(matches) == 1,
      "Captured writers must match one live routing step, including connection and reasoning effort."
    )

    old = hd(matches)
    effort = Map.get(c, "reasoning_effort", old["reasoning_effort"])

    step =
      case Replays.build_step(scope.user, router.id, c["provider_key_id"], c["model"], effort) do
        {:ok, step} -> step
        _ -> throw({:invalid, "The chosen connection is no longer available."})
      end

    check(
      step.provider_key.status not in ["invalid", "quota_exceeded"],
      "Check the selected connection’s health before applying."
    )

    new = %{
      old
      | "provider" => step.provider,
        "provider_key_id" => step.provider_key_id,
        "model" => step.model,
        "plan_type" => step.plan_type,
        "reasoning_effort" => effort
    }

    check(new != old, "This route already uses the chosen settings.")
    version = %{live | steps: Enum.map(live.steps, &if(&1 == old, do: new, else: &1))}

    warnings =
      [
        "Only this writer step changes. Speech and application settings stay unchanged."
        | Enum.flat_map(sources, & &1["warnings"])
      ]
      |> Enum.uniq()

    url =
      DodoRouterWeb.Endpoint.url() <>
        "/routers/#{router.id}?experiment_id=#{exp.id}&run_id=#{run["id"]}#routing-draft"

    proposal = %{
      "variant" => run["variant"],
      "url" => url,
      "before" => old,
      "after" => new,
      "summary" => result["summary"],
      "warnings" => warnings
    }

    {:ok, %{baseline: live, draft: version, proposal: proposal}}
  catch
    {:invalid, msg} -> {:error, msg}
  end
end
