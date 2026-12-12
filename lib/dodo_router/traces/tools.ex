defmodule DodoRouter.Traces.Tools do
  @moduledoc "Trace projections for MCP. The MCP catalogue enforces the tool scopes before dispatch."
  alias DodoRouter.{Accounts.Scope, Agents, Agents.Principal}
  alias DodoRouter.Traces.{Conversations, Timeline, Experiment}

  @pages %{
    "offset" => %{"type" => "integer", "minimum" => 0},
    "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100}
  }
  @id %{"type" => "string", "description" => "Exact shared session ID."}
  @base Map.put(@pages, "session_id", @id)
  @read ["logs:read"]
  @tools [
    {"list_conversations", "List conversations",
     "Find recent conversations across authorized routers, including app-only traces. Search q by name, session ID or router. Use next_offset for more.",
     @read, [], Map.put(@pages, "q", %{"type" => "string"})},
    {"get_session_timeline", "Inspect conversation timeline",
     "All visible routers on one clock. Use next_offset for more. logs:read_bodies reveals app attributes and transcripts. Use get_audio separately. A truncated trace is incomplete.",
     @read, ["session_id"], @base},
    {"get_application_events", "Read application events",
     "Application events including OTLP spans and playback acknowledgements. Attributes require logs:read_bodies.",
     @read, ["session_id"], @base},
    {"get_interruption_history", "Inspect interruptions",
     "Cancellations, discarded playback and interruptions. Device positions require logs:read_bodies.",
     @read, ["session_id"], @base},
    {"get_related_requests", "Inspect related requests",
     "Requests across routers. Optionally filter by span_id for that span and descendants. Open log_id with get_log on its router.",
     @read, ["session_id"], Map.put(@base, "span_id", %{"type" => "string"})},
    {"compare_sessions", "Compare conversations",
     "Compare recorded time to first reported playback, interruptions and cost. Missing playback evidence means unknown.",
     @read, ["session_id", "other_session_id"],
     %{"session_id" => @id, "other_session_id" => @id}},
    {"replay_session", "Export recorded replay",
     "Recorded event inputs for the replay SDK. Merge pages in order using next_offset. No provider calls. Use fork_session for a paid model experiment.",
     ["logs:read", "logs:read_bodies"], ["session_id"], @base},
    {"list_experiments", "List saved experiments",
     "Newest saved text forks available across the granted routers.", @read, [], @pages},
    {"get_experiment", "Read a saved experiment",
     "Return saved measurements and log IDs for an experiment. No provider calls.", @read, ["id"],
     %{"id" => %{"type" => "string"}}},
    {"fork_session", "Run a paid model experiment",
     "Save a named experiment with up to ten original text log IDs. Independent (default) preserves relative start offsets within 20 seconds. Stateful runs contiguous plain text turns sequentially using candidate replies. Calls a provider and costs money. No application actions or voice turns.",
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
    ids = Enum.map(Agents.routers_for(principal.user, principal), & &1.id)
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

      name == "list_experiments" ->
        rows = Experiment.list(scope, ids, limit + 1, offset)

        {:ok,
         %{
           experiments: Enum.take(rows, limit),
           next_offset: if(length(rows) > limit, do: offset + limit)
         }}

      name == "get_experiment" ->
        Experiment.get(scope, ids, args["id"])

      name == "list_conversations" ->
        rows = Conversations.list(scope, ids, q, limit + 1, offset)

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
