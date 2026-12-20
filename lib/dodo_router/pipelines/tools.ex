defmodule DodoRouter.Pipelines.Tools do
  @moduledoc "MCP projections for isolated pipeline experiments."
  alias DodoRouter.{Accounts.Scope, Agents, Pipelines, Providers}

  @uuid %{"type" => "string", "format" => "uuid"}
  @text %{"type" => "string"}
  @identifier %{"type" => "string", "pattern" => "^[a-zA-Z][a-zA-Z0-9_-]{0,39}$"}
  @rate %{"type" => "number", "exclusiveMinimum" => 0}
  @seconds %{"type" => "integer", "minimum" => 1, "maximum" => 60, "default" => 30}
  @target %{"provider_key_id" => @uuid, "model" => @text}
  @writer Map.merge(@target, %{
            "usd_per_million_input_tokens" => @rate,
            "usd_per_million_output_tokens" => @rate,
            "reasoning_effort" => @text,
            "history" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "additionalProperties" => false,
                "required" => ~w(role content),
                "properties" => %{"role" => %{"enum" => ~w(user assistant)}, "content" => @text}
              }
            },
            "system_prompt" => @text,
            "max_tokens" => %{"type" => "integer", "minimum" => 1, "maximum" => 4096}
          })
  @speech Map.merge(@target, %{
            "voice" => Map.put(@text, "description", "ElevenLabs narrator voice ID."),
            "voices" => %{
              "type" => "object",
              "maxProperties" => 8,
              "propertyNames" => @identifier,
              "additionalProperties" => @text,
              "description" => "Character names mapped to ElevenLabs voice IDs."
            },
            "interrupt_after_ms" => %{
              "type" => "integer",
              "minimum" => 0,
              "maximum" => 60000,
              "description" =>
                "Simulate an interruption this many milliseconds after first PCM. discarded_ms estimates buffered audio at that instant. Synthesis and billing continue."
            },
            "voice_settings" => %{"type" => "object"},
            "usd_per_1000_characters" => @rate,
            "seconds" => @seconds,
            "max_characters" => %{"type" => "integer", "minimum" => 1, "maximum" => 5000}
          })
  @options Map.merge(@writer, @speech)
  @stage Map.merge(@options, %{
           "id" => @identifier,
           "type" => %{"type" => "string", "enum" => ["text", "speech"]}
         })
  @variation %{
    "name" => @text,
    "overrides" => %{
      "type" => "object",
      "description" => "Stage ID to changed fields, or {} for the baseline.",
      "additionalProperties" => %{
        "type" => "object",
        "properties" => @options,
        "additionalProperties" => false
      }
    }
  }
  @definition %{
    "type" => "object",
    "description" =>
      "Storytelling pairs each writer with single and multi-character speech. Custom pipelines run 1–6 ordered stages with optional final speech. See get_guide for examples.",
    "required" => ~w(name input max_cost_usd),
    "oneOf" => [%{"required" => ~w(template writers speech)}, %{"required" => ~w(stages)}],
    "properties" => %{
      "name" => @text,
      "input" => @text,
      "max_cost_usd" => Map.put(@rate, "maximum", 1000),
      "concurrency" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 4,
        "default" => 2,
        "description" => "Maximum parallel writing calls. Speech runs one sample at a time."
      },
      "seconds" => @seconds,
      "template" => %{"type" => "string", "enum" => ["storytelling"]},
      "writers" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 6,
        "items" => %{
          "type" => "object",
          "properties" => put_in(@writer, ["max_tokens", "default"], 4096),
          "required" => ~w(provider_key_id model)
        }
      },
      "speech" => %{
        "type" => "object",
        "properties" => @speech,
        "required" => ~w(provider_key_id model voice voices)
      },
      "stages" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 6,
        "items" => %{
          "type" => "object",
          "properties" => @stage,
          "required" => ~w(id type provider_key_id model)
        }
      },
      "variations" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 12,
        "items" => %{
          "type" => "object",
          "properties" => @variation,
          "required" => ~w(name overrides)
        }
      }
    }
  }

  @read ~w(evals:read logs:read)
  @results @read ++ ["logs:read_bodies"]
  @write ~w(evals:write logs:read)
  @id %{"experiment_id" => @uuid}
  @result Map.put(@id, "reveal", %{
            "type" => "boolean",
            "default" => false,
            "description" =>
              "Reveal the definition and candidate identities only after blind review."
          })
  @run Map.put(@id, "run_id", @uuid)
  @incoming %{
    "router" =>
      Map.put(
        @text,
        "description",
        "Router slug, required for inline definitions if the grant reaches several routers."
      ),
    "definition" => @definition
  }

  @filters %{
    "router_id" =>
      Map.put(
        @uuid,
        "description",
        "Writer router ID. Related speech may be on another authorized router."
      ),
    "recording_id" => @uuid,
    "step_id" => @uuid,
    "model" => @text,
    "session_id" => @text,
    "log_ids" => %{"type" => "array", "items" => @uuid, "maxItems" => 50},
    "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50, "default" => 20}
  }

  @voice_log Map.put(
               @uuid,
               "description",
               "For writers without linked speech, explicitly reuse one discovered voices[].id for narration across all cases. Omit for text only. Never combine with per-case speech_log_id."
             )
  @trial %{
    "voice_log_id" => @voice_log,
    "action" => %{"type" => "string", "enum" => ~w(estimate save run)},
    "experiment_id" =>
      Map.put(
        @uuid,
        "description",
        "Reuse an existing traffic trial. Supplied fields override saved settings."
      ),
    "name" => @text,
    "objective" =>
      Map.put(
        @text,
        "description",
        "Review goal, up to 2,000 bytes. Visible during blind review."
      ),
    "max_cost_usd" => @definition["properties"]["max_cost_usd"],
    "concurrency" => @definition["properties"]["concurrency"],
    "seconds" => @seconds,
    "cases" => %{
      "type" => "array",
      "minItems" => 1,
      "maxItems" => 20,
      "description" =>
        "Choose distinct writer logs from one router. Include speech_log_id on every case or none.",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"writer_log_id" => @uuid, "speech_log_id" => @uuid},
        "required" => ["writer_log_id"]
      }
    },
    "candidates" => %{
      "type" => "array",
      "minItems" => 1,
      "maxItems" => 5,
      "description" => "Challengers only. DodoRouter includes the recorded writer as control.",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" =>
          Map.merge(@target, %{
            "name" => @text,
            "reasoning_effort" => @text,
            "system_prompt" => @text
          }),
        "required" => ~w(name provider_key_id model)
      }
    }
  }

  @experience Map.merge(Map.drop(@filters, ~w(model limit)), %{
                "voice_log_id" => @voice_log,
                "router" =>
                  Map.put(@text, "description", "Writer router slug. Use instead of router_id."),
                "action" => %{
                  "type" => "string",
                  "enum" => ~w(discover estimate save run),
                  "default" => "discover"
                },
                "source_model" => Map.put(@text, "description", "Filter by recorded model."),
                "journey_id" =>
                  Map.put(
                    @text,
                    "description",
                    "Select one discovery result. Required for multiple matches."
                  ),
                "goal" => %{
                  "type" => "string",
                  "enum" => ~w(model quality speed cost),
                  "description" =>
                    "Model and quality suggest an alternative writer. Speed lowers reasoning one supported level. Cost looks for a lower output rate without increasing the input rate. Suggestions need testing."
                },
                "model" =>
                  Map.put(
                    @text,
                    "description",
                    "Challenger model ID. Omit for a suggested variation."
                  ),
                "provider_key_id" =>
                  Map.put(
                    @uuid,
                    "description",
                    "Challenger connection. Defaults to recorded writer connection."
                  ),
                "reasoning_effort" => @text,
                "count" => %{"type" => "integer", "minimum" => 1, "maximum" => 20, "default" => 5},
                "seconds" => @seconds,
                "max_cost_usd" => @trial["max_cost_usd"],
                "estimate_id" =>
                  Map.put(
                    @text,
                    "description",
                    "Repeat the estimate inputs and include this ID for save or run."
                  ),
                "approved" => %{
                  "type" => "boolean",
                  "description" => "Set true only after the user authorizes the paid comparison."
                }
              })

  @tools [
    {"compare_experiences", "Try a new model on real experiences",
     "Discover recorded writing flows, directly linked speech and reusable voices. For an unlinked writer, select voice_log_id explicitly or compare text only. Estimate a blind comparison with one challenger and representative cases, save a draft or run after user approval. Save and run require evals:write and a matching estimate_id. Run also requires approved=true. No routing changes. Use get_pipeline_results for progress.",
     @results, @experience, []},
    {"list_pipeline_sources", "Find real requests for a comparison",
     "Scan the latest 250 matching writer logs and 500 related speech logs for eligible prompts and up to ten ElevenLabs suggestions per writer. Step and connection checks happen within those windows. Inspect same_session matches before pairing. Use returned IDs in trial_from_traffic.",
     @results, @filters, []},
    {"trial_from_traffic", "Compare writers on captured requests",
     "Estimate without provider calls, save a draft, or run a paid blind comparison on real prompts with optional narration. Choose per-case linked speech or one top-level voice_log_id from compare_experiences. Save and run also require evals:write. Reuse a trial via experiment_id. Poll get_pipeline_results. Production routing stays unchanged.",
     @results, @trial, ~w(action)},
    {"preview_routing_change", "Review a candidate routing change",
     "After blind review, use a challenger run_id to inspect the production diff, evidence, warnings and dashboard review link. Requires a completed trial, one unchanged writer step and no system prompt override. Reveals identities. Never applies changes.",
     @results, @run, ~w(experiment_id run_id)},
    {"create_pipeline_experiment", "Save a pipeline draft",
     "Freeze a definition without calling providers or changing routing.", @write, @incoming,
     ~w(definition)},
    {"estimate_pipeline_cost", "Estimate a pipeline",
     "Estimate the maximum list cost and candidate count without calling providers.", @read,
     @incoming, ~w(definition)},
    {"run_pipeline_experiment", "Run a pipeline experiment",
     "Paid. Supply exactly one of definition (with router if needed) or experiment_id (fresh copy). For traffic trials use trial_from_traffic instead. Returns id and a blind review URL. When a Wafer, Google, Moonshot or OpenAI writer feeds speech, synthesis queues after the first sentence. Poll get_pipeline_results. Production routing stays unchanged.",
     @write, Map.merge(@incoming, @id), []},
    {"list_pipeline_experiments", "List pipeline experiments",
     "Saved experiments on authorized routers, including drafts, plus your ElevenLabs connection IDs. Reuse entries marked study with trial_from_traffic. Use list_eval_targets for writers.",
     @read, %{}, []},
    {"get_pipeline_results", "Get pipeline results",
     "Read blind outputs, completed_stages per run, timing, costs and ratings. In traffic trials, group by scenario. Reveal to see variant 0 (control), challengers, paired wins, losses and ties, and each challenger’s summary[].evidence with matched wait and cost, coverage and advisory recommendation. Explicit preference votes take priority over paired human scores. On streamed runs first_sentence_ms and first_audio_ms start at final writer dispatch and exclude queue waits. elapsed_ms includes queues. starvation_ms estimates playback gaps without buffering. Reveal for stage details. Top-level cost counts shared stages once. Use get_pipeline_artifact for a run's WAV.",
     @results, @result, ~w(experiment_id)},
    {"compare_pipeline_runs", "Compare pipeline runs",
     "Read completed_stages per run. Reveal traffic trials for summary[].evidence with matched wait and cost, vote and score counts and advisory recommendation. Compare all candidates in one experiment by scenario (traffic trials), blind label, first playable audio, elapsed time, cost and ratings. Streamed runs separate first_sentence_ms and first_audio_ms from writer_queue_ms and speech_queue_ms. Compare estimated starvation_ms with duration_ms and optional discarded_ms at interrupt_after_ms.",
     @results, @result, ~w(experiment_id)},
    {"get_pipeline_artifact", "Get pipeline audio",
     "Fetch a candidate WAV as one audio content block. Select a run whose audio flag is true.",
     @read ++ ["logs:read_audio"], @run, ~w(experiment_id run_id)},
    {"rate_pipeline_run", "Rate a pipeline run",
     "Record an automated evaluation. Human ratings are collected on the review page.", @write,
     Map.merge(@run, %{
       "score" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
       "note" => @text
     }), ~w(experiment_id run_id score)},
    {"cancel_pipeline_experiment", "Cancel a pipeline experiment",
     "Stop remaining work. Calls already dispatched can still incur charges.", @write, @id,
     ~w(experiment_id)}
  ]
  def names, do: Enum.map(@tools, &elem(&1, 0))

  def definitions do
    for {name, title, description, scopes, properties, required} <- @tools do
      schema = %{
        "type" => "object",
        "properties" => properties,
        "additionalProperties" => false,
        "required" => required
      }

      schema =
        case name do
          "run_pipeline_experiment" ->
            Map.put(schema, "oneOf", [
              %{"required" => ["experiment_id"]},
              %{"required" => ["definition"]}
            ])

          "trial_from_traffic" ->
            Map.put(schema, "anyOf", [
              %{"required" => ["experiment_id"]},
              %{"required" => ~w(name max_cost_usd cases candidates)}
            ])

          _ ->
            schema
        end

      %{name: name, title: title, description: description, scopes: scopes, schema: schema}
    end
  end

  def call(name, principal, args, resolve) do
    scope = Scope.for_user(principal.user)
    ids = Enum.map(Agents.routers_for(principal.user, principal), & &1.id)

    with {:ok, value} <- dispatch(name, scope, ids, args, resolve) do
      id = if is_map(value), do: value[:id]

      meta = %{
        target_type: "pipeline_experiment",
        target_id:
          if(name in ~w(run_pipeline_experiment trial_from_traffic),
            do: id || args["experiment_id"],
            else: args["experiment_id"] || id
          ),
        returned_bodies:
          name in ~w(compare_experiences list_pipeline_sources get_pipeline_results compare_pipeline_runs preview_routing_change)
      }

      {:ok, value, meta}
    end
  end

  @plan_options ~w(voice_log_id goal model provider_key_id reasoning_effort count seconds max_cost_usd)
  defp dispatch("compare_experiences", scope, ids, args, resolve) do
    action = Map.get(args, "action", "discover")

    cond do
      Map.keys(args) -- Map.keys(@experience) != [] or
          action not in ~w(discover estimate save run) ->
        {:error, "Check compare_experiences arguments."}

      action == "run" and args["approved"] != true ->
        {:error, "Obtain approval for the estimated provider charges before running."}

      true ->
        with {:ok, filters} <- experience_filters(args, resolve),
             {:ok, journeys} <- Pipelines.Experiences.discover(scope, ids, filters) do
          if action == "discover" do
            {:ok, %{experiences: journeys, voices: Pipelines.Sources.voices(scope, ids)}}
          else
            compare(scope, ids, journeys, args, action)
          end
        end
    end
  end

  defp dispatch("list_pipeline_sources", scope, ids, args, _) do
    with [] <- Map.keys(args) -- Map.keys(@filters),
         {:ok, sources} <- Pipelines.Sources.discover(scope, ids, args) do
      {:ok, %{sources: sources}}
    else
      [_ | _] ->
        {:error, "Use supported source filters. Select the writer router with router_id."}

      error ->
        error
    end
  end

  defp dispatch("trial_from_traffic", scope, ids, %{"action" => action} = args, _)
       when action in ~w(estimate save run) do
    Pipelines.Trials.submit(scope, ids, Map.delete(args, "action"), action)
  end

  defp dispatch("trial_from_traffic", _, _, _, _), do: {:error, "Choose estimate, save or run."}

  defp dispatch("preview_routing_change", scope, ids, args, _) do
    if uuid?(args["experiment_id"]) and uuid?(args["run_id"]) do
      Pipelines.Trials.proposal(scope, ids, args["experiment_id"], args["run_id"])
    else
      {:error, "Supply experiment_id and run_id from a traffic trial."}
    end
  end

  defp dispatch("list_pipeline_experiments", _, [], _, _),
    do: {:ok, %{experiments: [], speech_connections: []}}

  defp dispatch("list_pipeline_experiments", scope, ids, _, _) do
    speech =
      for key <- Providers.list_provider_keys(scope.user),
          key.provider_slug == "elevenlabs",
          do: %{provider_key_id: key.id, label: key.label}

    {:ok, %{experiments: Pipelines.list(scope, ids), speech_connections: speech}}
  end

  defp dispatch(name, scope, _, %{"definition" => definition} = args, resolve)
       when name in ~w(create_pipeline_experiment run_pipeline_experiment estimate_pipeline_cost) and
              is_map(definition) and not is_map_key(args, "experiment_id") do
    with slug when is_nil(slug) or is_binary(slug) <- args["router"],
         {:ok, router} <- resolve.(args) do
      case name do
        "create_pipeline_experiment" -> Pipelines.create(scope, router.id, definition)
        "run_pipeline_experiment" -> Pipelines.run(scope, router.id, definition)
        "estimate_pipeline_cost" -> Pipelines.estimate(scope, router.id, definition)
      end
    else
      {:error, _} = error -> error
      {:denied, _} = error -> error
      _ -> {:error, "Use a router slug."}
    end
  end

  defp dispatch(name, scope, ids, %{"experiment_id" => id} = args, _)
       when not is_map_key(args, "definition") and not is_map_key(args, "router") do
    reveal = Map.get(args, "reveal", false)

    with true <- uuid?(id) and is_boolean(reveal) do
      case name do
        "run_pipeline_experiment" ->
          Pipelines.rerun(scope, ids, id)

        "cancel_pipeline_experiment" ->
          Pipelines.cancel(scope, ids, id)

        "get_pipeline_results" ->
          Pipelines.get(scope, ids, id, reveal)

        "compare_pipeline_runs" ->
          with {:ok, result} <- Pipelines.get(scope, ids, id, reveal) do
            rows = Enum.map(result["runs"], &Map.drop(&1, ~w(stages output)))
            {:ok, result |> Map.drop(["definition"]) |> Map.put("runs", rows)}
          end

        "get_pipeline_artifact" ->
          with true <- uuid?(args["run_id"]),
               {:ok, wav} <- Pipelines.audio(scope, ids, id, args["run_id"]) do
            {:ok, {:audio, wav, Map.take(args, ~w(experiment_id run_id))}}
          else
            false -> {:error, "Supply a run_id from get_pipeline_results."}
            error -> error
          end

        "rate_pipeline_run" ->
          note = Map.get(args, "note", "")

          if uuid?(args["run_id"]) and args["score"] in 1..5 and is_binary(note) do
            Pipelines.rate(scope, ids, id, args["run_id"], args["score"], note, "automated")
          else
            {:error, "Supply run_id, an integer score from 1 to 5 and an optional text note."}
          end

        _ ->
          {:error, "Supply an inline definition."}
      end
    else
      _ -> {:error, "Supply a valid experiment_id and boolean reveal."}
    end
  end

  defp dispatch(_, _, _, _, _),
    do: {:error, "Supply either an inline definition with its router or an experiment_id."}

  defp uuid?(id),
    do: is_binary(id) and byte_size(id) == 36 and match?({:ok, _}, Ecto.UUID.cast(id))

  defp experience_filters(args, resolve) do
    filters =
      Map.take(args, Map.keys(@filters) -- ["model"]) |> Map.put("model", args["source_model"])

    cond do
      not Map.has_key?(args, "router") ->
        {:ok, filters}

      Map.has_key?(args, "router_id") or not is_binary(args["router"]) ->
        {:error, "Specify one writer router slug or router_id."}

      true ->
        with {:ok, router} <- resolve.(args), do: {:ok, Map.put(filters, "router_id", router.id)}
    end
  end

  defp compare(scope, ids, journeys, args, action) do
    matches =
      Enum.filter(journeys, &(is_nil(args["journey_id"]) or &1["id"] == args["journey_id"]))

    with [journey] <- matches,
         {:ok, attrs} <- Pipelines.Experiences.plan(journey, Map.take(args, @plan_options)),
         {:ok, estimate} <- Pipelines.Trials.submit(scope, ids, attrs, "estimate") do
      # Bind approval to the exact sample, target and price even if new traffic arrives.
      digest =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({scope.user.id, journey["id"], attrs, estimate}, [:deterministic])
        )
        |> Base.url_encode64(padding: false)

      cond do
        action == "estimate" ->
          {:ok,
           Map.merge(estimate, %{
             estimate_id: digest,
             journey_id: journey["id"],
             samples: Enum.take(journey["cases"], length(attrs["cases"])),
             proposal: attrs,
             baseline: Map.drop(journey, ~w(cases suggestions))
           })}

        args["estimate_id"] != digest ->
          {:error,
           "A matching estimate_id is required. Estimate again and review the cases and price."}

        true ->
          Pipelines.Trials.submit(scope, ids, attrs, action)
      end
    else
      [] ->
        {:error,
         "No matching experience. Discover again or select individual requests with list_pipeline_sources."}

      [_ | _] ->
        {:error, "Several experiences match. Use action discover and select a journey_id."}

      error ->
        error
    end
  end
end
