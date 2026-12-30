defmodule DodoRouter.Traces.VoiceReplay do
  @moduledoc "Supervised voice turns and continuous microphone sessions. Only persisted results and outstanding tool rounds cross processes."
  use Ecto.Schema
  import Ecto.Query

  alias DodoRouter.{
    Logs,
    Logs.RequestLog,
    Models,
    Models.AudioCost,
    Providers,
    Repo,
    Routers.Router
  }

  alias DodoRouter.Proxy.{GeminiReplay, OpenAIReplay, Realtime}
  alias DodoRouter.Traces.{OpenAIVoiceConfig, VoiceConfig, VoiceSource}

  @tool_timeout_ms 30_000
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "voice_replays" do
    field :source_log_id, :binary_id
    field :provider, :string, default: "google"
    field :model, :string
    field :status, :string
    field :tool_mode, :string
    field :warnings, {:array, :string}
    field :error, :string
    field :round_id, :binary_id
    field :calls, {:array, :map}, redact: true
    field :results, {:array, :map}, redact: true
    timestamps(type: :utc_datetime_usec)
  end

  def start(scope, allowed, args), do: launch(scope, allowed, args, :turn)

  def start_session(scope, allowed, args) do
    if Map.get(args, "tool_mode", "live") in ~w(live disabled) and
         not Map.has_key?(args, "log_id") do
      launch(scope, allowed, Map.put_new(args, "tool_mode", "live"), :session)
    else
      {:error, "For a whole session omit log_id and select live or disabled tools."}
    end
  end

  defp load(:turn, scope, args, allowed),
    do: VoiceSource.load(scope, args["session_id"], args["log_id"], allowed)

  defp load(:session, scope, args, allowed) do
    with {:ok, source} <- VoiceSource.load_session(scope, args["session_id"], allowed),
         {:ok, policy} <- DodoRouter.Proxy.VoiceListener.validate(args, source.pcm) do
      warnings =
        if policy,
          do: [
            "Counterfactual listener choices simulate playback and are not observed behavior."
            | source.warnings
          ],
          else: source.warnings

      {:ok,
       Map.merge(source, %{
         listener: policy,
         mode: if(policy, do: "counterfactual", else: "historical"),
         warnings: warnings
       })}
    end
  end

  defp launch(scope, allowed, args, kind) do
    model = args["model"]

    with true <-
           is_binary(model) and byte_size(model) <= 255,
         {:ok, key_id} <- Ecto.UUID.cast(args["provider_key_id"]),
         %{provider_slug: slug} = key <- Providers.get_provider_key(scope.user, key_id),
         provider = Realtime.serving_provider(slug),
         protocol
         when protocol in [:gemini, :openai] or
                (kind == :session and protocol in [:duplex, :gpt_live]) <-
           Realtime.protocol(provider, model),
         true <- protocol == :gpt_live or is_nil(args["gpt_live_backend"]),
         {:ok, source} <- load(kind, scope, args, allowed),
         {:ok, setup, mode, history, warnings} <- configure(protocol, source, args),
         setup =
           if(kind == :session and protocol in [:gemini, :openai],
             do: DodoRouter.Proxy.SessionProtocol.setup(provider, setup),
             else: setup
           ),
         :ok <- check_functions(kind, mode, setup, Map.get(source, :listener)),
         secret when is_binary(secret) and secret != "" <- Realtime.bearer(key) do
      run =
        Repo.insert!(%__MODULE__{
          source_log_id: source.log.id,
          status: "running",
          tool_mode: mode,
          model: model,
          provider: provider,
          warnings: source.warnings ++ warnings
        })

      case Task.Supervisor.start_child(DodoRouter.EvaluationTaskSupervisor, fn ->
             execute(run, %{source | history: history}, setup, {key.id, slug}, secret)
           end) do
        {:ok, _} -> {:ok, %{replay_id: run.id, status: "running", warnings: run.warnings}}
        _ -> fail(run, "Could not start replay.")
      end
    else
      {:error, message} when is_binary(message) ->
        {:error, message}

      _ ->
        {:error,
         "Choose a matching Google or OpenAI connection. Duplex and GPT-Live require whole-session replay. Only GPT-Live accepts gpt_live_backend."}
    end
  end

  defp check_functions(:session, mode, setup, listener) do
    names =
      for group <- setup["tools"] || [],
          decl <- group["functionDeclarations"] || [group],
          is_binary(decl["name"]),
          do: decl["name"]

    cond do
      mode == "live" and names == [] ->
        {:error,
         "Live replay needs saved function declarations. Supply Gemini setup.tools or choose disabled tools."}

      Enum.any?(listener["steps"] || [], fn step ->
        step["after_tool"] && step["after_tool"] not in names
      end) ->
        {:error, "Each after_tool must name an enabled function on this candidate."}

      true ->
        :ok
    end
  end

  defp check_functions(_, _, _, _), do: :ok

  defp configure(protocol, source, args) when protocol in [:duplex, :gpt_live] do
    backend = args["gpt_live_backend"]

    with true <-
           is_nil(args["voice"]) and is_nil(args["thinking_level"]) and
             args["setup"] in [nil, %{}],
         {:ok, session, mode, _, _} <- OpenAIVoiceConfig.build(source, args) do
      cond do
        protocol == :gpt_live and session["tools"] != [] and
            not (is_binary(backend) and byte_size(backend) in 1..128 and
                     Regex.match?(~r/^[a-zA-Z0-9._-]+$/, backend)) ->
          {:error,
           "Set gpt_live_backend explicitly for separately billed GPT-Live tools, or use tool_mode disabled."}

        true ->
          session =
            if protocol == :gpt_live and session["tools"] != [],
              do: Map.put(session, "gpt_live_backend", backend),
              else: session

          {:ok, session, mode, [],
           [
             "Full-duplex replay uses provider voice defaults, automatic speech timing and inferred turns. Connected silence is billable."
           ]}
      end
    else
      false -> {:error, "Omit voice, thinking_level and setup for full-duplex replay."}
      error -> error
    end
  end

  defp configure(:openai, source, args), do: OpenAIVoiceConfig.build(source, args)

  defp configure(:gemini, source, args) do
    if is_nil(args["voice"]) do
      with {:ok, setup, mode} <- VoiceConfig.build(source, args),
           do: {:ok, setup, mode, source.history, []}
    else
      {:error, "For Gemini use generationConfig.speechConfig in setup instead of voice."}
    end
  end

  defp visible(scope, allowed, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {run, slug} <-
           Repo.one(
             from v in __MODULE__,
               join: l in RequestLog,
               on: l.id == v.source_log_id,
               join: r in Router,
               on: r.id == l.router_id,
               where: v.id == ^uuid and r.user_id == ^scope.user.id and r.id in ^allowed,
               select: {v, r.slug}
           ) do
      {:ok, run, slug}
    else
      _ -> {:error, "Voice replay unavailable."}
    end
  end

  def get(scope, allowed, id) do
    with {:ok, run, slug} <- visible(scope, allowed, id) do
      result = %{
        replay_id: run.id,
        router: slug,
        source_log_id: run.source_log_id,
        model: run.model,
        provider: run.provider,
        tool_mode: run.tool_mode,
        status: run.status,
        warnings: run.warnings,
        error: run.error,
        log_id: nil,
        transcript: %{},
        latency_ms: nil,
        cost_usd: nil
      }

      cond do
        run.status == "completed" ->
          case Logs.get_log_by_request_id(scope.user, run.id) do
            %RequestLog{} = log ->
              body = Jason.decode!(log.response_body)

              {:ok,
               Map.merge(result, %{
                 log_id: log.id,
                 mode: body["mode"],
                 listener: body["listener"],
                 timeline: body["timeline"],
                 transcript: body["transcript"],
                 usage: body["usageMetadata"] || body["usage"],
                 usage_segments: body["usageSegments"],
                 warnings: run.warnings ++ (body["pricingWarnings"] || []),
                 audio: get_in(body, ["audio_capture", "output"]),
                 turn_status: body["status"],
                 latency_ms: log.latency_ms,
                 ttfb_ms: log.ttfb_ms,
                 list_cost_usd: log.list_cost_usd && Decimal.to_float(log.list_cost_usd),
                 provider_key_slug:
                   get_in(List.first(log.attempted_steps) || %{}, ["provider_key_slug"]) ||
                     run.provider,
                 cost_usd: log.estimated_cost_usd && Decimal.to_float(log.estimated_cost_usd),
                 truncation_flags: log.truncation_flags
               })}

            _ ->
              {:error, "Replay log unavailable."}
          end

        run.status == "failed" ->
          {:ok, result}

        DateTime.diff(DateTime.utc_now(), run.updated_at) > 240 ->
          {:ok,
           %{
             result
             | status: "failed",
               error: "Replay worker expired. Check logs before retrying."
           }}

        run.status == "waiting_for_tools" and
            DateTime.diff(DateTime.utc_now(), run.updated_at, :millisecond) >= @tool_timeout_ms ->
          {:ok, %{result | status: "failed", error: "Timed out waiting for live tool results."}}

        run.status == "waiting_for_tools" ->
          {:ok,
           Map.merge(result, %{
             calls: run.calls,
             round_id: run.round_id,
             playback_window: window(run.id)
           })}

        true ->
          {:ok, Map.put(result, :playback_window, window(run.id))}
      end
    end
  end

  defp window(id) do
    case DodoRouter.Proxy.SessionReplay.playback(id, :window) do
      %{} = window -> window
      _ -> nil
    end
  end

  def report_playback(scope, allowed, args) do
    with {:ok, run, _} <- visible(scope, allowed, args["replay_id"]),
         true <- run.status in ["running", "waiting_for_tools"],
         {:ok, event} <-
           DodoRouter.Proxy.SessionReplay.playback(
             run.id,
             {:report, Map.delete(args, "replay_id")}
           ) do
      {:ok,
       %{
         replay_id: run.id,
         step: event["step"],
         offset_ms: event["offset_ms"],
         evidence: "simulated"
       }}
    else
      false -> {:error, "Voice replay has ended."}
      error -> error
    end
  end

  def submit(scope, allowed, args) do
    results = args["results"]
    cutoff = DateTime.add(DateTime.utc_now(), -@tool_timeout_ms, :millisecond)

    with {:ok, %{status: "waiting_for_tools"} = run, _} <-
           visible(scope, allowed, args["replay_id"]),
         true <- is_binary(run.round_id) and args["round_id"] == run.round_id,
         true <-
           is_list(results) and length(results) == length(run.calls) and
             byte_size(Jason.encode!(results)) <= 65_536,
         by_id =
           for(
             %{"id" => id, "response" => response} <- results,
             is_binary(id) and is_map(response),
             into: %{},
             do: {id, response}
           ),
         true <- Enum.all?(run.calls, &Map.has_key?(by_id, &1["id"])),
         replies = Enum.map(run.calls, &reply(&1, Map.fetch!(by_id, &1["id"]))),
         {1, _} <-
           Repo.update_all(
             from(v in __MODULE__,
               where:
                 v.id == ^run.id and v.round_id == ^run.round_id and
                   v.status == "waiting_for_tools" and v.updated_at > ^cutoff
             ),
             set: [
               status: "running",
               results: replies,
               calls: nil,
               updated_at: DateTime.utc_now()
             ]
           ) do
      {:ok, %{replay_id: run.id, status: "running"}}
    else
      _ ->
        {:error,
         "Supply exactly one result per pending call ID for the current tool round (64 KiB maximum)."}
    end
  end

  defp execute(run, source, setup, connection, secret) do
    default = if run.provider == "openai", do: &OpenAIReplay.run/6, else: &GeminiReplay.run/6
    driver = Application.get_env(:dodo_router, :voice_replay_driver, default)
    # Per-run state for repeated calls with identical arguments.
    Process.put(:recorded_tools, source.tools)

    outcome =
      if is_list(source.pcm) do
        DodoRouter.Proxy.SessionReplay.run(
          run.provider,
          secret,
          run.model,
          setup,
          source.pcm,
          &session_tools(run, &1),
          source.listener,
          run.id
        )
      else
        driver.(secret, run.model, setup, source.history, source.pcm, &tools(run, &1))
      end

    case outcome do
      {:ok, result} -> save(run, source, setup, connection, result)
      {:error, reason} when is_binary(reason) -> fail(run, reason)
      _ -> fail(run, "Voice replay failed.")
    end
  rescue
    _ -> fail(run, "Voice replay failed. Check the provider and recording before retrying.")
  end

  defp tools(%{tool_mode: "disabled"}, _), do: {:error, "The model requested a disabled tool."}

  defp tools(%{tool_mode: "recorded"}, calls) do
    Enum.reduce_while(calls, {:ok, []}, fn call, {:ok, acc} ->
      tools = Process.get(:recorded_tools)

      case Enum.find_index(
             tools,
             &(&1.name == call["name"] and &1.args == Map.get(call, "args", %{}))
           ) do
        nil ->
          {:halt,
           {:error,
            "No unused recorded result matches the tool name and arguments. Try live tools."}}

        index ->
          {tool, rest} = List.pop_at(tools, index)
          Process.put(:recorded_tools, rest)
          {:cont, {:ok, acc ++ [reply(call, tool.response)]}}
      end
    end)
  end

  defp tools(run, calls) do
    with {:ok, round_id} <- begin_round(run, calls) do
      await_results(run, round_id, System.monotonic_time(:millisecond) + @tool_timeout_ms)
    end
  end

  defp session_tools(%{tool_mode: "disabled"}, {:start, _}),
    do: {:error, "The model requested a disabled tool."}

  defp session_tools(run, {:start, calls}), do: begin_round(run, calls)

  defp session_tools(run, {:poll, id}) do
    Repo.one(
      from v in __MODULE__, where: v.id == ^run.id and v.round_id == ^id, select: v.results
    )
  end

  defp session_tools(run, :clear),
    do: set_state(run, status: "running", round_id: nil, calls: nil, results: nil)

  defp session_tools(run, :heartbeat), do: set_state(run, status: "running")

  defp begin_round(run, calls) do
    ids =
      for %{"id" => id, "name" => name} <- calls,
          is_binary(id) and id != "" and is_binary(name),
          do: id

    if length(Enum.uniq(ids)) == length(calls) and byte_size(Jason.encode!(calls)) <= 65_536 do
      round_id = Ecto.UUID.generate()
      set_state(run, status: "waiting_for_tools", round_id: round_id, calls: calls, results: nil)
      {:ok, round_id}
    else
      {:error, "The provider returned invalid or oversized tool calls."}
    end
  end

  defp reply(call, response), do: Map.put(Map.take(call, ~w(id name)), "response", response)

  defp await_results(run, round_id, deadline) do
    case Repo.one(
           from v in __MODULE__,
             where: v.id == ^run.id and v.round_id == ^round_id,
             select: v.results
         ) do
      replies when is_list(replies) ->
        set_state(run, results: nil, round_id: nil)
        {:ok, replies}

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(150)
          await_results(run, round_id, deadline)
        else
          {:error, "Timed out waiting for live tool results."}
        end
    end
  end

  defp set_state(run, attrs),
    do:
      Repo.update_all(from(v in __MODULE__, where: v.id == ^run.id),
        set: Keyword.put(attrs, :updated_at, DateTime.utc_now())
      )

  defp fail(run, message) do
    set_state(run, status: "failed", error: message, round_id: nil, calls: nil, results: nil)
    {:error, message}
  end

  defp price(_, _, []), do: {nil, ["No usage reported."]}

  defp price("openai", model, segments), do: {total_cost(model, :realtime, segments), []}

  # Function-only Gemini 3.8 completions may omit the output modality.
  # Price just the reported prompt and thoughts in that segment.
  defp price("google", model, segments) do
    {tools, [answer]} = Enum.split(segments, -1)

    {tools, omitted} =
      Enum.map_reduce(tools, 0, fn usage, count ->
        n = usage["responseTokenCount"]

        if is_integer(n) and n > 0 and usage["responseTokensDetails"] in [nil, []] do
          {Map.put(usage, "responseTokenCount", 0), count + n}
        else
          {usage, count}
        end
      end)

    cost = total_cost(model, :gemini_live, [answer | tools])

    warnings =
      if omitted > 0,
        do: ["Google did not itemize #{omitted} tool output tokens. The estimate excludes them."],
        else: []

    {cost, warnings}
  end

  defp total_cost(model, format, segments) do
    Enum.reduce_while(segments, Decimal.new(0), fn usage, acc ->
      case AudioCost.estimate(model, format, usage) do
        nil -> {:halt, nil}
        amount -> {:cont, Decimal.add(acc, amount)}
      end
    end)
  end

  defp save(run, source, setup, {key_id, slug}, result) do
    usage = result.usage
    segments = Map.get(result, :usage_segments, [usage])

    {cost, warnings} =
      case Realtime.protocol(run.provider, run.model) do
        :duplex ->
          {nil, ["Duplex usage is cumulative. Duration pricing unavailable."]}

        :gpt_live ->
          cost = AudioCost.estimate(nil, :gpt_live, usage)
          warnings = if usage["finalized"], do: [], else: ["GPT-Live duration is provisional."]

          if cost do
            {cost, warnings}
          else
            {nil,
             [
               "Missing GPT-Live usage or backend pricing. Check the timeline for known costs."
               | warnings
             ]}
          end

        _ ->
          price(run.provider, Models.get_model_by_id(run.provider, run.model), segments)
      end

    openai? = run.provider == "openai"
    tokens = usage["backend_tokens"] || usage

    summary = %{
      if(openai?, do: :usage, else: :usageMetadata) => usage,
      status: result.status,
      mode: Map.get(source, :mode, "turn"),
      listener: Map.get(source, :listener),
      usageSegments: segments,
      pricingWarnings: warnings,
      transcript: result.transcript,
      timeline: result.timeline
    }

    attrs = %{
      router_id: source.log.router_id,
      request_id: run.id,
      replayed_from_id: source.log.id,
      status: "success",
      http_status: 200,
      traffic_type: "conversation_fork",
      call_type: "realtime",
      final_provider: run.provider,
      final_model: run.model,
      session_id: "voice-replay-" <> run.id,
      request_body:
        Jason.encode!(%{
          if(openai?, do: :session, else: :setup) => setup,
          mode: Map.get(source, :mode, "turn"),
          listener: Map.get(source, :listener),
          history_items: length(source.history),
          tool_mode: run.tool_mode
        }),
      response_body: Jason.encode!(summary),
      estimated_cost_usd:
        if(slug == "openai-codex" and run.model != "gpt-live-1.2", do: Decimal.new(0), else: cost),
      list_cost_usd: cost,
      prompt_tokens: usage["promptTokenCount"] || tokens["input_tokens"],
      completion_tokens: usage["responseTokenCount"] || tokens["output_tokens"],
      total_tokens: usage["totalTokenCount"] || tokens["total_tokens"],
      cache_read_tokens:
        usage["cachedContentTokenCount"] || tokens["cached_tokens"] ||
          get_in(usage, ["input_token_details", "cached_tokens"]),
      latency_ms: result.latency_ms,
      ttfb_ms: result.ttfb_ms,
      truncation_flags: Map.get(result, :truncation_flags, []),
      tools_invoked:
        Enum.uniq(for %{"type" => "tool_call", "name" => name} <- result.timeline, do: name),
      attempted_steps: [
        %{
          provider: run.provider,
          provider_key_id: key_id,
          provider_key_slug: slug,
          model: run.model,
          position: 0,
          status: "success",
          latency_ms: result.latency_ms
        }
      ]
    }

    {info, clips} = result.capture

    case Logs.create_voice_log(attrs, info, clips) do
      {:ok, _} -> set_state(run, status: "completed")
      _ -> fail(run, "Could not save the replay log.")
    end
  end
end
