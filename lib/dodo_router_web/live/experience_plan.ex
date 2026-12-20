defmodule DodoRouterWeb.ExperiencePlan do
  @moduledoc "Turn the observed production path into a reviewable, isolated comparison."
  use DodoRouterWeb, :html
  import Phoenix.LiveView, only: [start_async: 3]
  alias DodoRouter.{Models, Providers}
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
    |> assign(planner: state, page_title: "Compare experiences")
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
    models = if provider, do: Models.offerable_model_ids(provider, []), else: []

    params = %{
      "count" => to_string(min(5, length(path["cases"]))),
      "seconds" => "30",
      "max_cost_usd" => "5"
    }

    suggest(%{state | path: path, params: params, models: models, proposal: nil}, state.goal)
  end

  defp strategy("quality"), do: "model"
  defp strategy(goal), do: goal

  defp suggest(state, goal) do
    s = Enum.find(state.path["suggestions"], &(&1["goal"] == strategy(goal)))
    effort = if s, do: s["reasoning_effort"], else: state.path["reasoning_effort"]

    params =
      Map.merge(state.params, %{
        "model" => s["model"] || "",
        "reasoning_effort" => effort || "",
        "goal" => goal
      })

    %{state | goal: goal, params: params, proposal: nil}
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

      {"estimate", %{"plan" => p}} ->
        params =
          Map.merge(
            state.params,
            Map.take(p, ~w(model reasoning_effort count seconds max_cost_usd voice_log_id))
          )

        state = %{state | params: params, proposal: nil}

        opts =
          params
          |> Map.reject(fn {k, v} -> k == "voice_log_id" and v == "" end)
          |> Map.new(fn
            {k, n} when k in ~w(count seconds max_cost_usd) -> {k, number(n)}
            {"reasoning_effort", ""} -> {"reasoning_effort", nil}
            other -> other
          end)

        with {:ok, d} <- plan(state.path, opts),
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

  defp plan(path, %{"goal" => "quality"} = opts) do
    with {:ok, d} <- Experiences.plan(path, Map.put(opts, "goal", "model")) do
      {:ok,
       Map.put(
         d,
         "objective",
         "Which reply best answers the request? Judge accuracy, relevance and clarity before revealing the models."
       )}
    end
  end

  defp plan(path, opts), do: Experiences.plan(path, opts)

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
        <.link
          id="choose-manually"
          class="link link-hover text-sm text-primary"
          navigate={~p"/experiments/pipelines/from-traffic?#{Map.put(@plan.filters, "manual", "1")}"}
        >
          Choose requests manually <.icon name="hero-arrow-up-right" class="size-4" />
        </.link>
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
              navigate={
                ~p"/experiments/pipelines?#{Map.put(Map.take(@plan.filters, ["application_id"]), "new", "1")}"
              }
              class="btn btn-sm"
            >
              Start with your own prompt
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
            <.proposal proposal={@proposal} path={@path} />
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
              <.form for={@form} id="experience-form" phx-submit="plan-estimate" class="space-y-4">
                <% suggestion = Enum.find(@path["suggestions"], &(&1["goal"] == strategy(@plan.goal))) %>
                <p class="text-sm">
                  {if suggestion,
                    do: suggestion["reason"],
                    else: "No automatic suggestion for this goal. Enter a model on this connection."}
                </p>
                <div class="grid sm:grid-cols-2 gap-3">
                  <.input
                    field={@form[:model]}
                    label="Challenger"
                    list="xp-models"
                    required
                    placeholder="Enter a model ID"
                  />
                  <datalist id="xp-models">
                    <option :for={m <- @plan.models} value={m}></option>
                  </datalist>
                  <.input
                    field={@form[:reasoning_effort]}
                    type="select"
                    label="Reasoning"
                    options={[
                      {"Provider default", ""}
                      | Enum.map(~w(none minimal low medium high xhigh), &{String.capitalize(&1), &1})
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
                    :if={@speech || @plan.voices != []}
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
      <p class="text-lg">
        {@path["model"]} · {@path["reasoning_effort"] || "Default"}
        <span class="mx-2 opacity-60">vs</span>
        <strong>{@candidate["model"]} · {@candidate["reasoning_effort"] || "Default"}</strong>
      </p>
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
        <.link href={~p"/logs/#{voice["id"]}"} class="link text-primary" target="_blank">
          Inspect speech settings
        </.link>
      </p>
      <ol class="divide-y divide-base-300">
        <li
          :for={{item, i} <- Enum.with_index(@cases, 1)}
          class="py-3 flex items-center gap-3 text-sm"
        >
          <span class="pipe-letter">{i}</span><span class="grow">{item["preview"]}</span>
          <.link
            href={~p"/logs/#{item["writer_log_id"]}"}
            class="text-primary whitespace-nowrap"
            target="_blank"
          >
            View request ↗
          </.link>
        </li>
      </ol>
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
