defmodule DodoRouterWeb.ExperimentGoals do
  use DodoRouterWeb, :html

  def recommendations(assigns) do
    ~H"""
    <section id="experiment-discovery" class="rounded-2xl bg-slate-900 text-white p-6 space-y-4">
      <.async_result :let={path} assign={@opportunity}>
        <:loading>
          <p class="animate-pulse text-sm">Finding comparable requests on {@app.name}…</p>
        </:loading>
        <:failed>Recent requests unavailable. Choose a goal below to try a specific route.</:failed>
        <%= cond do %>
          <% is_nil(path) -> %>
            <h2 class="text-xl font-semibold">Start with a conversation</h2>
            <p class="text-sm text-slate-300">
              No eligible writing requests yet. Send a text request with prompt capture enabled or choose a recorded voice turn to replay.
            </p>
            <.link class="btn btn-sm" navigate={~p"/applications/#{@app.id}/conversations"}>
              Browse conversations →
            </.link>
          <% path.options == [] -> %>
            <h2 class="text-xl font-semibold">Try a different writer on {path.router}</h2>
            <p class="text-sm text-slate-300">
              Found {path.count} examples with {path.model}. No matching suggestion is available on this connection.
            </p>
            <.link
              id="compare-application"
              navigate={
                ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, path: path.id]}"
              }
              class="btn btn-sm"
            >
              Choose a writer →
            </.link>
          <% true -> %>
            <div>
              <p class="uppercase tracking-widest text-xs font-semibold text-emerald-200 mb-2">
                From your traffic
              </p>
              <h2 class="text-2xl font-semibold tracking-tight">Changes worth testing</h2>
              <p class="mt-1 text-sm text-slate-300">
                Based on recent requests and the models available on your connections.
              </p>
            </div>
            <div class="grid gap-3 sm:grid-cols-[repeat(auto-fit,minmax(min(100%,15rem),1fr))]">
              <.link
                :for={s <- path.options}
                id={"suggest-#{s.goal}"}
                navigate={
                  ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, path: s.id, goal: s.goal]}"
                }
                class="group text-white rounded-xl bg-white/5 border border-white/15 hover:border-emerald-200 p-4 flex flex-col gap-3 text-sm transition-colors"
              >
                <div class="flex gap-3 justify-between items-center">
                  <strong class="text-emerald-200">
                    {%{
                      "speed" => "Less reasoning",
                      "cost" => "Lower token price",
                      "model" => "Different writer"
                    }[s.goal]}
                  </strong>
                  <.icon name="hero-arrow-up-right" class="size-4 group-hover:text-emerald-200" />
                </div>
                <p class="text-lg leading-snug font-semibold wrap-anywhere">
                  {if s.goal == "speed",
                    do: "#{s.model} · #{s.effort} → #{s.next_effort}",
                    else: "#{s.model} → #{s.candidate}"}
                </p>
                <p class="text-slate-300">{s.reason}</p>
                <div class="mt-auto border-t border-white/15 pt-3 text-xs text-slate-300 wrap-anywhere">
                  {s.route} · {s.count} {if s.count == 1, do: "example", else: "examples"}<br />{if s.speech,
                    do: "Keep #{s.speech} narration",
                    else: "Text only · No linked narration"}
                </div>
              </.link>
            </div>
            <p class="text-xs text-slate-300">
              Review examples and spending limits before running. Production routing stays unchanged.
            </p>
        <% end %>
      </.async_result>
    </section>
    """
  end

  attr :application_id, :string, default: nil

  def chooser(assigns) do
    filters = if assigns.application_id, do: %{application_id: assigns.application_id}, else: %{}

    traffic = fn goal ->
      ~p"/experiments/pipelines/from-traffic?#{Map.put(filters, :goal, goal)}"
    end

    goals = [
      {"speed", "hero-bolt", "Speed", "Get the first words out sooner.", traffic.("speed")},
      {"quality", "hero-star", "Quality", "Judge replies without seeing model names.",
       traffic.("quality")},
      {"cost", "hero-banknotes", "Cost", "Try a lower rate on the same requests.",
       traffic.("cost")},
      {"model", "hero-sparkles", "Model", "Test a new model against the current one.",
       traffic.("model")},
      {"custom", "hero-adjustments-horizontal", "Custom",
       "Pick requests, prompts and candidates.",
       ~p"/experiments/pipelines/from-traffic?#{Map.put(filters, :manual, 1)}"}
    ]

    assigns = assign(assigns, goals: goals, filters: filters)

    ~H"""
    <section class="space-y-4" id="experiment-goals" aria-labelledby="experiment-question">
      <div>
        <h2 id="experiment-question" class="text-xl font-semibold tracking-tight">
          Start with a goal
        </h2>
        <p class="mt-1 text-sm text-base-content/65">
          Choose the route and examples you want to test.
        </p>
      </div>
      <div class="grid gap-3 sm:grid-cols-2 xl:grid-cols-5">
        <.link
          :for={{key, icon, title, detail, url} <- @goals}
          id={"start-#{key}"}
          navigate={url}
          class="group text-base-content rounded-2xl border border-base-300 bg-base-100 p-4 transition-colors hover:border-primary hover:bg-primary/5 focus-visible:outline-primary"
        >
          <div class="flex items-center gap-2">
            <.icon name={icon} class="size-5 text-primary" />
            <span class="font-semibold">{title}</span>
            <.icon
              name="hero-arrow-up-right"
              class="ml-auto size-4 text-base-content/40 group-hover:text-primary"
            />
          </div>
          <p class="mt-2 text-sm text-base-content/70">{detail}</p>
        </.link>
      </div>
      <details class="rounded-xl border border-base-300 p-4 text-sm" id="experiment-tools">
        <summary class="cursor-pointer font-medium">More ways to compare</summary>
        <div class="mt-3 flex flex-wrap gap-x-5 gap-y-2">
          <.link
            id="compare-experiences"
            navigate={~p"/experiments/pipelines/from-traffic?#{@filters}"}
            class="link link-primary"
          >
            Compare experiences
          </.link>
          <.link
            :if={@application_id}
            navigate={~p"/applications/#{@application_id}/collections"}
            class="link link-primary"
          >
            Saved conversations
          </.link>
          <.link
            id="open-pipelines"
            navigate={~p"/experiments/pipelines?#{Map.put(@filters, :new, 1)}"}
            class="link link-primary"
          >
            Build a custom experiment
          </.link>
        </div>
        <p :if={@application_id} class="mt-4 text-xs font-semibold text-base-content/65">
          Other options
        </p>
        <div class="mt-2 flex flex-wrap gap-x-5 gap-y-2">
          <.link id="compare-models" navigate={~p"/logs?#{@filters}"} class="link link-primary">
            Compare models with a scoring rubric
          </.link>
          <.link
            navigate={~p"/applications/#{@application_id}/conversations?filter=captures"}
            class="link link-primary"
          >
            Recorded requests
          </.link>
          <.link
            :if={@application_id}
            navigate={~p"/experiments?#{Map.put(@filters, :view, "batch")}"}
            class="link link-primary"
          >
            Batch replay
          </.link>
          <.link
            :if={@application_id}
            navigate={~p"/experiments?#{Map.put(@filters, :view, "compare")}"}
            class="link link-primary"
          >
            Compare timelines
          </.link>
        </div>
      </details>
    </section>
    """
  end
end
