defmodule DodoRouter.MCP.Tools do
  @moduledoc """
  The tools an agent can call over MCP, and what they do.

  Kept separate from the transport so the interesting half — which scope a tool
  needs, what it returns, how a router argument is resolved — is testable
  without constructing JSON-RPC envelopes.

  These call the contexts directly. The MCP server runs in-process; going out
  over HTTP to our own API would buy nothing and add a hop that can fail on its
  own.
  """

  alias DodoRouter.Agents
  alias DodoRouter.Agents.Principal
  alias DodoRouter.Applications.Investigation
  alias DodoRouter.{Evaluations, Logs, Providers, Recordings, Replays}
  alias DodoRouter.Proxy.Adapter.Registry

  @output_preview 2_000

  # Read at compile time from the source tree rather than `priv` at runtime:
  # the guide has to be there for a release too, and a missing file should fail
  # the build, not the first agent that asks for it.
  @guide_path Path.expand("../../../priv/agent/evals_guide.md", __DIR__)
  @external_resource @guide_path
  @guide File.read!(@guide_path)

  @router_arg %{
    "type" => "string",
    "description" =>
      "Router slug. Optional when this token reaches exactly one router; required otherwise. Use list_routers to see them."
  }

  @end_user_arg %{
    "type" => ["string", "null"],
    "description" =>
      "Exact ID from the proxy request’s X-Dodo-User-Id header. Pass null for untagged traffic. Omit for every user."
  }

  @voice_diagnostics "With logs:read, voice.failures lists attempt, stage, reason and optional http_status or close_code. " <>
                       "Read provider_param for a recognized rejected field, provider_type and provider_status independently. " <>
                       "provider_code_state is reported for an explicit provider_code, absent for missing or null, unlisted for withheld, or legacy for an older ambiguous code, type or status. " <>
                       "A reported credit_balance_exhausted means the OpenAI API organization is out of prepaid credits. Pause retries until its balance is restored. " <>
                       "Only allowlisted values are retained. Check voice.outcome separately from voice.usage, which describes billing only. "

  @pipeline_tools DodoRouter.Pipelines.Tools.names()
  @trace_tools DodoRouter.Traces.Tools.names()
  @definitions [
    %{
      name: "get_guide",
      title: "How to evaluate models",
      description:
        "Read this first. OAuth connection settings and the full workflow for comparing models on your own traffic — how to pick a source request, write criteria that can fail, choose a judge, and read the scores without fooling yourself. Tool descriptions say what each call does; this says what makes the numbers mean anything.",
      scopes: [],
      schema: %{"type" => "object", "properties" => %{}}
    },
    %{
      name: "list_routers",
      title: "List routers",
      description:
        "Every reachable router with its applications (id and name). Pass application_id to list_opportunities for evidence and next steps. Routers can be shared. Group by application ID and pass the selected router slug to router tools. Application proxy clients use /a/{application_id} with X-Dodo-Route set to that slug and an application key authorized for that route or its existing router key.",
      scopes: [],
      schema: %{"type" => "object", "properties" => %{}}
    },
    %{
      name: "list_opportunities",
      title: "Find improvements for an application",
      description:
        "Start here to decide what to investigate or test. Pass application_id from list_routers. Compares recent production failures, recoveries, first-byte wait and list cost with the previous day on reachable routes. With logs:read_bodies and evals:read, also suggests experiments on captured requests. Each opportunity explains the evidence, decision and next_call (tool and arguments) for inspecting logs or estimating a blind trial. An optional impact_call checks a recent routing change. No provider calls or routing changes. Use previous_call for the prior window and trial_id for a related test idea when available.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{"application_id" => %{"type" => "string", "format" => "uuid"}},
        "required" => ["application_id"]
      }
    },
    %{
      name: "list_routing_changes",
      title: "List routing changes",
      description:
        "Read the newest 20 routing changes per page on reachable routers in an application. Use application_id from list_routers. Includes before and after settings, positions that changed connections and a dashboard URL. Legacy after settings may be null. Increment page while more is true. Pass change_id to get_routing_change_impact. No credential IDs or bodies.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "application_id" => %{"type" => "string", "format" => "uuid"},
          "page" => %{"type" => "integer", "minimum" => 1, "maximum" => 100_000, "default" => 1}
        },
        "required" => ["application_id"]
      }
    },
    %{
      name: "get_routing_change_impact",
      title: "Compare traffic before and after a routing change",
      description:
        "Use application_id and change_id from list_routing_changes. Returns the saved change, dashboard URL and observed production traffic before and after it. Compare failures and recoveries against requests and check timed and priced sample counts for median time to first byte and mean list cost. Shared routes include all production traffic. Read-only. No bodies or credentials.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "application_id" => %{"type" => "string", "format" => "uuid"},
          "change_id" => %{"type" => "string", "format" => "uuid"}
        },
        "required" => ~w(application_id change_id)
      }
    },
    %{
      name: "list_application_incidents",
      title: "List application incidents",
      description:
        "Latest eight clusters of failed or recovered production requests in the past 24 hours on authorized routers in an application. Use application_id from list_routers. Pass router_id, first and last unchanged to get_application_incident.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{"application_id" => %{"type" => "string"}},
        "required" => ["application_id"]
      }
    },
    %{
      name: "get_application_incident",
      title: "Inspect affected requests",
      description:
        "Inspect an inclusive incident window from list_application_incidents. Returns production totals, failed and recovered counts, distinct affected session count, reasons and 20 affected request IDs with session IDs, first attempt, final model and latency, newest first. Pass router and a row id to get_log. No bodies or previews. Increment page while more is true.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "application_id" => %{"type" => "string"},
          "router_id" => %{"type" => "string"},
          "first" => %{"type" => "string", "format" => "date-time"},
          "last" => %{"type" => "string", "format" => "date-time"},
          "page" => %{"type" => "integer", "minimum" => 1, "default" => 1}
        },
        "required" => ~w(application_id router_id first last)
      }
    },
    %{
      name: "list_logs",
      title: "List requests",
      description:
        "Recent requests this router served, with model, tokens, cost and latency. " <>
          "`evaluable` says whether a request can be replayed into an evaluation. " <>
          @voice_diagnostics <>
          "Realtime rows include /v1/live and /v1/realtime turns and setup failures. GPT-Live and Gemini Live Duplex 1 infer boundaries after 900 ms without active audio or model captions. Duplex ignores low-level noise for timing. Its usage snapshots are cumulative. Gemini Live turns, including those bridged to OpenAI, appear in flight on the dashboard. Open a linked request from Conversations for saved voice transcripts. " <>
          "Use session_id and provider (openai or google) to find them. Use replay_voice_session for historical or counterfactual microphone replay on Gemini Live, Gemini Duplex, GPT Realtime or GPT-Live with live application tools. Use report_voice_playback for simulated application playback. Use replay_voice_turn for a saved Gemini microphone question on Gemini Live or OpenAI Realtime. " <>
          "Dashboard Playground calls are excluded from this list. Use get_log with their log ID. " <>
          "`total` counts every match, so a capped page is never mistaken for the whole " <>
          "answer. This is also the drill-down for every aggregate tool: feed a spend " <>
          "row's model, a session's id, or a recording's id back in as filters to see " <>
          "the requests behind any number.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "limit" => %{
            "type" => "integer",
            "description" => "Max 100. Defaults to 20."
          },
          "status" => %{
            "type" => "string",
            "description" => "success, fallback or error."
          },
          "model" => %{
            "type" => "string",
            "description" => "Filter by served model."
          },
          "provider" => %{
            "type" => "string",
            "description" => "Filter by serving provider."
          },
          "end_user_id" => @end_user_arg,
          "session_id" => %{
            "type" => "string",
            "description" => "Only requests tagged with this session id (see list_sessions)."
          },
          "recording_id" => %{
            "type" => "string",
            "description" => "Only requests captured by this recording (see list_recordings)."
          },
          "since" => %{
            "type" => "string",
            "description" => "ISO 8601 lower bound on when the request was served."
          },
          "until" => %{
            "type" => "string",
            "description" => "ISO 8601 upper bound on when the request was served."
          }
        }
      }
    },
    %{
      name: "list_sessions",
      title: "List sessions",
      description:
        "Sessions this router has served, newest activity first — a session groups the " <>
          "requests a client tagged with one X-Session-Id (one agent conversation, one " <>
          "user question). Each row carries request_count, tokens, avg latency, and cost " <>
          "as two figures: cost_usd (actually metered) and list_cost_usd (the same tokens " <>
          "at pay-as-you-go API prices — the comparable number on plan keys).",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "limit" => %{
            "type" => "integer",
            "description" => "Max 100. Defaults to 20."
          },
          "hours" => %{
            "type" => "integer",
            "description" => "Only sessions with activity in the last N hours; omit for all."
          }
        }
      }
    },
    %{
      name: "get_session",
      title: "Get one session's aggregates",
      description:
        "Aggregate stats for one session id: request count, tokens, latency, error split, " <>
          "first/last request, and cost as cost_usd + list_cost_usd separately — the shape " <>
          "for writing \"this question cost $1.40\" back onto your own records. Answers " <>
          "consistently while the session is still in flight: the numbers cover what has " <>
          "been served so far, and an id with no requests yet returns zeros, never an " <>
          "error. token_attribution says what the session's input tokens were made of — " <>
          "\"tool results are 60%, mostly one Read\" is the number that tells you what to " <>
          "fix. Drill down with list_logs {session_id}.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "required" => ["session_id"],
        "properties" => %{
          "router" => @router_arg,
          "session_id" => %{"type" => "string"}
        }
      }
    },
    %{
      name: "list_recordings",
      title: "List recordings",
      description:
        "Capture windows of real traffic on this router — an operator starts one, the " <>
          "product runs, and every request served while it was recording is captured. Pass a " <>
          "recording's id to create_eval as recording_id to benchmark that whole capture in " <>
          "one evaluation: candidates answer real production traffic, not a hand-picked " <>
          "request. request_count counts everything captured; which requests can actually be " <>
          "replayed is decided at create_eval time.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "limit" => %{
            "type" => "integer",
            "description" => "Max 100. Defaults to 20."
          }
        }
      }
    },
    %{
      name: "get_recording",
      title: "Get one recording's aggregates",
      description:
        "Aggregate stats for one capture window: request count, tokens, latency, success " <>
          "split, and cost as total_cost_usd (actually metered) + total_list_cost_usd (the " <>
          "same traffic at API list prices) separately. Drill down with list_logs " <>
          "{recording_id}; benchmark the capture with create_eval {recording_id}.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{
          "router" => @router_arg,
          "id" => %{
            "type" => "string",
            "description" => "Recording id from list_recordings."
          }
        }
      }
    },
    %{
      name: "get_spend",
      title: "Router spend",
      description:
        "Requests, tokens, metered cost_usd and pay-as-you-go list_cost_usd over a window. " <>
          "Group by served model and provider (default), or end_user to rank callers. " <>
          "Untagged requests share a null end_user_id. An end-user cost total is null if any " <>
          "request lacks that price. Pass the grouping fields to list_logs to inspect requests.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "group_by" => %{
            "type" => "string",
            "enum" => ["model", "end_user"],
            "default" => "model"
          },
          "end_user_id" => @end_user_arg,
          "basis" => %{
            "type" => "string",
            "enum" => ["actual", "list"],
            "description" =>
              "End-user ranking only. Defaults to actual. Unknown totals sort last."
          },
          "limit" => %{
            "type" => "integer",
            "description" => "End-user ranking only. Defaults to 20. Max 100."
          },
          "hours" => %{
            "type" => "integer",
            "description" => "Window size in hours, 1-720. Defaults to 24."
          }
        }
      }
    },
    %{
      name: "get_cache_stats",
      title: "Prompt-cache stats",
      description:
        "How well prompt caching is working over a window: hit rate, cache-read and " <>
          "cache-write tokens, and how many requests hit the cache at all. A falling hit " <>
          "rate on an agent workload usually means something volatile slipped into the " <>
          "cached prefix; list_logs over the same window finds the requests to inspect.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "hours" => %{
            "type" => "integer",
            "description" => "Window size in hours, 1-720. Defaults to 24."
          }
        }
      }
    },
    %{
      name: "get_log",
      title: "Get one request",
      description:
        "One request in full. Prompt and response text requires the logs:read_bodies scope; " <>
          "without it those fields come back marked as withheld rather than missing. " <>
          "For native xAI Responses, read request_body.tools and tool_choice, response_body.output for calls and URL annotations, usage.server_side_tool_usage_details for x_posts_fetched and x_users_fetched, and dodo_stream_events (check dodo_stream_events_truncated). " <>
          "For ElevenLabs speech, inspect request_body.voice_settings and response_body.status, output_format, characters (input), character_cost (provider units when reported) and provider_request_id. " <>
          "Live OpenAI Realtime including Gemini-bridged traffic uses provider openai for API keys and eligible Codex OAuth connections. Codex plan turns report zero marginal cost. Compare list_cost_usd where priced. " <>
          "For GPT-Live 1.2 via Gemini, response_body.bridge is gemini_live_to_gpt_live. Inspect usage.seconds (incremental), boundary (inferred output_gap or socket_close), finalized and backend_tokens. For GPT-Live costs use get_session_timeline summary.gpt_live and summary.cost_usd, including older logs with no stored estimate. These are not native turn boundaries. For Gemini clients served by OpenAI Realtime, response_body.bridge is gemini_live_to_openai. Inspect request_body.setup, timeline and accumulated response_body.usage across tool rounds. " <>
          "Gemini Live response_body.stream_timing pairs columns with frames for upstream arrival, dispatch and local send offsets in microseconds, PCM duration, mailbox depth and pending socket bytes. Check dropped. Local writes do not confirm receipt. " <>
          "For reconnects, response_body.continuity.status distinguishes fresh, native_resumed and context_sent. turns counts transcript turns sent at setup, never confirmed recall. For realtime turns, response_body holds status and reported usage (OpenAI usage or Gemini usageMetadata). " <>
          "Read transcript.input for the user's speech and transcript.output for the model's reply when supplied. " <>
          "OpenAI input transcription can arrive after the turn is logged. Each side is capped at 64 KiB per turn. " <>
          "truncation_flags identifies clipped sides. " <>
          "For OpenAI Realtime tools, inspect request_body.session, request_body.response_create, response_body.tool_calls and response_body.tool_results. " <>
          "With logs:read_bodies, new Gemini Live turns and voice replays include response_body.timeline in router-observed order. " <>
          "Optional Gemini and replay response_body.audio_capture reports saved, partial or unavailable per input/output side. Use get_audio with logs:read_audio for the WAV. " <>
          "Event types include text_forwarded, input_transcript, output_transcript, first_reply_audio, tool_call, tool_response, tool_call_cancellation and turn_completed. " <>
          @voice_diagnostics <>
          "For explicit full-duplex shutdown inspect response_body.dodoEnded.outcome (completed, cancelled, unconfirmed, error, timeout) and usage (final, provisional, unavailable audio duration). Absent means unknown. Close code 1000 alone cannot confirm success. " <>
          "Events carry a UTC at timestamp and offset_ms from the first event in the turn. For GPT-Live and Gemini Duplex, turn_completed can mark an inferred pause or socket_close. Check usage.boundary or usageMetadata.boundary. Exclude session_closed from spoken turn counts. For Duplex use the final usageMetadata.cumulativeUsage.totalAudioSeconds once. Missing means unknown. " <>
          "Check truncation_flags for timeline_truncated before inferring that an event was absent. " <>
          "Read Gemini tool definitions and options in request_body.setup.tools and toolConfig. gemini_tools_truncated flags incomplete tool settings. " <>
          "Read the Gemini Live setup prompt in request_body.setup.systemInstruction.parts[].text with body access. " <>
          "An empty setup supplied no instruction text on this connection. Older turns can have a null request body. " <>
          "truncation_flags includes gemini_system_instruction_truncated when the captured prompt was clipped. " <>
          "token_attribution buckets the input tokens by what the context was made of " <>
          "(system / tools / history / tool_results with a by_tool split / file_contents) " <>
          "and by cache position — allocated pro-rata against the billed total, so shares " <>
          "are trustworthy; per-bucket absolutes are estimates, not tokenizer output. " <>
          "cache_diagnosis reports privacy-safe structural changes against an earlier request " <>
          "in the same session, with observation, cause, confidence, first_change " <>
          "(one-based item index), and previous_log_id. It does not require body access. " <>
          "current/previous include provider-key identity, endpoint and cache-key hashes, " <>
          "requested retention, actual attempt times and other in-flight router request counts; " <>
          "changes names differing routing/settings fields and matched_messages counts the unchanged prefix. " <>
          "Expiry and races are inferences; zero cache reads do not prove cache eligibility.",
      scopes: ["logs:read"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{
          "router" => @router_arg,
          "id" => %{
            "type" => "string",
            "description" =>
              "Log ID or the x-request-id response header from a logged model call."
          }
        }
      }
    },
    %{
      name: "get_audio",
      title: "Get a voice recording",
      description:
        "Retrieve one saved Gemini Live, voice replay or speech synthesis clip as an MCP audio/wav content block. Choose input (microphone) or output (Gemini, bridged OpenAI, OpenAI replay or TTS). Requires logs:read and logs:read_audio. No transcript or body access needed. Status partial indicates an incomplete clip. Recording must have been enabled on the original connection.",
      scopes: ["logs:read", "logs:read_audio"],
      schema: %{
        "type" => "object",
        "required" => ["id", "side"],
        "properties" => %{
          "router" => @router_arg,
          "id" => %{
            "type" => "string",
            "description" => "Turn log ID or request ID."
          },
          "side" => %{"type" => "string", "enum" => ["input", "output"]}
        }
      }
    },
    %{
      name: "list_eval_targets",
      title: "List candidate models",
      description:
        "Provider keys and the models each can serve, with provider-specific list prices per million tokens from models.dev v2. A " <>
          "candidate is a provider_key_id plus a model. Models come from the synced catalog, so " <>
          "anything a provider has retired is already absent — a model missing here is not " <>
          "available to name. `billing` says whether a key is metered or a subscription plan. " <>
          "`health` is the key's standing from observed provider responses: \"valid\", " <>
          "\"unverified\" (no traffic observed yet), or \"invalid\"/\"quota_exceeded\" after " <>
          "consecutive auth/quota failures (with the provider's own error in `health_detail`) " <>
          "— a key that is \"invalid\"/\"quota_exceeded\" will refuse candidate and judge " <>
          "calls, so exclude it before planning runs. " <>
          "The unfiltered list spans every key × every model; `provider`, `model` and `limit` " <>
          "narrow it, and `truncated: true` marks a capped result.",
      scopes: ["evals:read"],
      schema: %{
        "type" => "object",
        "properties" => %{
          "router" => @router_arg,
          "provider" => %{
            "type" => "string",
            "description" => "Only keys for this provider slug (exact match, e.g. \"anthropic\")."
          },
          "model" => %{
            "type" => "string",
            "description" =>
              "Case-insensitive substring matched against model id and display name; " <>
                "keys left with no matching models are omitted."
          },
          "limit" => %{
            "type" => "integer",
            "minimum" => 1,
            "description" => "Maximum number of keys to return, after filtering."
          }
        }
      }
    },
    %{
      name: "list_evals",
      title: "List evaluations",
      description: "Evaluations created against this router's logs.",
      scopes: ["evals:read"],
      schema: %{"type" => "object", "properties" => %{"router" => @router_arg}}
    },
    %{
      name: "create_eval",
      title: "Create an evaluation",
      description: """
      Replay real requests against several models and score the answers with a judge model. The source is one log (request_log_id), a set of logs (request_log_ids), or a whole recording (recording_id) — a recording is the strongest basis, because the sample is production traffic nobody hand-picked.

      The model that served the source log (the incumbent) is added as a candidate automatically when you leave it out — a score only means something next to another score from the same rubric and judge. Pass include_incumbent: false to opt out. Write criteria that can fail: name the facts that must be right, the format, the length, and what must not appear. Set run=true to start it immediately.

      Pick a judge on a metered API key, not a subscription/coding-plan key. Plan credentials are issued for a vendor's own coding environment and may refuse or throttle calls made from anywhere else — as a candidate that costs you one data point, but as the judge it means no scores at all. list_eval_targets reports `billing` per key.

      Avoid putting the judge on the same provider key as a candidate: judging and generating through one account spends the same quota twice, and a rate-limited judge scores nothing. The result carries a warning (`shared_judge_key_label` / `warnings`) when this is the case.
      """,
      scopes: ["evals:write"],
      schema: %{
        "type" => "object",
        # Either a full definition, or a clone: from_eval_id carries every
        # missing field over from the source evaluation.
        "anyOf" => [
          %{
            "required" => [
              "request_log_id",
              "name",
              "criteria",
              "judge",
              "candidates"
            ]
          },
          %{
            "required" => [
              "request_log_ids",
              "name",
              "criteria",
              "judge",
              "candidates"
            ]
          },
          %{
            "required" => [
              "recording_id",
              "name",
              "criteria",
              "judge",
              "candidates"
            ]
          },
          %{"required" => ["from_eval_id"]}
        ],
        "properties" => %{
          "router" => @router_arg,
          "recording_id" => %{
            "type" => "string",
            "description" =>
              "Benchmark a whole recording (see list_recordings): every replayable captured " <>
                "request becomes a source log, evenly sampled across the capture in time " <>
                "order when more than 20 are replayable. The models that served the capture " <>
                "are added as candidates automatically (include_incumbent). Takes precedence " <>
                "over request_log_id and request_log_ids."
          },
          "from_eval_id" => %{
            "type" => "string",
            "description" =>
              "Clone an existing evaluation: criteria, examples, judge, candidates, " <>
                "repetitions and the source log carry over, and any argument passed " <>
                "alongside overrides its copy. Evaluations stay immutable — this creates " <>
                "a new one."
          },
          "request_log_id" => %{
            "type" => "string",
            "description" => "An evaluable log from list_logs."
          },
          "request_log_ids" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "minItems" => 1,
            "maxItems" => 20,
            "description" =>
              "Evaluate a SET of logs in one benchmark: every candidate answers every log, " <>
                "and the ranking aggregates across them — the score answers \"on my " <>
                "traffic\", not \"on this one request\". Runs = logs x candidates x " <>
                "repetitions, so mind the volume. Takes precedence over request_log_id."
          },
          "name" => %{"type" => "string"},
          "criteria" => %{
            "type" => "string",
            "description" =>
              "The rubric the judge scores against. Scores are on a 0-100 scale — write " <>
                "criteria in those terms; a judge answering on another scale fails the run " <>
                "rather than being silently rescaled."
          },
          "good_examples" => %{"type" => "string"},
          "bad_examples" => %{"type" => "string"},
          "judge" => %{
            "type" => "object",
            "required" => ["provider_key_id", "model"],
            "description" => "Use a strong model; its job is harder than the candidates'.",
            "properties" => %{
              "provider_key_id" => %{"type" => "string"},
              "model" => %{"type" => "string"}
            }
          },
          "candidates" => %{
            "type" => "array",
            "description" => "Models to compare. Include your incumbent.",
            "items" => %{
              "type" => "object",
              "required" => ["provider_key_id", "model"],
              "properties" => %{
                "provider_key_id" => %{"type" => "string"},
                "model" => %{"type" => "string"}
              }
            }
          },
          "repetitions" => %{
            "type" => "integer",
            "description" =>
              "Runs per candidate, 1-10. This is your variance estimate, not a quality boost. Defaults to 3."
          },
          "prompt_variants" => %{
            "type" => "array",
            "maxItems" => 10,
            "items" => %{
              "type" => "object",
              "required" => ["name"],
              "properties" => %{
                "name" => %{"type" => "string"},
                "system_prompt" => %{
                  "type" => ["string", "null"],
                  "description" =>
                    "Replaces the served request's system prompt (prepended if it had " <>
                      "none); null means as-served, so the baseline sits in the " <>
                      "comparison under its own name."
                },
                "message_patches" => %{
                  "type" => "array",
                  "items" => %{
                    "type" => "object",
                    "required" => ["index", "content"],
                    "properties" => %{
                      "index" => %{"type" => "integer", "minimum" => 0},
                      "content" => %{"type" => ["string", "array"]}
                    }
                  },
                  "description" =>
                    "Replaces the content of the message at each 0-based index of the " <>
                      "served request — e.g. swap a tool-result message for a compressed " <>
                      "version and measure whether reasoning survives. Compute the " <>
                      "transform yourself and send the result; the router never runs " <>
                      "client code. Indexes refer to the request as served (before any " <>
                      "system_prompt prepend); an index with no message behind it is " <>
                      "refused at creation, named. Same frozen history, one bit flipped."
                }
              }
            },
            "description" =>
              "Hold the model constant and vary the prompt: candidates x variants in one " <>
                "benchmark, one judge, one ranking row per (model x variant). The judge " <>
                "scores each answer against the request that run actually sent and never " <>
                "sees variant names. Runs multiply by the variant count."
          },
          "comparison_mode" => %{
            "type" => "string",
            "enum" => ["rubric", "next_action"],
            "description" =>
              "How the judge frames its verdict. \"rubric\" (default) scores each answer " <>
                "against the criteria alone. \"next_action\" is the per-decision preference " <>
                "test for recorded agent trajectories: each source log's request already " <>
                "carries the full frozen history (every real tool result), the candidate " <>
                "proposes ONE next action, and the judge compares it against what production " <>
                "actually did at that turn — better / equivalent / worse — without simulating " <>
                "anything after it. Rankings then carry a decisions rollup (\"candidate makes " <>
                "the better-or-equal move in N% of decisions\"). Requires every source log to " <>
                "have a stored, extractable response."
          },
          "run" => %{
            "type" => "boolean",
            "description" => "Start the benchmark now."
          },
          "include_incumbent" => %{
            "type" => "boolean",
            "description" =>
              "Default true: the model that served the source log is added as a candidate " <>
                "when absent, so every benchmark has its baseline. False leaves the " <>
                "candidate list exactly as given."
          }
        }
      }
    },
    %{
      name: "run_eval",
      title: "Run an evaluation",
      description:
        "Start or re-start the whole benchmark: every candidate, every repetition. Returns " <>
          "immediately; poll get_eval until running is false. This calls providers and spends " <>
          "money. After a partial failure, retry_eval repeats failed runs and can reuse stored " <>
          "candidate answers. A new judging call can incur a charge. Refused when the judge's " <>
          "key is already known to be out of quota or failing auth.",
      scopes: ["evals:write"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{
          "router" => @router_arg,
          "id" => %{"type" => "string"},
          "repetitions" => %{
            "type" => "integer",
            "minimum" => 1,
            "maximum" => 10,
            "description" =>
              "Override repetitions per candidate for this and future runs; omitted keeps " <>
                "the evaluation's current setting."
          }
        }
      }
    },
    %{
      name: "send_feedback",
      title: "Send feedback to the DodoRouter team",
      description:
        "Tell the people who build this surface what worked and what did not — a missing " <>
          "field, a payload that blew your context, a warning that would have saved a run. " <>
          "Goes straight to the admins with your account attached; no scope required. " <>
          "This surface has been reshaped by exactly this kind of feedback before.",
      scopes: [],
      schema: %{
        "type" => "object",
        "required" => ["message"],
        "properties" => %{
          "message" => %{
            "type" => "string",
            "maxLength" => 5000,
            "description" => "What happened and what you expected. Plain text."
          }
        }
      }
    },
    %{
      name: "cancel_eval",
      title: "Cancel a running benchmark",
      description:
        "Stop a running benchmark immediately: in-flight provider calls are killed and the " <>
          "spending stops here. Unfinished runs are marked failed as cancelled; answers " <>
          "already generated stay stored, so retry_eval can still re-judge them. Errors " <>
          "when nothing is running.",
      scopes: ["evals:write"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{"router" => @router_arg, "id" => %{"type" => "string"}}
      }
    },
    %{
      name: "retry_eval",
      title: "Retry only the failed runs",
      description:
        "Repeats just the failed runs of the latest batch, in place. A run whose failure_stage is " <>
          "\"judge\" can reuse the stored answer and incur only the cost of a new judging call. " <>
          "A \"candidate\" failure calls that provider again for the same model. " <>
          "Prefer this over run_eval after a rate limit or an interrupted benchmark: run_eval " <>
          "re-runs everything and pays for answers you already have. Returns immediately; poll " <>
          "get_eval until running is false.",
      scopes: ["evals:write"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{"router" => @router_arg, "id" => %{"type" => "string"}}
      }
    },
    %{
      name: "get_eval",
      title: "Get evaluation results",
      description: """
      Status, per-model rankings (score, latency, cost) and the judge's feedback on your own rubric.

      Read rubric_feedback before trusting the scores: if the judge often said the criteria were too thin to decide, the numbers are noise dressed up as data. A gap between two models smaller than their score_stddev is not a result.

      On a multi-log benchmark each ranking row also carries per_source — the same aggregates per source log, sorted worst-first. Read it before switching models: an average hides a candidate that is fine on 18 of 20 requests and catastrophic on 2. Pass a weak row's source_log_id to get_log to see which request breaks it.

      A recording-based benchmark adds savings_projection: each candidate's generation cost scaled to the capture's real request rate, next to what the traffic cost as served — "$X/month at your current rate", at API list prices with judge spend excluded. Absent when the capture window is under 10 minutes, because a rate measured that briefly is an artifact of when the operator clicked stop.

      applied_changes, when present, is the audit trail of routing changes made from this benchmark's verdict — what served before, what serves now, when, and whether it was reverted. Applying is the operator's click in the dashboard; these tools read the trail, they do not change routing.

      monitor, when present, is the continuous check on an applied verdict: the same rubric and judge keep scoring a few live answers per interval, and alerted_at is set while the rolling live average sits below the benchmark baseline (it clears on recovery). If alerted_at is set, the downgrade is no longer earning its evidence — say so to your operator.

      Check failure_stage before retrying. For a "judge" failure, retry_eval can reuse a stored candidate answer and call the judge again. That call can incur a judging charge. A "candidate" failure requires another generation call. retryable counts both. After a batch finishes, blockers reports any known key or model failures.

      Poll for status, summary, rankings, rubric feedback and retry counts. Pass include: ["runs"] for individual scores and log IDs. With logs:read_bodies, output_preview includes up to 2,000 characters of the candidate answer. Pass include: ["criteria"] for the rubric text.
      """,
      scopes: ["evals:read"],
      schema: %{
        "type" => "object",
        "required" => ["id"],
        "properties" => %{
          "router" => @router_arg,
          "id" => %{"type" => "string"},
          "include" => %{
            "type" => "array",
            "items" => %{
              "type" => "string",
              "enum" => ["runs", "criteria", "attempts"]
            },
            "description" =>
              "Extra sections beyond the polling default: \"runs\" for per-run detail " <>
                "with output previews and log ids, \"criteria\" for the rubric text, " <>
                "\"attempts\" for the superseded attempts a retry replaced (implies runs)."
          }
        }
      }
    }
  ]

  @definitions @definitions ++
                 DodoRouter.Traces.Tools.definitions() ++ DodoRouter.Pipelines.Tools.definitions()

  @doc "Tool definitions in MCP `tools/list` shape."
  def list(%Principal{} = principal) do
    # Every tool is listed, including ones this token cannot use. Hiding them
    # would make a 403 look like a missing feature, and an agent that can see
    # the tool plus the scope it needs can tell its user what to grant.
    Enum.map(@definitions, fn tool ->
      %{
        name: tool.name,
        title: tool.title,
        description: describe(tool, principal),
        inputSchema: tool.schema
      }
    end)
  end

  def definition(name), do: Enum.find(@definitions, &(&1.name == name))

  defp describe(%{scopes: []} = tool, _principal), do: String.trim(tool.description)

  defp describe(tool, principal) do
    if Principal.allows?(principal, tool.scopes) do
      String.trim(tool.description)
    else
      String.trim(tool.description) <>
        "\n\nUNAVAILABLE: this token is missing the #{Enum.join(tool.scopes -- principal.scopes, " ")} scope."
    end
  end

  @doc """
  Runs a tool.

  Returns `{:ok, payload, audit_meta}`, `{:denied, message}` for access
  refusals or `{:error, message}` for other failures, so the
  transport never has to know which tools happen to report audit detail. Scope
  and router checks happen here rather than in the controller, so they cannot
  be skipped by a second caller.
  """
  def call(%Principal{} = principal, name, args) when is_map(args) do
    case definition(name) do
      nil ->
        {:error, "No tool named #{name}. Call tools/list to see what exists."}

      tool ->
        scopes =
          case {name, args} do
            {trial, %{"action" => action}}
            when trial in ~w(trial_from_traffic compare_experiences) and action in ~w(save run) ->
              ["evals:write" | tool.scopes]

            _ ->
              tool.scopes
          end

        cond do
          not DodoRouter.Billing.subscribed?(principal.user) ->
            # The proxy answers 402 for an unpaid owner; a valid OAuth token
            # must not be a side door around the same paywall. tools/list stays
            # available so this reads as a billing problem, not a missing tool.
            {:denied,
             "The account that owns this token has no active subscription, so tools cannot run. " <>
               "Ask the account owner to visit their DodoRouter billing page to subscribe."}

          Principal.allows?(principal, scopes) ->
            tool.name |> run(principal, args) |> normalize()

          true ->
            {:denied,
             "This token is missing the #{Enum.join(scopes -- principal.scopes, " ")} scope, which #{name} requires."}
        end
    end
  end

  def call(principal, name, _args), do: call(principal, name, %{})

  defp normalize({:ok, payload, meta}), do: {:ok, payload, meta}
  defp normalize({:ok, payload}), do: {:ok, payload, %{}}
  defp normalize({status, _} = failure) when status in [:denied, :error], do: failure

  ## Router resolution

  # Naming a router is friction when the token reaches exactly one, and a
  # source of silent mistakes when it reaches several — so it is optional in
  # the first case and required in the second, rather than defaulting to
  # "whichever came first".
  defp resolve_router(principal, args) do
    routers = Agents.routers_for(principal.user, principal)

    case {args["router"], routers} do
      {nil, [only]} ->
        {:ok, only}

      {nil, []} ->
        {:denied, "This token reaches no routers."}

      {nil, many} ->
        {:error,
         "This token reaches #{length(many)} routers (#{Enum.map_join(many, ", ", & &1.slug)}), so `router` is required."}

      {slug, routers} ->
        case Enum.find(routers, &(&1.slug == slug)) do
          nil ->
            {:denied,
             "No router #{slug} for this token. It reaches: #{Enum.map_join(routers, ", ", & &1.slug)}"}

          router ->
            {:ok, router}
        end
    end
  end

  ## Tools

  # Returned as one markdown string rather than decomposed into fields. It is
  # prose whose value is in the argument it makes — "include the incumbent or
  # you have no baseline" is not a parameter, and shredding it into a schema
  # would leave the caller with the parts and not the point.
  defp run(name, principal, args) when name in @pipeline_tools,
    do: DodoRouter.Pipelines.Tools.call(name, principal, args, &resolve_router(principal, &1))

  defp run(name, principal, args) when name in @trace_tools,
    do: DodoRouter.Traces.Tools.call(name, principal, args)

  defp run("get_guide", _principal, _args), do: {:ok, %{guide: @guide}}

  defp run("list_routers", principal, _args) do
    routers = Agents.routers_for(principal.user, principal)
    scope = DodoRouter.Accounts.Scope.for_user(principal.user)
    groups = DodoRouter.Applications.memberships(scope, Enum.map(routers, & &1.id))

    {:ok,
     %{
       routers:
         Enum.map(
           routers,
           &%{id: &1.id, name: &1.name, slug: &1.slug, applications: Map.get(groups, &1.id, [])}
         ),
       reaches_all_routers: principal.all_routers,
       scopes: principal.scopes
     }}
  end

  defp run("list_opportunities", principal, args) do
    scope = DodoRouter.Accounts.Scope.for_user(principal.user)
    include_trials = Principal.allows?(principal, ~w(logs:read_bodies evals:read))

    ids = Enum.map(Agents.routers_for(principal.user, principal), & &1.id)

    case DodoRouter.Applications.Opportunities.list(scope, args["application_id"], ids,
           include_trials: include_trials
         ) do
      {:ok, result} ->
        {:ok, result,
         %{
           target_type: "application",
           target_id: result["application_id"],
           returned_bodies: false
         }}

      :error ->
        {:error, "Choose a reachable application_id from list_routers."}

      {:error, _} = error ->
        error
    end
  end

  defp run("list_routing_changes", principal, args),
    do: DodoRouter.MCP.RoutingChanges.list(principal, args)

  defp run("get_routing_change_impact", principal, args),
    do: DodoRouter.MCP.RoutingChanges.impact(principal, args)

  defp run("list_application_incidents", principal, args) do
    scope = DodoRouter.Accounts.Scope.for_user(principal.user)

    with %{routers: routers, id: id} <- DodoRouter.Applications.get(scope, args["application_id"]),
         [_ | _] = allowed <- Enum.filter(routers, &Principal.allows_router?(principal, &1)) do
      snapshot = DodoRouter.Monitoring.snapshot(scope, allowed, 24)

      incidents =
        for incident <- snapshot.incidents do
          Map.merge(Investigation.params(incident), %{
            route: incident.name,
            total: incident.impact.requests,
            failed: incident.affected - incident.recovered,
            recovered: incident.recovered
          })
        end

      {:ok,
       %{application_id: id, since: snapshot.since, until: snapshot.until, incidents: incidents}}
    else
      _ -> {:error, "Choose a reachable application_id from list_routers."}
    end
  end

  defp run("get_application_incident", principal, args) do
    scope = DodoRouter.Accounts.Scope.for_user(principal.user)

    case Investigation.fetch(
           scope,
           args["application_id"],
           args,
           &Principal.allows_router?(principal, &1)
         ) do
      {:ok, detail} ->
        {:ok, %{detail | rows: Enum.map(detail.rows, &Map.delete(&1, :title))}}

      :error ->
        {:error, "Choose a reachable incident from list_application_incidents and a valid page."}
    end
  end

  defp run("list_logs", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, end_user_id} <- end_user_filter(args),
         {:ok, since} <- parse_time(args["since"], "since"),
         {:ok, until} <- parse_time(args["until"], "until") do
      limit = args |> Map.get("limit", 20) |> clamp(1, 100)

      filters = [
        status: presence(args["status"]),
        end_user_id: end_user_id,
        model: presence(args["model"]),
        provider: presence(args["provider"]),
        session_id: presence(args["session_id"]),
        recording_id: presence(args["recording_id"]),
        from: since,
        to: until
      ]

      logs = Logs.list_logs(router, [limit: limit] ++ filters)

      {:ok,
       %{
         router: router.slug,
         returned: length(logs),
         # The honest denominator: a capped page must not read as the
         # whole answer when an agent is summing costs off it.
         total: Logs.count_logs(router, filters),
         logs: Enum.map(logs, &log_summary/1)
       }}
    end
  end

  defp run("list_sessions", principal, args) do
    with {:ok, router} <- resolve_router(principal, args) do
      limit = args |> Map.get("limit", 20) |> clamp(1, 100)
      hours = args["hours"] && clamp(args["hours"], 1, 720)

      sessions = Logs.list_sessions(router, limit: limit, hours: hours)

      {:ok,
       %{
         router: router.slug,
         returned: length(sessions),
         sessions:
           Enum.map(sessions, fn session ->
             %{
               session_id: session.session_id,
               session_name: session.session_name,
               request_count: session.request_count,
               total_tokens: session.total_tokens,
               avg_latency_ms: round_ms(session.avg_latency_ms),
               last_activity: session.last_activity,
               cost_usd: money(session.total_cost_usd),
               list_cost_usd: money(session.total_list_cost_usd)
             }
           end)
       }}
    end
  end

  defp run("get_session", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, session_id} <- require_session_id(args["session_id"]) do
      # Never a 404: the aggregates cover what has been served so far, so a
      # session still in flight — or one whose first request has not landed
      # yet — answers with its current truth (zeros included) instead of
      # making the caller poll an error away.
      stats = Logs.session_stats(router, session_id)

      {:ok,
       %{
         session_id: session_id,
         request_count: stats.request_count,
         total_tokens: stats.total_tokens || 0,
         prompt_tokens: stats.prompt_tokens || 0,
         completion_tokens: stats.completion_tokens || 0,
         avg_latency_ms: round_ms(stats.avg_latency_ms),
         successful_requests: stats.successful_requests,
         error_requests: stats.error_requests,
         first_request: stats.first_request,
         last_request: stats.last_request,
         cost_usd: money(stats.total_cost_usd),
         list_cost_usd: money(stats.total_list_cost_usd),
         # What the session's input tokens were made of, summed across its
         # requests — "tool results are 60% of this question's tokens" is
         # the number that tells you what to fix.
         token_attribution: Logs.session_token_attribution(router, session_id)
       }, %{target_type: "session", target_id: session_id}}
    end
  end

  defp run("get_recording", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, recording} <- fetch_recording(principal, router, args["id"]) do
      stats = Recordings.recording_stats(recording)

      {:ok,
       %{
         id: recording.id,
         name: recording.name,
         status: recording.status,
         started_at: recording.started_at,
         stopped_at: recording.stopped_at,
         request_count: stats.request_count,
         total_tokens: stats.total_tokens || 0,
         prompt_tokens: stats.prompt_tokens || 0,
         completion_tokens: stats.completion_tokens || 0,
         avg_latency_ms: round_ms(stats.avg_latency_ms),
         successful_requests: stats.successful_requests,
         error_requests: stats.error_requests,
         cost_usd: money(stats.total_cost_usd),
         list_cost_usd: money(stats.total_list_cost_usd)
       }, %{target_type: "recording", target_id: recording.id}}
    end
  end

  defp run("get_spend", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, end_user_id} <- end_user_filter(args) do
      hours = args |> Map.get("hours", 24) |> clamp(1, 720)
      filter = [hours: hours, end_user_id: end_user_id]
      result = %{router: router.slug, window_hours: hours}

      case Map.get(args, "group_by", "model") do
        "model" when is_map_key(args, "basis") or is_map_key(args, "limit") ->
          {:error, "basis and limit apply only when group_by is end_user."}

        "model" ->
          rows = Enum.map(Logs.spend_by_model(router, filter), &spend_row/1)
          {:ok, Map.put(result, :by_model, rows)}

        "end_user" ->
          basis = Map.get(args, "basis", "actual")
          limit = args |> Map.get("limit", 20) |> clamp(1, 100)

          if basis in ["actual", "list"] do
            rows = Logs.spend_by_end_user(router, filter ++ [basis: basis, limit: limit])
            {:ok, Map.merge(result, %{basis: basis, by_end_user: Enum.map(rows, &spend_row/1)})}
          else
            {:error, "basis must be actual or list."}
          end

        _ ->
          {:error, "group_by must be model or end_user."}
      end
    end
  end

  defp run("get_cache_stats", principal, args) do
    with {:ok, router} <- resolve_router(principal, args) do
      hours = args |> Map.get("hours", 24) |> clamp(1, 720)

      {:ok,
       Map.merge(
         %{router: router.slug, window_hours: hours},
         Logs.cache_stats(router, hours: hours)
       )}
    end
  end

  defp run("list_recordings", principal, args) do
    with {:ok, router} <- resolve_router(principal, args) do
      limit = args |> Map.get("limit", 20) |> clamp(1, 100)
      recordings = Recordings.list_recordings(router, limit: limit)
      counts = Recordings.log_counts(Enum.map(recordings, & &1.id))

      {:ok,
       %{
         router: router.slug,
         recordings:
           Enum.map(recordings, fn recording ->
             %{
               id: recording.id,
               name: recording.name,
               status: recording.status,
               started_at: recording.started_at,
               stopped_at: recording.stopped_at,
               request_count: Map.get(counts, recording.id, 0)
             }
           end)
       }}
    end
  end

  defp run("get_log", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, log} <- fetch_log(principal, router, args["id"]) do
      bodies? = Principal.allows?(principal, "logs:read_bodies")

      {:ok,
       log
       |> log_summary()
       |> Map.merge(%{
         request_body: body_or_marker(bodies?, log.request_body),
         response_body: body_or_marker(bodies?, log.response_body),
         truncation_flags: log.truncation_flags,
         # Input tokens bucketed by what the context is made of (system /
         # tools / history / tool_results with by_tool / file_contents) and
         # by cache position. Pro-rata allocation against the billed total,
         # not tokenizer output. nil on rows predating the feature.
         token_attribution: log.token_attribution,
         cache_diagnosis: log.cache_diagnosis
       }), %{returned_bodies: bodies?, target_type: "request_log", target_id: log.id}}
    end
  end

  defp run("get_audio", principal, %{"side" => side} = args) when side in ["input", "output"] do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, log} <- fetch_log(principal, router, args["id"]),
         scope = DodoRouter.Accounts.Scope.for_user(principal.user),
         wav when is_binary(wav) <- Logs.VoiceClip.get(scope, log.id, side) do
      status =
        case Jason.decode(log.response_body || "") do
          {:ok, %{"audio_capture" => %{^side => "partial"}}} -> "partial"
          _ -> "saved"
        end

      {:ok, {:audio, wav, %{id: log.id, side: side, status: status}},
       %{target_type: "request_log", target_id: log.id}}
    else
      nil ->
        {:error,
         "No saved #{side} audio for this turn. Capture must be enabled when sending the original request."}

      error ->
        error
    end
  end

  defp run("get_audio", _, _), do: {:error, "Choose side input or output."}

  defp run("list_eval_targets", principal, args) do
    with {:ok, _router} <- resolve_router(principal, args) do
      # The unfiltered list is every key × every catalog model (~15KB for a
      # normal account) — filterable because an agent picking one candidate
      # should not have to page the whole matrix through its context.
      targets =
        principal.user
        |> Replays.list_targets()
        |> filter_targets_by_provider(args["provider"])
        |> Enum.map(fn target ->
          %{
            provider_key_id: target.provider_key.id,
            provider: target.provider,
            provider_name: target.display_name,
            label: target.provider_key.label,
            # Subscription keys are provisioned for a vendor's own coding
            # environment and can refuse traffic from anywhere else. Fine for a
            # candidate — a refusal there is one data point — but a judge that
            # cannot answer produces no score at all.
            billing: Providers.billing(target.provider_key),
            judge_advice: judge_advice(target.provider_key),
            # The same status preflight and run_eval enforce, surfaced at
            # selection time: a key flipped to "invalid"/"quota_exceeded" by
            # consecutive provider failures is not a candidate, and discovering
            # that one refused run at a time is what turns a benchmark into a
            # quota bonfire on a dead key.
            health: target.provider_key.status || "unverified",
            health_detail: target.provider_key.last_error_detail,
            models:
              Enum.map(target.models, fn model ->
                %{
                  id: model[:id],
                  display_name: model[:display_name],
                  input_price_per_million: money(model[:input_price]),
                  output_price_per_million: money(model[:output_price])
                }
              end)
          }
        end)
        |> filter_targets_by_model(args["model"])

      {kept, truncated?} = limit_targets(targets, args["limit"])

      {:ok, %{targets: kept, truncated: truncated?}}
    end
  end

  defp run("list_evals", principal, args) do
    with {:ok, router} <- resolve_router(principal, args) do
      evaluations = Evaluations.list_for_router(principal.user, router.id, limit: 50)

      {:ok,
       %{
         evaluations:
           Enum.map(evaluations, fn evaluation ->
             %{
               id: evaluation.id,
               name: evaluation.name,
               status: evaluation.benchmark_status,
               run_count: evaluation.run_count,
               created_at: evaluation.inserted_at
             }
           end)
       }}
    end
  end

  defp run("create_eval", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, args} <- expand_from_eval(principal, router, args),
         {:ok, logs, recording} <- resolve_source_logs(principal, router, args),
         [log | _] = logs,
         :ok <- check_next_action_sources(args["comparison_mode"], logs),
         :ok <- check_message_patches(args["prompt_variants"], logs),
         {:ok, judge} <- judge_target(principal, args["judge"]),
         {:ok, candidates} <- candidate_targets(principal, args["candidates"]) do
      candidates = maybe_add_incumbents(principal, logs, candidates, args["include_incumbent"])

      attrs = %{
        "name" => args["name"],
        "criteria" => args["criteria"],
        "good_examples" => args["good_examples"],
        "bad_examples" => args["bad_examples"],
        "judge_provider_key_id" => judge.provider_key_id,
        "judge_model" => judge.model,
        "candidate_targets" => candidates,
        "source_log_ids" => Enum.map(logs, & &1.id),
        "recording_id" => recording && recording.id,
        "prompt_variants" => args["prompt_variants"] || [],
        "comparison_mode" => args["comparison_mode"],
        "repetitions" => args["repetitions"] || 3
      }

      case Evaluations.create_evaluation(principal.user, log, attrs) do
        {:ok, evaluation} ->
          if args["run"] == true, do: Evaluations.enqueue(principal.user, evaluation)

          {:ok, eval_payload(principal, evaluation.id),
           %{target_type: "evaluation", target_id: evaluation.id}}

        {:error, changeset} ->
          {:error, "Evaluation is invalid: #{changeset_message(changeset)}"}
      end
    end
  end

  defp run("run_eval", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, evaluation} <- fetch_eval(principal, router, args["id"]) do
      case Evaluations.enqueue(principal.user, evaluation, repetitions: args["repetitions"]) do
        :ok ->
          {:ok, eval_payload(principal, evaluation.id),
           %{target_type: "evaluation", target_id: evaluation.id}}

        {:error, :already_running} ->
          {:error, "That evaluation is already running. Poll get_eval instead of starting again."}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:error, "Not started: #{changeset_message(changeset)}"}

        {:error, {:judge_key_unusable, blocker}} ->
          # Refused rather than started: every candidate would be generated
          # and paid for, then thrown away for want of a judge.
          {:error,
           "Not started: the judge's key #{blocker.label} is #{blocker.status}. Every answer " <>
             "would be generated and paid for, then discarded unscored. Pick another judge key " <>
             "(list_eval_targets reports key health) and create a new evaluation."}

        {:error, {:too_many_runs, planned, max}} ->
          {:error,
           "Not started: this evaluation would perform #{planned} runs " <>
             "(logs x candidates x repetitions); the cap is #{max}. Reduce one dimension."}

        {:error, {:candidates_unusable, blockers}} ->
          named =
            Enum.map_join(blockers, "; ", fn b ->
              "#{b[:label] || b[:key_id]} / #{b[:model] || "?"} is #{b.status}"
            end)

          {:error,
           "Not started: every candidate is blocked — #{named}. Nothing could produce an " <>
             "answer, so running would only spend the judge's quota. Create a new evaluation " <>
             "with from_eval_id and working candidates (list_eval_targets reports key health)."}
      end
    end
  end

  defp run("send_feedback", principal, args) do
    message = args["message"]

    cond do
      not is_binary(message) or String.trim(message) == "" ->
        {:error, "message is required — say what happened and what you expected."}

      String.length(message) > 5000 ->
        {:error, "message is over 5,000 characters — send the essence, not the transcript."}

      true ->
        case Agents.FeedbackNotifier.deliver_feedback(principal.user.email, message) do
          {:ok, _} ->
            {:ok, %{delivered: true, note: "Thank you — this lands directly with the team."}}

          {:error, _reason} ->
            {:error, "Could not deliver the feedback right now. Please try again later."}
        end
    end
  end

  defp run("cancel_eval", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, evaluation} <- fetch_eval(principal, router, args["id"]) do
      case Evaluations.cancel_benchmark(principal.user, evaluation) do
        :ok ->
          {:ok, eval_payload(principal, evaluation.id),
           %{target_type: "evaluation", target_id: evaluation.id}}

        {:error, :not_running} ->
          {:error, "Nothing is running for that evaluation — there is nothing to cancel."}
      end
    end
  end

  defp run("retry_eval", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, evaluation} <- fetch_eval(principal, router, args["id"]) do
      case Evaluations.enqueue_retry(principal.user, evaluation) do
        :ok ->
          {:ok, eval_payload(principal, evaluation.id),
           %{target_type: "evaluation", target_id: evaluation.id}}

        {:error, :already_running} ->
          {:error, "That evaluation is already running. Poll get_eval instead of retrying now."}
      end
    end
  end

  defp run("get_eval", principal, args) do
    with {:ok, router} <- resolve_router(principal, args),
         {:ok, evaluation} <- fetch_eval(principal, router, args["id"]) do
      {:ok, eval_payload(principal, evaluation.id, include: args["include"]),
       %{
         target_type: "evaluation",
         target_id: evaluation.id,
         returned_bodies: Principal.allows?(principal, "logs:read_bodies")
       }}
    end
  end

  defp filter_targets_by_provider(targets, provider) when is_binary(provider) and provider != "",
    do: Enum.filter(targets, &(&1.provider == provider))

  defp filter_targets_by_provider(targets, _), do: targets

  defp filter_targets_by_model(targets, substring)
       when is_binary(substring) and substring != "" do
    needle = String.downcase(substring)

    targets
    |> Enum.map(fn target ->
      models =
        Enum.filter(target.models, fn model ->
          String.contains?(String.downcase(model.id || ""), needle) or
            String.contains?(String.downcase(model.display_name || ""), needle)
        end)

      %{target | models: models}
    end)
    # A key with no matching models is noise for this query, not an answer.
    |> Enum.reject(&(&1.models == []))
  end

  defp filter_targets_by_model(targets, _), do: targets

  defp limit_targets(targets, limit) when is_integer(limit) and limit > 0,
    do: {Enum.take(targets, limit), length(targets) > limit}

  defp limit_targets(targets, _), do: {targets, false}

  defp judge_advice(provider_key) do
    if Providers.subscription_key?(provider_key) do
      "Prefer a metered key for the judge: this one bills against a subscription/coding plan, which may refuse calls made outside its own coding environment."
    end
  end

  # Mirrors the web UI's shared_key_label/1 (eval_live/show.ex): the judge's
  # key label when any candidate generates through the same key, else nil.
  defp shared_judge_key_label(evaluation) do
    shared? =
      Enum.any?(evaluation.candidate_targets || [], fn target ->
        target["provider_key_id"] == evaluation.judge_provider_key_id
      end)

    if shared? and evaluation.judge_provider_key, do: evaluation.judge_provider_key.label
  end

  defp shared_key_warnings(nil), do: []

  defp shared_key_warnings(label) do
    [
      "The judge and at least one candidate share provider key \"#{label}\". Judging and " <>
        "generating through one account spends the same quota twice — if the judge gets " <>
        "rate-limited, answers are generated and paid for but never scored. Prefer a judge " <>
        "on a different (metered) key; list_eval_targets shows what is available."
    ]
  end

  ## Payloads

  # The default payload is a polling payload: get_eval blew a client's
  # tool-result limit twice when candidates x repetitions x 2,000-char
  # previews rode along on every 2-second poll (dodo_router-m4o). `runs`
  # and `criteria` come only via include:, and preflight is skipped while
  # the benchmark is running — the keys were checked at start.
  defp eval_payload(principal, id, opts \\ []) do
    evaluation = Evaluations.get_evaluation!(principal.user, id)
    runs = Evaluations.latest_batch_runs(evaluation)
    rankings = Evaluations.rankings(evaluation)
    shared_key_label = shared_judge_key_label(evaluation)
    running? = Evaluations.benchmark_running?(evaluation)
    include = opts |> Keyword.get(:include) |> List.wrap()

    payload = %{
      id: evaluation.id,
      # Judging and generating through one account is how a benchmark rate
      # limits itself: every repetition of every target spends the same quota
      # twice, and a rate-limited judge scores nothing. Knowable at creation,
      # so it is said at creation (the web UI has warned since show.ex grew
      # shared_key_label/1; this is the MCP parity — dodo_router-jzf).
      shared_judge_key_label: shared_key_label,
      warnings: shared_key_warnings(shared_key_label),
      name: evaluation.name,
      status: evaluation.benchmark_status,
      running: running?,
      repetitions: evaluation.repetitions,
      comparison_mode: DodoRouter.Logs.Evaluation.comparison_mode(evaluation),
      request_log_id: evaluation.request_log_id,
      source_log_ids: DodoRouter.Logs.Evaluation.source_log_ids(evaluation),
      # Provenance: set when the source set was sampled from a recording.
      recording_id: evaluation.recording_id,
      # logs x candidates x repetitions — the volume one run_eval buys,
      # stated before it is spent.
      planned_runs: Evaluations.planned_run_count(evaluation),
      summary:
        evaluation
        |> Evaluations.summary()
        |> Map.update!(:total_cost_usd, &money/1)
        |> Map.update!(:total_list_cost_usd, &money/1),
      rankings:
        Enum.map(rankings, fn ranking ->
          %{
            provider: ranking.provider,
            model: ranking.model,
            variant: ranking.variant,
            runs: ranking.total,
            scored: ranking.successful,
            avg_score: ranking.average,
            score_stddev: ranking.stddev,
            avg_latency_ms: ranking.avg_latency,
            avg_cost_usd: money(ranking.avg_cost)
          }
          |> maybe_put_per_source(ranking)
          |> maybe_put_decisions(ranking)
        end),
      rubric_feedback: Evaluations.rubric_feedback(runs),
      # Failed runs worth repeating, split by what has to be redone. A judge
      # retry reuses the stored answer; a candidate retry calls the provider
      # again. Feed these to retry_eval rather than re-running everything.
      retryable: Evaluations.retryable_counts(evaluation)
    }

    payload
    |> maybe_put_projection(principal, evaluation, rankings)
    |> maybe_put_applied_changes(evaluation)
    |> maybe_put_monitor(evaluation)
    |> maybe_put_blockers(principal, evaluation, running?)
    |> maybe_put_criteria(evaluation, "criteria" in include)
    # "attempts" implies runs: attempt history hangs off the run it was
    # superseded by, and history without the current state answers nothing.
    |> maybe_put_runs(
      principal,
      runs,
      "runs" in include or "attempts" in include,
      "attempts" in include
    )
  end

  # next_action mode only: how often the candidate's proposed next move was
  # at least as good as what production actually did.
  defp maybe_put_decisions(row, %{decisions: nil}), do: row
  defp maybe_put_decisions(row, ranking), do: Map.put(row, :decisions, ranking.decisions)

  # Only on multi-log benchmarks: the per-source rows answer "fine on 18 of
  # the 20 requests, catastrophic on 2", which the aggregate average hides.
  # Absent (not empty) on single-source benchmarks, where the aggregate
  # already is the per-source answer.
  defp maybe_put_per_source(row, %{per_source: []}), do: row

  defp maybe_put_per_source(row, ranking) do
    Map.put(
      row,
      :per_source,
      Enum.map(ranking.per_source, fn source ->
        %{
          source_log_id: source.source_log_id,
          avg_score: source.average,
          min_score: source.min,
          scored: source.successful,
          runs: source.total
        }
      end)
    )
  end

  # Only on recording-based benchmarks: the capture's window and request
  # count give the projection its denominator, which a hand-picked log set
  # does not have. Absent when the window is too short to trust or the
  # recording is gone — a missing projection is honest, a garbage rate
  # dressed as $/month is not.
  defp maybe_put_projection(payload, _principal, %{recording_id: nil}, _rankings), do: payload

  defp maybe_put_projection(payload, principal, evaluation, rankings) do
    with %{} = recording <- Recordings.get_recording(principal.user, evaluation.recording_id),
         stats = Recordings.recording_stats(recording),
         {:ok, projection} <- Evaluations.savings_projection(rankings, recording, stats) do
      Map.put(payload, :savings_projection, %{
        monthly_requests: projection.monthly_requests,
        captured_requests: projection.captured_requests,
        window_seconds: projection.window_seconds,
        baseline_monthly_cost_usd: money(projection.baseline_monthly_cost),
        note: "Costs at API list prices; judge spend excluded — production does not pay a judge.",
        rows:
          Enum.map(projection.rows, fn row ->
            %{
              provider: row.provider,
              model: row.model,
              variant: row.variant,
              avg_score: row.avg_score,
              projected_monthly_cost_usd: money(row.projected_monthly_cost),
              monthly_savings_usd: money(row.monthly_savings)
            }
          end)
      })
    else
      _ -> payload
    end
  end

  # Whether this benchmark's verdict has been acted on. Applying is the
  # operator's click in the dashboard — these tools read the audit trail,
  # they do not change routing.
  defp maybe_put_applied_changes(payload, evaluation) do
    case Evaluations.list_applied_changes(evaluation) do
      [] ->
        payload

      events ->
        Map.put(
          payload,
          :applied_changes,
          Enum.map(events, fn event ->
            %{
              applied_at: event.inserted_at,
              reverted_at: event.reverted_at,
              batch_id: event.batch_id,
              routing_step_id: event.routing_step_id,
              before: event.before_step,
              after: event.after_step
            }
          end)
        )
    end
  end

  # The continuous check that keeps an applied downgrade honest. Read-only
  # here, like applied_changes: enabling costs judge money on a schedule,
  # which is the operator's call in the dashboard.
  defp maybe_put_monitor(payload, evaluation) do
    case Evaluations.get_monitor(evaluation) do
      nil ->
        payload

      monitor ->
        scores = Evaluations.monitor_window_scores(monitor)

        Map.put(payload, :monitor, %{
          status: monitor.status,
          target_model: monitor.target_model,
          baseline_avg: monitor.baseline_avg,
          baseline_stddev: monitor.baseline_stddev,
          recent_scores: scores,
          sample_size: monitor.sample_size,
          interval_hours: monitor.interval_hours,
          last_sampled_at: monitor.last_sampled_at,
          consecutive_drops: monitor.consecutive_drops,
          # Set while live scores sit a tolerance below the benchmark's
          # baseline; clears on recovery.
          alerted_at: monitor.alerted_at
        })
    end
  end

  # Problems knowable before spending anything: a key the proxy has seen
  # refuse, or a model the provider retired. Skipped while running — a
  # poll should not re-do key-health work the start already did.
  defp maybe_put_blockers(payload, _principal, _evaluation, true), do: payload

  defp maybe_put_blockers(payload, principal, evaluation, false) do
    Map.put(
      payload,
      :blockers,
      blockers_payload(Evaluations.preflight(principal.user, evaluation))
    )
  end

  defp maybe_put_criteria(payload, _evaluation, false), do: payload

  defp maybe_put_criteria(payload, evaluation, true),
    do: Map.put(payload, :criteria, evaluation.criteria)

  defp maybe_put_runs(payload, _principal, _runs, false, _attempts?), do: payload

  defp maybe_put_runs(payload, principal, runs, true, attempts?) do
    bodies? = Principal.allows?(principal, "logs:read_bodies")

    Map.put(
      payload,
      :runs,
      Enum.map(runs, fn run ->
        %{
          status: run.status,
          model: run.candidate_model,
          # What the provider's response claimed actually answered. A
          # mismatch is a provider-side alias/snapshot resolution — the
          # ranking is keyed on `model`, so this is the receipt that says
          # whether that is still the thing being measured.
          served_model: run.candidate_served_model,
          served_model_mismatch:
            is_binary(run.candidate_served_model) and
              run.candidate_served_model != run.candidate_model,
          score: run.score,
          criterion_scores: run.criterion_scores,
          summary: run.summary,
          issues: run.issues,
          error: run.error,
          # Stable token (rate_limited, provider_key_missing, crashed, …)
          # so a client decides whether retrying helps without regexing
          # the prose. Nil on runs recorded before it existed.
          error_category: run.error_category,
          # Which half failed. "judge" means the answer exists and was paid
          # for and only the scoring call failed, so retry_eval re-scores it
          # without generating anything; "candidate" means there is no
          # answer to score.
          failure_stage: run.failure_stage,
          latency_ms: run.candidate_latency_ms,
          cost_usd: money(run.candidate_cost_usd),
          # The credentials that actually produced this run, which are not
          # necessarily the ones the evaluation names now.
          judged_by: run.judge_provider_key_label,
          judge_key_deleted: Evaluations.judge_key_deleted?(run),
          judge_log_id: run.judge_log_id,
          answered_by: run.candidate_provider_key_label,
          candidate_key_deleted: Evaluations.candidate_key_deleted?(run),
          candidate_log_id: run.candidate_log_id,
          output_preview: body_or_marker(bodies?, truncate(run.candidate_output))
        }
        |> maybe_put_attempts(run, attempts?)
      end)
    )
  end

  # The attempts a retry replaced — "did this model fail the first time
  # too?" answered without the web UI (dodo_router-2y9). Compact on
  # purpose: history explains the current run, it does not compete with it.
  defp maybe_put_attempts(run_map, _run, false), do: run_map

  defp maybe_put_attempts(run_map, run, true) do
    Map.put(
      run_map,
      :previous_attempts,
      Enum.map(Evaluations.previous_attempts(run), fn attempt ->
        %{
          status: attempt.status,
          score: attempt.score,
          error: attempt.error,
          error_category: attempt.error_category,
          failure_stage: attempt.failure_stage,
          superseded_at: attempt.superseded_at
        }
      end)
    )
  end

  defp blockers_payload(%{judge: judge, candidates: candidates}) do
    %{
      judge: judge && Map.take(judge, [:label, :status, :detail]),
      candidates: Enum.map(candidates, &Map.take(&1, [:model, :label, :status]))
    }
  end

  defp end_user_filter(%{"end_user_id" => nil}), do: {:ok, :unattributed}
  defp end_user_filter(%{"end_user_id" => id}) when is_binary(id), do: {:ok, id}

  defp end_user_filter(%{"end_user_id" => _}),
    do: {:error, "end_user_id must be a string or null."}

  defp end_user_filter(_args), do: {:ok, nil}

  defp spend_row(row) do
    row
    |> Map.take([:model, :provider, :end_user_id])
    |> Map.merge(%{
      requests: row.total_requests,
      total_tokens: row.total_tokens,
      cost_usd: money(row.cost_usd),
      list_cost_usd: money(row.list_cost_usd)
    })
  end

  defp log_summary(log) do
    blocker = Replays.replay_blocker(log)

    %{
      id: log.id,
      request_id: log.request_id,
      status: log.status,
      provider: log.final_provider,
      model: log.final_model,
      call_type: log.call_type,
      prompt_tokens: log.prompt_tokens,
      completion_tokens: log.completion_tokens,
      total_tokens: log.total_tokens,
      cache_read_tokens: log.cache_read_tokens,
      session_id: log.session_id,
      end_user_id: log.end_user_id,
      # A zero-cost row says why it cost nothing: the key the client sent,
      # and — on replays — the original whose stored answer was re-served.
      idempotency_key: log.idempotency_key,
      idempotent_replay_of_id: log.idempotent_replay_of_id,
      latency_ms: log.latency_ms,
      cost_usd: money(log.estimated_cost_usd),
      list_cost_usd: money(log.list_cost_usd),
      created_at: log.inserted_at,
      evaluable: is_nil(blocker),
      not_evaluable_because: blocker && to_string(blocker)
    }
    |> then(fn summary ->
      case DodoRouter.Proxy.VoiceDiagnostics.summary(log) do
        nil -> summary
        voice -> Map.put(summary, :voice, voice)
      end
    end)
  end

  ## Lookups

  defp fetch_log(principal, router, id) when is_binary(id) do
    log =
      case Ecto.UUID.cast(id) do
        {:ok, uuid} ->
          Logs.get_log(principal.user, uuid) || Logs.get_log_by_request_id(principal.user, uuid)

        :error ->
          nil
      end

    case log do
      %{router_id: router_id} = log when router_id == router.id -> {:ok, log}
      _ -> {:error, "No log #{id} on router #{router.slug}."}
    end
  end

  defp fetch_log(_principal, _router, _id), do: {:error, "A log id is required."}

  defp require_session_id(id) when is_binary(id) and id != "", do: {:ok, id}
  defp require_session_id(_id), do: {:error, "A session_id is required."}

  defp parse_time(value, _name) when value in [nil, ""], do: {:ok, nil}

  defp parse_time(value, name) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      {:error, _reason} ->
        {:error,
         "#{name} must be an ISO 8601 timestamp (e.g. 2026-08-16T00:00:00Z), got #{inspect(value)}."}
    end
  end

  defp parse_time(_value, name), do: {:error, "#{name} must be an ISO 8601 timestamp string."}

  # avg() comes back as a Decimal; a latency reads as whole milliseconds.
  defp round_ms(nil), do: nil
  defp round_ms(%Decimal{} = value), do: value |> Decimal.round(0) |> Decimal.to_integer()
  defp round_ms(value) when is_number(value), do: round(value)

  defp fetch_eval(principal, router, id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{request_log: %{router_id: router_id}} = evaluation <-
           Evaluations.get_evaluation(principal.user, uuid),
         true <- router_id == router.id do
      {:ok, evaluation}
    else
      _ -> {:error, "No evaluation #{id} on router #{router.slug}."}
    end
  end

  defp fetch_eval(_principal, _router, _id), do: {:error, "An evaluation id is required."}

  defp evaluable(log) do
    case Replays.replay_blocker(log) do
      nil -> :ok
      reason -> {:error, "That log cannot be replayed (#{reason}), so it cannot be evaluated."}
    end
  end

  defp judge_target(principal, %{"provider_key_id" => key_id, "model" => model})
       when is_binary(key_id) and is_binary(model) do
    case provider_key(principal, key_id) do
      nil -> {:error, "judge provider_key_id #{key_id} is not one of your provider keys."}
      _key -> {:ok, %{provider_key_id: key_id, model: model}}
    end
  end

  defp judge_target(_principal, _judge),
    do: {:error, "judge must be an object with provider_key_id and model."}

  # The three source shapes, strongest first: a recording (production
  # traffic nobody hand-picked, sampled by Evaluations), a set of logs,
  # one log. Returns the recording alongside the logs so provenance is
  # recorded on the evaluation.
  defp resolve_source_logs(principal, router, %{"recording_id" => id}) when is_binary(id) do
    with {:ok, recording} <- fetch_recording(principal, router, id) do
      case Evaluations.source_logs_from_recording(recording) do
        %{selected: [], total: 0} ->
          {:error, "Recording #{id} has captured no requests yet."}

        %{selected: [], excluded: excluded} ->
          reasons = Enum.map_join(excluded, ", ", fn {reason, count} -> "#{count} #{reason}" end)

          {:error, "None of recording #{id}'s captured requests can be replayed (#{reasons})."}

        %{selected: logs} ->
          {:ok, logs, recording}
      end
    end
  end

  defp resolve_source_logs(principal, router, args) do
    with {:ok, ids} <- source_log_ids(args),
         {:ok, logs} <- fetch_evaluable_logs(principal, router, ids) do
      {:ok, logs, nil}
    end
  end

  # next_action mode judges the candidate against what production actually
  # did, so a source log with no extractable recorded action would leave
  # the judge comparing against nothing — refused up front, log named.
  defp check_next_action_sources("next_action", logs) do
    case Enum.find(logs, &Evaluations.next_action_blocker/1) do
      nil ->
        :ok

      log ->
        {:error,
         "Log #{log.id}: its stored response has no extractable action, so next_action " <>
           "mode has nothing to compare the candidate against."}
    end
  end

  defp check_next_action_sources(_mode, _logs), do: :ok

  # A patch whose index points past a log's messages would fail minutes
  # into the spend — dry-run every (variant x log) pair up front and name
  # the mismatch, same principle as the evaluability check. The dry run
  # itself is shared with the builder (Evaluations.message_patch_blocker);
  # only the wording is the agent's, since a log id is actionable here.
  defp check_message_patches(variants, logs) do
    case Evaluations.message_patch_blocker(variants, logs) do
      nil ->
        :ok

      blocker ->
        {:error,
         "Variant #{inspect(blocker.variant)} cannot patch log #{blocker.log_id}: " <>
           "#{blocker.reason}. Patch indexes are 0-based into that log's messages " <>
           "array as served."}
    end
  end

  defp fetch_recording(principal, router, id) do
    case Recordings.get_recording(principal.user, id) do
      %{router_id: router_id} = recording when router_id == router.id ->
        {:ok, recording}

      _ ->
        {:error, "No recording #{id} on router #{router.slug}. Use list_recordings to see them."}
    end
  end

  # One benchmark over a set of logs answers "on my traffic"; the single-log
  # form stays as the common case (dodo_router-3hr).
  defp source_log_ids(%{"request_log_ids" => ids}) when is_list(ids) and ids != [] do
    if length(ids) <= 20,
      do: {:ok, Enum.uniq(ids)},
      else: {:error, "request_log_ids is capped at 20 logs per evaluation."}
  end

  defp source_log_ids(%{"request_log_id" => id}) when is_binary(id), do: {:ok, [id]}

  defp source_log_ids(_args),
    do: {:error, "Provide request_log_id, request_log_ids, or from_eval_id."}

  # Every log of the set is checked the way the single log always was:
  # owned, on this router, and replayable — refused up front with the log
  # named, not minutes into the spend.
  defp fetch_evaluable_logs(principal, router, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      with {:ok, log} <- fetch_log(principal, router, id),
           :ok <- evaluable(log) do
        {:cont, {:ok, acc ++ [log]}}
      else
        {:error, message} -> {:halt, {:error, "Log #{id}: #{message}"}}
      end
    end)
  end

  # Evaluations are immutable on purpose — a changed rubric is a different
  # benchmark. from_eval_id keeps that while sparing the caller from
  # re-sending kilobytes of identical rubric: every field of the source
  # carries over, and any argument passed alongside overrides its copy
  # (dodo_router-z8b).
  defp expand_from_eval(principal, router, %{"from_eval_id" => id} = args)
       when is_binary(id) do
    with {:ok, source} <- fetch_eval(principal, router, id) do
      {:ok,
       args
       |> Map.put_new("request_log_id", source.request_log_id)
       |> Map.put_new("request_log_ids", DodoRouter.Logs.Evaluation.source_log_ids(source))
       |> Map.put_new("prompt_variants", source.prompt_variants || [])
       |> Map.put_new("comparison_mode", source.comparison_mode)
       |> Map.put_new("name", source.name)
       |> Map.put_new("criteria", source.criteria)
       |> Map.put_new("good_examples", source.good_examples)
       |> Map.put_new("bad_examples", source.bad_examples)
       |> Map.put_new("repetitions", source.repetitions)
       |> Map.put_new("judge", %{
         "provider_key_id" => source.judge_provider_key_id,
         "model" => source.judge_model
       })
       |> Map.put_new(
         "candidates",
         Enum.map(source.candidate_targets, &Map.take(&1, ["provider_key_id", "model"]))
       )}
    end
  end

  defp expand_from_eval(_principal, _router, args), do: {:ok, args}

  # A benchmark without the incumbent has numbers but no baseline, and the
  # source logs already name what served them — so the caller should not
  # have to remember. A multi-log set (a recording especially) can span
  # models, so every distinct serving pair is considered, not just the
  # first log's. Appended only when that incumbent model is absent, the
  # serving key is known, and it is still one of the caller's keys;
  # include_incumbent: false opts out (dodo_router-sdc).
  defp maybe_add_incumbents(_principal, _logs, candidates, false), do: candidates

  defp maybe_add_incumbents(principal, logs, candidates, _default_true) do
    logs
    |> Enum.map(&Replays.incumbent_target/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.model)
    |> Enum.reduce(candidates, fn incumbent, acc ->
      with false <- Enum.any?(acc, &(&1["model"] == incumbent.model)),
           key when not is_nil(key) <- provider_key(principal, incumbent.provider_key_id) do
        acc ++
          [
            %{
              "provider_key_id" => key.id,
              "provider" => Registry.adapter_provider(key.provider_slug),
              "model" => incumbent.model
            }
          ]
      else
        _ -> acc
      end
    end)
  end

  defp candidate_targets(principal, candidates) when is_list(candidates) and candidates != [] do
    Enum.reduce_while(candidates, {:ok, []}, fn candidate, {:ok, acc} ->
      case candidate do
        %{"provider_key_id" => key_id, "model" => model}
        when is_binary(key_id) and is_binary(model) ->
          case provider_key(principal, key_id) do
            nil ->
              {:halt, {:error, "candidate provider_key_id #{key_id} is not one of your keys."}}

            key ->
              {:cont,
               {:ok,
                acc ++
                  [
                    %{
                      "provider_key_id" => key.id,
                      "provider" => Registry.adapter_provider(key.provider_slug),
                      "model" => model
                    }
                  ]}}
          end

        other ->
          {:halt,
           {:error, "each candidate needs provider_key_id and model, got #{inspect(other)}"}}
      end
    end)
  end

  defp candidate_targets(_principal, _candidates),
    do: {:error, "candidates must be a non-empty list of {provider_key_id, model}."}

  defp provider_key(principal, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Providers.get_provider_key(principal.user, uuid)
      :error -> nil
    end
  end

  ## Helpers

  defp body_or_marker(true, value), do: decode(value)
  defp body_or_marker(false, _value), do: %{withheld: "requires the logs:read_bodies scope"}

  defp decode(nil), do: nil

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  defp truncate(nil), do: nil

  defp truncate(text) when is_binary(text) do
    if String.length(text) <= @output_preview,
      do: text,
      else: String.slice(text, 0, @output_preview) <> "… [truncated]"
  end

  defp money(nil), do: nil
  defp money(%Decimal{} = decimal), do: Decimal.to_float(decimal)
  defp money(value) when is_number(value), do: value

  defp clamp(value, min, max) when is_integer(value), do: value |> max(min) |> min(max)
  defp clamp(_value, _min, default), do: default

  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value

  defp changeset_message(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field} #{Enum.join(List.wrap(messages), ", ")}"
    end)
  end
end
