defmodule DodoRouter.Traces.Tools do
  @moduledoc "Trace projections for MCP. The MCP catalogue enforces the tool scopes before dispatch."
  alias DodoRouter.{Accounts.Scope, Agents, Agents.Principal}
  alias DodoRouter.Traces.{Conversations, Timeline, Experiment, ApplicationRun}

  @pages %{
    "offset" => %{"type" => "integer", "minimum" => 0},
    "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}
  }
  @id %{"type" => "string", "description" => "Exact shared session ID."}
  @base Map.put(@pages, "session_id", @id)
  @read ["logs:read"]
  @voice_write ~w(logs:read logs:read_bodies logs:read_audio evals:write)
  @uuid %{"type" => "string", "format" => "uuid"}
  @listener %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["steps"],
    "description" =>
      "Counterfactual only. Start from the first microphone clip. Evaluate each step after the last sent clip ends. A missing selected branch ends listener input. Maximum path ten minutes.",
    "properties" => %{
      "playback_source" => %{
        "type" => "string",
        "enum" => ~w(model application),
        "default" => "model",
        "description" =>
          "Application counts only report_voice_playback intervals from your experimental backend. Model uses estimated playout of generated audio."
      },
      "playback_delay_ms" => %{
        "type" => "integer",
        "minimum" => 0,
        "maximum" => 5000,
        "default" => 100
      },
      "minimum_audio_ms" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 10000,
        "default" => 250
      },
      "steps" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 32,
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["patience_ms"],
          "anyOf" => [%{"required" => ["if_waiting"]}, %{"required" => ["if_answered"]}],
          "properties" => %{
            "patience_ms" => %{"type" => "integer", "minimum" => 100, "maximum" => 60000},
            "if_waiting" =>
              Map.put(
                @uuid,
                "description",
                "Same-session microphone log to play if simulated speech falls below threshold."
              ),
            "if_answered" =>
              Map.put(
                @uuid,
                "description",
                "Same-session microphone log to play when simulated speech reaches threshold."
              ),
            "after_tool" => %{
              "type" => "string",
              "minLength" => 1,
              "maxLength" => 255,
              "description" =>
                "Count only audio generated after returning this function's result during the step."
            }
          }
        }
      }
    }
  }
  @voice_args %{
    "session_id" => @id,
    "log_id" => @uuid,
    "provider_key_id" => @uuid,
    "model" => %{"type" => "string"},
    "system_prompt" => %{
      "type" => "string",
      "description" => "Replace system instructions. Empty clears."
    },
    "voice" => %{
      "type" => "string",
      "description" =>
        "OpenAI Realtime only. Defaults to marin. Omit setup and thinking_level on OpenAI.",
      "enum" => ~w(alloy ash ballad coral echo sage shimmer verse marin cedar)
    },
    "thinking_level" => %{
      "type" => "string",
      "enum" => ~w(minimal low medium high),
      "description" =>
        "gemini-4-live supports all four levels. Omit on gemini-3.8-live. Extended Thinking supports low, medium and high."
    },
    "tool_mode" => %{
      "type" => "string",
      "enum" => ~w(recorded live disabled),
      "default" => "recorded"
    },
    "setup" => %{
      "type" => "object",
      "description" =>
        "CamelCase Gemini Live setup overrides including generationConfig, realtimeInputConfig, tools (functionDeclarations), toolConfig and proactivity. Nested objects merge. Audio and transcription enabled."
    }
  }
  alias DodoRouter.Traces.{Continuity, MemoryReview}
  @memory_read ~w(logs:read logs:read_bodies)
  @memory_write @memory_read ++ ["evals:write"]
  @judge_fields ~w(session_id provider_key_id model history question answer criteria budget_usd)
  @judge_schema Map.merge(
                  Map.new(
                    ~w(history question answer criteria),
                    &{&1, %{"type" => "string", "maxLength" => 4096}}
                  ),
                  %{
                    "session_id" => @id,
                    "provider_key_id" => @uuid,
                    "model" => %{"type" => "string"},
                    "budget_usd" => %{
                      "type" => "number",
                      "exclusiveMinimum" => 0,
                      "maximum" => 100
                    }
                  }
                )
  @tools [
    {"get_memory_findings", "Inspect memory continuity",
     "Free. Reconnect evidence, diagnostic confidence, client timeout and separate live and retrospective indexing counts for a single session. Does not infer answer quality.",
     @memory_read, ["session_id"], %{"session_id" => @id}},
    {"preview_memory_judge", "Preview an excerpt review",
     "No inference. Select a priced model and explicitly supply authorized history, question, answer and criteria (4 KiB each). Returns a one-use preview_id valid ten minutes and estimated list USD. No automatic transcript export.",
     @memory_write, @judge_fields, @judge_schema},
    {"run_memory_judge", "Run a paid memory review",
     "After explicit approval, repeat preview arguments and include preview_id and confirm_paid=true. Sends the four excerpts to the selected provider once. Budget gates estimated list cost, not provider billing. Saves a potentially sensitive assessment, not the input excerpts.",
     @memory_write, @judge_fields ++ ~w(preview_id confirm_paid),
     Map.merge(@judge_schema, %{
       "preview_id" => %{"type" => "string"},
       "confirm_paid" => %{"type" => "boolean", "const" => true}
     })},
    {"list_memory_reviews", "Review memory assessments",
     "Latest 20 saved assessments with suspected memory issues, token usage, list costs and human reviews for this conversation.",
     @memory_read ++ ["evals:read"], ["session_id"], %{"session_id" => @id}},
    {"replay_voice_turn", "Replay one recorded voice question",
     "Paid replay of an original Gemini Live log_id with complete saved 16 kHz microphone input. Choose a Google key and turn-based Gemini Live model or an OpenAI API or openai-codex OAuth connection and GPT Realtime model. For gemini-live-duplex-1 or gpt-live-1.2 use replay_voice_session instead. The target receives audio, instructions, history and tool data. Reconstruct preceding same-router transcript and tool context. Poll get_voice_replay. Recorded matches exact names and arguments. Live requires your experimental backend to submit results through MCP within 30 seconds per round.",
     @voice_write, ~w(session_id log_id provider_key_id model), @voice_args},
    {"replay_voice_session", "Replay a continuous voice session",
     "Paid. Stream up to ten minutes of saved 16 kHz Live microphone clips with original timing into a fresh Gemini Live, gemini-live-duplex-1, OpenAI Realtime or gpt-live-1.2 session. Use one router and listener. Live tools are the default and require saved function declarations. For gpt-live-1.2 supply a separately billed gpt_live_backend for live tools or set tool_mode to disabled. Full duplex bills silence, estimates turns and accepts system_prompt but no voice, thinking_level or setup overrides. Sends audio, setup and new tool results to the chosen provider. No original answers or history. Poll get_voice_replay during live searches and submit each current round within 30 seconds. Speech may cancel pending rounds. Use an isolated application backend. Historical mode keeps recorded input. For counterfactual mode supply listener rules to choose recorded follow-ups based on simulated playout. No device playback evidence.",
     @voice_write, ~w(session_id provider_key_id model),
     @voice_args
     |> Map.delete("log_id")
     |> Map.put("gpt_live_backend", %{
       "type" => "string",
       "maxLength" => 128,
       "description" =>
         "Required separately billed Responses model for GPT-Live live tools only. Never inherited from production."
     })
     |> Map.put("mode", %{
       "type" => "string",
       "enum" => ~w(historical counterfactual),
       "default" => "historical"
     })
     |> Map.put("listener", @listener)
     |> Map.put("tool_mode", %{
       "type" => "string",
       "enum" => ~w(live disabled),
       "default" => "live"
     })},
    {"report_voice_playback", "Report simulated application playback",
     "For counterfactual listener.playback_source application, send one transition in the current get_voice_replay playback_window. Server receipt time drives the listener, even while tools run. Start one unique audio_id, then complete or interrupt it. Discard only unstarted clips. No actual device evidence. Up to 128 IDs per step.",
     @voice_write, ~w(replay_id step name audio_id),
     %{
       "replay_id" => @uuid,
       "step" => %{"type" => "integer", "minimum" => 1, "maximum" => 32},
       "name" => %{
         "type" => "string",
         "enum" => ~w(playback.started playback.completed playback.interrupted playback.discarded)
       },
       "audio_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
     }},
    {"get_voice_replay", "Read a voice experiment",
     "Poll by replay_id. An open application playback_window includes step, offset_ms, deadline_ms and active_audio_id. Completed counterfactual runs return mode, listener assumptions and simulated listener_decision events. Continuous runs include timeline with input offsets, interruptions, tool activity and generated audio positions on completion. Returns target provider and model, status, warnings and outstanding calls, or generated log_id, transcript, combined usage, usage_segments, timing and estimated cost_usd. On completion provider_key_slug identifies the connection type. Codex Realtime plan runs report cost_usd zero and list_cost_usd at API rates when known. Check warnings for excluded tokens. Use get_audio with router, log_id as id and side output to listen. Never starts another request.",
     ~w(logs:read logs:read_bodies), ["replay_id"], %{"replay_id" => @uuid}},
    {"submit_voice_tool_results", "Respond to a live voice experiment",
     "Continue one paid replay. Send the complete pending round once, with one result per call ID and JSON object responses. Limit 64 KiB. Only use experimental backends.",
     @voice_write, ~w(replay_id round_id results),
     %{
       "replay_id" => @uuid,
       "round_id" => @uuid,
       "results" => %{
         "type" => "array",
         "minItems" => 1,
         "items" => %{
           "type" => "object",
           "required" => ~w(id response),
           "properties" => %{"id" => %{"type" => "string"}, "response" => %{"type" => "object"}}
         }
       }
     }},
    {"list_conversations", "List conversations",
     "Find recent conversations across authorized routers, including app-only traces. Search q by name, session ID or router. Filter by router count, failed requests, app-reported interruptions/cancellations or playback starts. Returns timing, counts and known cost_usd. Check unpriced_requests. Use next_offset for more.",
     @read, [],
     Map.merge(@pages, %{
       "q" => %{"type" => "string"},
       "filter" => %{"type" => "string", "enum" => Conversations.filters()}
     })},
    {"get_session_timeline", "Inspect conversation timeline",
     "All visible routers on one clock. For GPT-Live use summary.cost_usd for the known session estimate and summary.gpt_live for connected seconds, audio_usd, delegation_usd, other_usd, provisional and delegation_incomplete. Check unpriced_requests. Includes historical estimates reconstructed at current rates. Continuous voice replay offsets are relative to the replay request start. Simulated playback does not count as device playback. xAI requests include reported X and web search counts. Tool calls, definitions, tool choice and source URLs require logs:read_bodies. Synthesis attributes include output_format, characters and reported character_cost when available. Use next_offset for more. logs:read_bodies reveals app attributes and transcripts. Use get_audio separately. A truncated trace is incomplete.",
     @read, ["session_id"], @base},
    {"get_application_events", "Read application events",
     "Application events including OTLP spans, playback acknowledgements and app-reported context lifecycle and memory availability. Join cause_id to event_id. Attributes require logs:read_bodies.",
     @read, ["session_id"], @base},
    {"get_playback_history", "Inspect playback acknowledgments",
     "Recorded audio delivery, playback positions, completion, interruption and discard events. Attributes require logs:read_bodies.",
     @read, ["session_id"], @base},
    {"get_interruption_history", "Inspect interruptions",
     "Cancellations, discarded playback and interruptions, including standalone interrupted markers in continuous voice replays. Inspect the full timeline for related tool_cancelled events. Device positions require logs:read_bodies.",
     @read, ["session_id"], @base},
    {"get_related_requests", "Inspect related requests",
     "Requests across routers. Optionally filter by span_id for that span and descendants. Open log_id with get_log on its router.",
     @read, ["session_id"], Map.put(@base, "span_id", %{"type" => "string"})},
    {"compare_sessions", "Compare conversations",
     "Compare recorded time to first reported playback, interruptions and cost. Missing playback evidence means unknown.",
     @read, ["session_id", "other_session_id"],
     %{"session_id" => @id, "other_session_id" => @id}},
    {"replay_session", "Export recorded replay",
     "Recorded inputs and source_digest for the replay SDK. Require the same digest on every page. Merge pages in order using next_offset. No provider calls. Use fork_session for paid text experiments or replay_voice_turn for a recorded Gemini question on Google or OpenAI. Use replay_voice_session for continuous replay.",
     ["logs:read", "logs:read_bodies"], ["session_id"], @base},
    {"list_experiments", "List saved experiments",
     "Newest saved text forks and application simulations available across the granted routers.",
     @read, [], @pages},
    {"get_experiment", "Read a saved experiment",
     "Return text fork measurements and log IDs or an imported application comparison against the recording. No provider calls.",
     @read, ["id"], %{"id" => %{"type" => "string"}}},
    {"save_application_experiment", "Save external replay results",
     "Score a complete local adapter candidate against its replay_session source_digest. Saves aggregate measurements only. Never executes code or contacts a provider.",
     ["logs:read", "logs:read_bodies", "evals:write"],
     ~w(session_id source_digest name adapter candidate),
     %{
       "session_id" => @id,
       "source_digest" => %{"type" => "string"},
       "name" => %{"type" => "string", "description" => "Experiment name, up to 120 bytes."},
       "adapter" => %{
         "type" => "string",
         "description" => "Local adapter revision, up to 120 bytes."
       },
       "candidate" => %{
         "type" => "object",
         "required" => ~w(session_id mode events),
         "properties" => %{
           "session_id" => @id,
           "mode" => %{"type" => "string", "enum" => ~w(deterministic counterfactual)},
           "events" => %{
             "type" => "array",
             "minItems" => 1,
             "maxItems" => 10000,
             "items" => %{
               "type" => "object",
               "required" => ~w(id name offset_ms),
               "properties" => %{
                 "id" => %{"type" => "string"},
                 "name" => %{"type" => "string"},
                 "offset_ms" => %{"type" => "integer", "minimum" => 0},
                 "attributes" => %{"type" => "object"}
               }
             }
           }
         }
       }
     }},
    {"compare_experiments", "Compare application experiments",
     "Compare two imported simulations on the same source and replay mode. Delta is other_id minus id. Missing playback is reported separately.",
     @read, ~w(id other_id),
     %{"id" => %{"type" => "string"}, "other_id" => %{"type" => "string"}}},
    {"fork_session", "Run a paid model experiment",
     "Save a named experiment with up to ten original text log IDs. Independent (default) preserves relative start offsets within 20 seconds. Stateful runs contiguous plain text turns sequentially using candidate replies. Calls a provider and costs money. For voice use replay_voice_turn or replay_voice_session. No application actions.",
     ["logs:read", "evals:write"], ~w(session_id log_ids provider_key_id model),
     %{
       "session_id" => @id,
       "log_ids" => %{
         "type" => "array",
         "minItems" => 1,
         "maxItems" => 10,
         "items" => %{"type" => "string"}
       },
       "provider_key_id" => %{"type" => "string"},
       "model" => %{"type" => "string"},
       "mode" => %{"type" => "string", "enum" => ["independent", "stateful"]},
       "name" => %{"type" => "string", "description" => "Optional label, up to 120 bytes."},
       "system_prompt" => %{"type" => "string"}
     }}
  ]
  @names Enum.map(@tools, &elem(&1, 0))
  def names, do: @names

  def definitions do
    for {name, title, description, scopes, required, properties} <- @tools do
      %{
        name: name,
        title: title,
        description: description,
        scopes: scopes,
        schema: %{"type" => "object", "required" => required, "properties" => properties}
      }
    end
  end

  def call(name, principal, args) do
    scope = Scope.for_user(principal.user)
    routers = Agents.routers_for(principal.user, principal)
    ids = Enum.map(routers, & &1.id)
    bodies = Principal.allows?(principal, "logs:read_bodies")
    opts = [router_ids: ids, bodies: bodies, dashboard: false]
    offset = Map.get(args, "offset", 0)
    limit = Map.get(args, "limit", 50)
    id = args["session_id"]
    q = Map.get(args, "q", "")

    cond do
      not (is_integer(offset) and offset in 0..2_000_000 and is_integer(limit) and limit in 1..100) ->
        {:error, "Use a nonnegative offset and a limit from 1 to 100."}

      not is_binary(q) ->
        {:error, "q must be text."}

      name in ~w(get_memory_findings list_memory_reviews preview_memory_judge run_memory_judge) ->
        if is_binary(id) and byte_size(id) in 1..255 do
          result =
            case name do
              "get_memory_findings" -> Continuity.fetch(scope, ids, id)
              "list_memory_reviews" -> {:ok, %{reviews: MemoryReview.list(scope, ids, id)}}
              "preview_memory_judge" -> MemoryReview.preview(scope, ids, args)
              "run_memory_judge" -> MemoryReview.run(scope, ids, args)
            end

          with {:ok, value} <- result do
            {:ok, value,
             %{
               target_type: "session",
               target_id: id,
               returned_bodies: name != "preview_memory_judge"
             }}
          end
        else
          {:error, "Choose a session."}
        end

      name in ~w(replay_voice_turn replay_voice_session get_voice_replay report_voice_playback submit_voice_tool_results) ->
        alias DodoRouter.Traces.VoiceReplay

        result =
          case name do
            "replay_voice_session" -> VoiceReplay.start_session(scope, ids, args)
            "replay_voice_turn" -> VoiceReplay.start(scope, ids, args)
            "report_voice_playback" -> VoiceReplay.report_playback(scope, ids, args)
            "get_voice_replay" -> VoiceReplay.get(scope, ids, args["replay_id"])
            "submit_voice_tool_results" -> VoiceReplay.submit(scope, ids, args)
          end

        with {:ok, value} <- result do
          {:ok, value,
           %{
             target_type: "voice_replay",
             target_id: value.replay_id,
             returned_bodies: name == "get_voice_replay"
           }}
        end

      name == "compare_experiments" ->
        ApplicationRun.compare_runs(scope, ids, args["id"], args["other_id"])

      name == "save_application_experiment" ->
        ApplicationRun.save(scope, routers, args)

      name == "list_experiments" ->
        rows = Experiment.list(scope, ids, limit + 1, offset)

        {:ok,
         %{
           experiments: Enum.take(rows, limit),
           next_offset: if(length(rows) > limit, do: offset + limit)
         }}

      name == "get_experiment" ->
        Experiment.get(scope, ids, args["id"])

      name == "list_conversations" and
          Map.get(args, "filter", "all") not in Conversations.filters() ->
        {:error, "Choose a listed conversation filter."}

      name == "list_conversations" ->
        rows =
          Conversations.list(scope, ids, q, limit + 1, offset, Map.get(args, "filter", "all"))

        {:ok,
         %{
           conversations: Enum.take(rows, limit),
           next_offset: if(length(rows) > limit, do: offset + limit)
         }}

      not is_binary(id) or id == "" ->
        {:error, "A session_id is required."}

      name == "fork_session" ->
        target = %{
          provider_key_id: args["provider_key_id"],
          model: args["model"],
          name: args["name"],
          mode: args["mode"],
          system_prompt: args["system_prompt"]
        }

        with {:ok, result} <- Experiment.run(scope, id, args["log_ids"], target, ids) do
          result =
            update_in(result.comparisons, fn rows ->
              Enum.map(rows, fn row ->
                row
                |> Map.update!(:original_cost_usd, &number/1)
                |> Map.update!(:replay_cost_usd, &number/1)
              end)
            end)

          {:ok, result, %{target_type: "session", target_id: id}}
        end

      name == "compare_sessions" ->
        with other when is_binary(other) <- args["other_session_id"],
             {:ok, a} <- Timeline.fetch(scope, id, opts),
             {:ok, b} <- Timeline.fetch(scope, other, opts) do
          {:ok, %{sessions: Enum.map([a, b], &Map.drop(&1, [:events, :next_offset]))}}
        else
          {:error, _} = error -> error
          _ -> {:error, "Supply other_session_id."}
        end

      true ->
        with {:ok, trace} <- Timeline.fetch(scope, id, opts) do
          trace =
            if name == "replay_session",
              do: Map.put(trace, :source_digest, ApplicationRun.digest(trace)),
              else: trace

          events = filter(trace.events, name, args)
          page = Enum.slice(events, offset, limit)
          next = if length(events) > offset + limit, do: offset + limit

          {:ok, %{trace | events: page, next_offset: next},
           %{target_type: "session", target_id: id, returned_bodies: bodies}}
        end
    end
  end

  defp number(nil), do: nil
  defp number(cost), do: Decimal.to_float(cost)

  defp filter(events, "get_application_events", _),
    do: Enum.filter(events, &Map.has_key?(&1, :event_id))

  defp filter(events, "get_playback_history", _),
    do:
      Enum.filter(
        events,
        &(Map.has_key?(&1, :event_id) and
            (&1.name == "audio.delivered" or String.starts_with?(&1.name, "playback.")))
      )

  defp filter(events, "get_interruption_history", _),
    do: Enum.filter(events, &Timeline.interruption?/1)

  defp filter(events, "get_related_requests", args) do
    graph = Enum.group_by(events, & &1.parent_span_id, & &1.span_id)
    spans = if is_binary(args["span_id"]), do: descend([args["span_id"]], graph, MapSet.new())

    Enum.filter(events, fn e ->
      e.name == "request" and not Map.has_key?(e, :event_id) and
        (is_nil(spans) or e.span_id in spans)
    end)
  end

  defp filter(events, _, _), do: events

  defp descend([], _, seen), do: seen

  defp descend([id | rest], graph, seen) do
    if is_nil(id) or id in seen,
      do: descend(rest, graph, seen),
      else: descend(Map.get(graph, id, []) ++ rest, graph, MapSet.put(seen, id))
  end
end
