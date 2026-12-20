defmodule DodoRouterWeb.ExperiencePlan do
  @moduledoc "Turn the observed production path into a reviewable, isolated comparison."
  use DodoRouterWeb, :html
  import Phoenix.LiveView, only: [start_async: 3]
  alias DodoRouter.Providers
  alias DodoRouter.Pipelines.{Experiences, Sources, Trials}

  def start(socket, routers, params) do
    %{current_scope: scope, ids: ids} = socket.assigns
    filters = Map.take(params, ~w(router_id session_id))
    keys = Providers.list_model_keys(scope.user)

    state = %{
      paths: nil,
      preferred: params["path"],
      goal: if(params["goal"] in ~w(speed quality cost model), do: params["goal"], else: "model"),
      voices: [],
      filters: Map.merge(filters, socket.assigns.app_params),
      routers: Enum.map(routers, &{&1.slug, &1.id}),
      keys: Map.new(keys, &{&1.id, &1.label}),
      providers: Map.new(keys, &{&1.id, &1.provider_slug}),
      proposal: nil,
      path: nil,
      params: %{},
      models: []
    }

    socket
    |> assign(planner: state, page_title: "New experiment")
    |> start_async(:journeys, fn ->
      with {:ok, paths} <- Experiences.discover(scope, ids, filters) do
        voices =
          if Enum.any?(paths, &is_nil(&1["speech"])), do: Sources.voices(scope, ids), else: []

        {:ok, paths, voices}
      end
    end)
  end

  def loaded(socket, {:ok, {:ok, paths, voices}}) do
    plan = %{socket.assigns.planner | paths: paths, voices: voices}

    selected =
      if plan.preferred,
        do: Enum.find(paths, &(&1["id"] == plan.preferred)),
        else: List.first(paths)

    if plan.preferred && !selected do
      unavailable(
        socket,
        "That example is no longer available. Use Find traffic to choose again."
      )
    else
      assign(socket, :planner, choose(plan, selected))
    end
  end

  def loaded(socket, {:ok, {:error, msg}}), do: unavailable(socket, msg)

  def loaded(socket, _),
    do: unavailable(socket, "Couldn’t load traffic. Try a specific router or session.")

  defp unavailable(socket, msg),
    do: assign(socket, planner: %{socket.assigns.planner | paths: []}, error: msg)

  defp choose(state, nil), do: state

  defp choose(state, path) do
    provider = state.providers[path["provider_key_id"]]

    models =
      if provider do
        for model <- Experiences.writers(provider),
            do: {model.model_id, Experiences.efforts(model)}
      else
        []
      end

    params = %{
      "count" => to_string(min(5, length(path["cases"]))),
      "seconds" => "30",
      "max_cost_usd" => "5"
    }

    suggest(%{state | path: path, params: params, models: models, proposal: nil}, state.goal)
  end

  defp suggest(state, goal) do
    s = Enum.find(state.path["suggestions"], &(&1["goal"] == goal))
    effort = s["reasoning_effort"]

    params =
      Map.merge(state.params, %{
        "model" => s["model"] || "",
        "reasoning_effort" => effort || "",
        "goal" => goal
      })

    %{state | goal: goal, params: params, proposal: nil}
  end

  defp form_params(state, submitted) do
    Map.merge(
      state.params,
      Map.take(submitted, ~w(model reasoning_effort count seconds max_cost_usd voice_log_id))
    )
  end

  # Copy only in-memory choices. The detailed controls reload owned inputs
  # and require a fresh estimate. No prompts or connection IDs go in the URL.
  def selection(%{proposal: %{d: definition}}), do: definition
  def selection(%{path: nil}), do: %{}

  def selection(%{path: path, params: p}) do
    opts = options(p)

    case Experiences.plan(path, opts) do
      {:ok, definition} ->
        definition

      {:error, _} ->
        count =
          case opts["count"] do
            n when n in 1..20 -> n
            _ -> 1
          end

        candidate =
          Map.take(opts, ~w(model reasoning_effort))
          |> Map.put("provider_key_id", path["provider_key_id"])

        Map.take(opts, ~w(voice_log_id max_cost_usd seconds))
        |> Map.merge(%{
          "cases" =>
            Enum.take(path["cases"], count)
            |> Enum.map(&Map.take(&1, ~w(writer_log_id speech_log_id))),
          "candidates" => [candidate]
        })
    end
  end

  def change(socket, action, payload) do
    a = socket.assigns
    state = a.planner

    case {action, payload} do
      {"path", %{"path" => id}} ->
        assign(socket,
          planner: choose(state, Enum.find(state.paths, &(&1["id"] == id))),
          error: nil
        )

      {"goal", %{"goal" => goal}} when goal in ~w(model cost speed quality) ->
        assign(socket, planner: suggest(state, goal), error: nil)

      {"edit", _} ->
        assign(socket, planner: %{state | proposal: nil}, error: nil)

      {"configure", %{"plan" => p}} ->
        params = form_params(state, p)

        params =
          if params["model"] != state.params["model"] do
            levels = levels(state.models, params["model"])
            desired = state.path["reasoning_effort"]
            Map.put(params, "reasoning_effort", if(desired in levels, do: desired, else: ""))
          else
            params
          end

        assign(socket, planner: %{state | params: params, proposal: nil}, error: nil)

      {"estimate", %{"plan" => p}} ->
        params = form_params(state, p)

        state = %{state | params: params, proposal: nil}

        opts = options(params)

        with {:ok, d} <- Experiences.plan(state.path, opts),
             {:ok, price} <- Trials.submit(a.current_scope, a.ids, d, "estimate") do
          assign(socket, planner: %{state | proposal: %{d: d, price: price}}, error: nil)
        else
          {:error, msg} -> assign(socket, planner: state, error: msg)
        end

      {act, %{"token" => token}} when act in ["save", "run"] and not is_nil(state.proposal) ->
        %{d: d, price: price} = state.proposal

        with true <- token == stamp(state.proposal),
             {:ok, ^price} <- Trials.submit(a.current_scope, a.ids, d, "estimate") do
          {:launch, Trials.submit(a.current_scope, a.ids, d, act)}
        else
          _ ->
            assign(socket,
              planner: %{state | proposal: nil},
              error: "The estimate changed. Review the updated comparison before running."
            )
        end

      _ ->
        socket
    end
  end

  defp options(params) do
    params
    |> Map.reject(fn {k, v} -> k == "voice_log_id" and v == "" end)
    |> Map.new(fn
      {k, n} when k in ~w(count seconds max_cost_usd) -> {k, number(n)}
      {"reasoning_effort", ""} -> {"reasoning_effort", nil}
      other -> other
    end)
  end

  defp levels(models, model), do: elem(List.keyfind(models, model, 0, {model, []}), 1)

  defp reasoning_options([]) do
    for level <- ~w(none minimal low medium high xhigh),
        do: {String.capitalize(level) <> " · unverified", level}
  end

  defp reasoning_options(levels), do: Enum.map(levels, &{String.capitalize(&1), &1})

  defp rationale(plan) do
    params = plan.params

    match =
      Enum.find(
        plan.path["suggestions"],
        &(&1["goal"] == plan.goal and &1["model"] == params["model"] and
            (&1["reasoning_effort"] || "") == params["reasoning_effort"])
      )

    cond do
      match ->
        match["reason"]

      params["model"] == "" ->
        "No compatible suggestion for this goal. Choose a model on this connection."

      params["reasoning_effort"] == "" and plan.path["reasoning_effort"] != nil ->
        "Provider default replaces the recorded #{plan.path["reasoning_effort"]} reasoning setting. Review both changes if you switch writers."

      true ->
        "Custom comparison. Check the settings and source requests before you run."
    end
  end

  defp number(v) when is_binary(v) do
    case Jason.decode(v) do
      {:ok, n} when is_number(n) -> n
      _ -> nil
    end
  end

  defp number(_), do: nil

  defp stamp(p),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(p, [:deterministic])) |> Base.url_encode64()

  defp money(n), do: "$" <> :erlang.float_to_binary(n / 1, decimals: 4)

  defp label(p, keys) do
    speech = p["speech"]

    Enum.join(
      [
        p["router"],
        p["model"],
        keys[p["provider_key_id"]],
        p["reasoning_effort"] || "default",
        if(speech, do: "#{speech["voice"]} · #{speech["connection"]}", else: "Writing only")
      ],
      " · "
    )
  end

  def editor(assigns) do
    p = assigns.plan

    assigns =
      assign(assigns,
        path: p.path,
        speech: get_in(p.path, ["speech"]),
        proposal: p.proposal,
        cases:
          case number(p.params["count"]) do
            n when n in 1..20 -> Enum.take(p.path["cases"], n)
            _ -> []
          end,
        app_params: Map.take(p.filters, ["application_id"]),
        form: to_form(p.params, as: :plan),
        filter: to_form(p.filters, as: :filter)
      )

    ~H"""
    <section class="xp-workspace space-y-5">
      <div class="pipe-title">
        <.form
          for={@filter}
          phx-submit="plan-filter"
          id="experience-filter"
          class="flex flex-wrap items-center gap-2"
        >
          <.input
            field={@filter[:router_id]}
            type="select"
            options={@plan.routers}
            prompt="All writing routers"
            aria-label="Writing router"
          />
          <.input field={@filter[:session_id]} placeholder="Any session" aria-label="Session ID" />
          <button class="btn btn-sm btn-ghost" type="submit">Find traffic</button>
        </.form>
        <button
          :if={@plan.paths != nil}
          type="button"
          id="choose-manually"
          phx-click="plan-customize"
          class="btn btn-sm btn-ghost text-primary"
        >
          <.icon name="hero-adjustments-horizontal" class="size-4" />
          Customize examples and candidates
        </button>
      </div>
      <p :if={@error} role="alert" class="alert alert-error" id="pipeline-error">{@error}</p>
      <%= cond do %>
        <% is_nil(@plan.paths) -> %>
          <div class="pipe-hero flex gap-3 items-center" role="status">
            <span class="loading loading-spinner loading-sm"></span>Finding linked requests in recent traffic…
          </div>
        <% is_nil(@path) -> %>
          <section :if={!@error} class="pipe-hero space-y-2">
            <h2 class="text-xl font-semibold">No replayable writing requests here yet</h2>
            <p>
              Try another router or session. A comparison needs a captured text prompt and its original connection.
            </p>
            <.link
              :if={@app_params["application_id"]}
              navigate={~p"/applications/#{@app_params["application_id"]}/conversations"}
              class="btn btn-sm"
            >
              Browse conversations
            </.link>
          </section>
        <% true -> %>
          <div class="xp-path" id="experience-path">
            <div class="pipe-title">
              <span class="ex-kicker">Observed in production</span>
              <.form
                :if={length(@plan.paths) > 1 && !@proposal}
                for={to_form(%{"path" => @path["id"]})}
                id="choose-path"
                phx-change="plan-path"
              >
                <.input
                  type="select"
                  name="path"
                  value={@path["id"]}
                  id="selected-path"
                  aria-label="Production path"
                  options={
                    for p <- @plan.paths,
                        do: {"#{label(p, @plan.keys)} · #{length(p["cases"])} examples", p["id"]}
                  }
                />
              </.form>
            </div>
            <div class="xp-route">
              <div>
                <.icon name="hero-chat-bubble-left-right" class="size-5 text-primary" />
                <strong>
                  {@path["router"]}
                </strong>
                <small>
                  {length(@path["cases"])} recent {if length(@path["cases"]) == 1,
                    do: "example",
                    else: "examples"}
                </small>
              </div>
              <.icon name="hero-arrow-right" class="size-5 opacity-40" />
              <div>
                <.icon name="hero-pencil-square" class="size-5 text-primary" />
                <strong>
                  {@path["model"]}
                </strong>
                <small>
                  Writing · {@path["reasoning_effort"] || "Default"} reasoning · {@plan.keys[
                    @path["provider_key_id"]
                  ]}
                </small>
              </div>
              <.icon name="hero-arrow-right" class="size-5 opacity-40" />
              <div :if={@speech}>
                <.icon name="hero-speaker-wave" class="size-5 text-primary" />
                <strong>
                  {@speech["model"]}
                </strong>
                <small>
                  {@speech["router"]} · Voice {@speech["voice"]} · {@speech["connection"]}
                </small>
              </div>
              <div :if={!@speech}>
                <.icon name="hero-document-text" class="size-5 text-primary" />
                <strong>
                  Writing only
                </strong>
                <small>No unambiguous narration link</small>
              </div>
            </div>
            <p class="ex-note">
              {if @speech,
                do:
                  "Each pair uses the same voice settings. The listening test includes the measured wait for audio.",
                else:
                  if(@plan.voices == [],
                    do: "Compare writing alone. No reusable voice was found in recent traffic.",
                    else: "Choose a test voice to hear both versions, or compare writing alone."
                  )}
            </p>
          </div>
          <%= if @proposal do %>
            <.proposal
              proposal={@proposal}
              path={@path}
              connection={@plan.keys[@path["provider_key_id"]]}
              app_params={@app_params}
            />
          <% else %>
            <section class="ex-surface p-6 space-y-5">
              <h2 class="text-xl font-semibold">What would you like to improve?</h2>
              <div class="xp-goals sm:!grid-cols-2 lg:!grid-cols-4">
                <button
                  :for={
                    {goal, icon, title} <- [
                      {"model", "hero-sparkles", "Try a new model"},
                      {"quality", "hero-star", "Improve answers"},
                      {"speed", "hero-bolt",
                       if(@speech, do: "Start speaking sooner", else: "Respond sooner")},
                      {"cost", "hero-banknotes", "Spend less"}
                    ]
                  }
                  id={"goal-#{goal}"}
                  phx-click="plan-goal"
                  phx-value-goal={goal}
                  aria-pressed={to_string(@plan.params["goal"] == goal)}
                >
                  <.icon name={icon} class="size-5" />{title}
                </button>
              </div>
              <.form
                for={@form}
                id="experience-form"
                phx-change="plan-configure"
                phx-submit="plan-estimate"
                class="space-y-4"
              >
                <p class="rounded-xl bg-primary/5 p-4 text-sm" id="plan-reason">
                  {rationale(@plan)}
                </p>
                <div class="grid sm:grid-cols-2 gap-3">
                  <.input
                    field={@form[:model]}
                    label="Challenger"
                    phx-debounce="250"
                    list="xp-models"
                    required
                    placeholder="Enter a model ID"
                  />
                  <datalist id="xp-models">
                    <option :for={{m, _} <- @plan.models} value={m}></option>
                  </datalist>
                  <.input
                    field={@form[:reasoning_effort]}
                    type="select"
                    label="Reasoning"
                    options={[
                      {"Provider default", ""}
                      | reasoning_options(levels(@plan.models, @plan.params["model"]))
                    ]}
                  />
                </div>
                <div :if={!@speech && @plan.voices != []} class="rounded-xl bg-base-200/60 p-4">
                  <.input
                    type="select"
                    field={@form[:voice_log_id]}
                    label="Listen with a test voice"
                    prompt="Writing only"
                    options={
                      for v <- @plan.voices,
                          do:
                            {"#{v["voice"]} · #{v["model"]} · #{v["router"]} · #{v["connection"]} · #{String.slice(v["id"], 0, 6)}",
                             v["id"]}
                    }
                  />
                  <p class="ex-note">
                    Use one recorded voice configuration for all takes. This creates new narration and adds synthesis costs.
                  </p>
                </div>
                <div class="xp-limits grid sm:grid-cols-3 gap-3">
                  <.input
                    field={@form[:count]}
                    label="Examples"
                    type="number"
                    min="1"
                    max={length(@path["cases"])}
                    required
                  />
                  <.input
                    :if={@speech || @plan.params["voice_log_id"] not in [nil, ""]}
                    field={@form[:seconds]}
                    label="Seconds per audio clip"
                    type="number"
                    min="1"
                    max="60"
                    required
                  />
                  <.input
                    field={@form[:max_cost_usd]}
                    label="Spending limit (USD)"
                    type="number"
                    step="any"
                    min="0.0001"
                    max="1000"
                    required
                  />
                </div>
                <.evidence cases={@cases} app_params={@app_params} />
                <div class="pipe-title">
                  <p class="ex-note">
                    Recent examples, one per session where available. Previewing is free.
                  </p>
                  <button class="btn btn-primary" type="submit" phx-disable-with="Pricing…">
                    Preview comparison <.icon name="hero-arrow-right" class="size-4" />
                  </button>
                </div>
              </.form>
            </section>
          <% end %>
      <% end %>
    </section>
    """
  end

  defp evidence(assigns) do
    ~H"""
    <details
      :if={@cases != []}
      id="plan-cases"
      class="rounded-xl border border-base-300 p-4"
      open={length(@cases) <= 3}
    >
      <summary class="cursor-pointer font-medium text-sm">
        {length(@cases)} source {if length(@cases) == 1, do: "request", else: "requests"} · same prompts for both writers
      </summary>
      <ol class="mt-2 divide-y divide-base-300">
        <li
          :for={{item, i} <- Enum.with_index(@cases, 1)}
          class="flex flex-wrap items-center gap-3 py-3 text-sm"
        >
          <span class="pipe-letter">{i}</span>
          <div class="min-w-0 grow basis-56 break-words">
            <p>{item["preview"]}</p>
            <p class="text-xs text-base-content/60 font-mono">
              {item["session_id"] || "No session ID"}
            </p>
          </div>
          <.link
            href={~p"/logs/#{item["writer_log_id"]}?#{@app_params}"}
            class="text-primary hover:underline"
            target="_blank"
          >
            View request ↗
          </.link>
          <.link
            :if={item["speech_log_id"]}
            href={~p"/logs/#{item["speech_log_id"]}?#{@app_params}"}
            class="text-primary hover:underline"
            target="_blank"
          >
            Narration ↗
          </.link>
        </li>
      </ol>
    </details>
    """
  end

  defp proposal(assigns) do
    %{d: d, price: price} = assigns.proposal

    assigns =
      assign(assigns,
        d: d,
        price: price,
        candidate: hd(d["candidates"]),
        cases: Enum.take(assigns.path["cases"], length(d["cases"]))
      )

    ~H"""
    <section class="ex-surface p-6 space-y-5" id="experience-proposal">
      <div class="pipe-title">
        <h2 class="font-semibold text-xl">{@d["objective"]}</h2>
        <button class="btn btn-ghost btn-sm" id="change-plan" phx-click="plan-edit">
          Edit comparison
        </button>
      </div>
      <div class="grid gap-3 sm:grid-cols-2 text-sm">
        <div id="plan-changes" class="space-y-2 rounded-xl bg-primary/5 p-4 break-words">
          <h3 class="font-semibold">What changes</h3>
          <p :if={@path["model"] != @candidate["model"]}>
            Writer · {@path["model"]} → <strong>{@candidate["model"]}</strong>
          </p>
          <p :if={@path["reasoning_effort"] != @candidate["reasoning_effort"]}>
            Reasoning · {@path["reasoning_effort"] || "Provider default"} →
            <strong>{@candidate["reasoning_effort"] || "Provider default"}</strong>
          </p>
        </div>
        <div id="plan-fixed" class="space-y-2 rounded-xl bg-base-200/60 p-4 break-words">
          <h3 class="font-semibold">Held fixed</h3>
          <p>Prompt, context and connection · {@connection}</p>
          <p :if={@path["model"] == @candidate["model"]}>Writer · {@path["model"]}</p>
          <p :if={@path["reasoning_effort"] == @candidate["reasoning_effort"]}>
            Reasoning · {@path["reasoning_effort"] || "Provider default for each model"}
          </p>
          <p :if={@path["speech"] || @d["voice_log_id"]}>
            Same narration model, voice and settings for both versions
          </p>
        </div>
      </div>
      <p
        :if={
          @path["model"] != @candidate["model"] and
            @path["reasoning_effort"] != @candidate["reasoning_effort"]
        }
        class="text-sm text-warning"
      >
        Both model and reasoning change. This test cannot tell you which change made the difference.
      </p>
      <p class="ex-note">Live routing stays unchanged. Both versions run again in isolation.</p>
      <p>
        {@price.candidates} runs · {length(@cases)} {if length(@cases) == 1,
          do: "matched pair",
          else: "matched pairs"} · {if @path["speech"] || @d["voice_log_id"],
          do: "Up to #{@d["seconds"]} seconds of narration each",
          else: "Text only"}
      </p>
      <p :if={@d["voice_log_id"]} class="text-sm" id="test-voice">
        <% voice = @price.voice %> Test voice · {voice["voice"]} · {voice["model"]} · {voice["router"]} · {voice[
          "connection"
        ]}
        <.link
          href={~p"/logs/#{voice["id"]}?#{@app_params}"}
          class="link text-primary"
          target="_blank"
        >
          Inspect speech settings
        </.link>
      </p>
      <.evidence cases={@cases} app_params={@app_params} />
      <p class="ex-note">
        Each pair sends the same context to both writers. Blind labels change for each pair. Application buffering, tool calls and device playback are outside this comparison.
      </p>
      <p :for={warning <- @price.warnings} class="text-sm text-warning">{warning}</p>
      <div class="pipe-title">
        <div>
          <strong class="text-xl tabular-nums">{money(@price.estimated_max_usd)}</strong>
          maximum list cost
          <p class="ex-note">Budget {money(@price.max_cost_usd)}</p>
        </div>
        <div class="flex gap-2">
          <button
            id="save-plan"
            phx-click="plan-save"
            phx-value-token={stamp(@proposal)}
            class="btn"
            phx-disable-with="Saving…"
          >
            Save draft
          </button>
          <button
            id="run-plan"
            phx-click="plan-run"
            phx-value-token={stamp(@proposal)}
            disabled={@price.estimated_max_usd > @price.max_cost_usd}
            class="btn btn-primary"
            data-confirm="Start this paid comparison with the displayed settings?"
            phx-disable-with="Starting…"
          >
            Run comparison
          </button>
        </div>
      </div>
      <p :if={@price.estimated_max_usd > @price.max_cost_usd} class="text-error">
        Over budget. Edit the comparison to reduce the sample size or change your limit.
      </p>
    </section>
    """
  end
end
