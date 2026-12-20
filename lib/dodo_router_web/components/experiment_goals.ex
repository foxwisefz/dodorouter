defmodule DodoRouterWeb.ExperimentGoals do
  use DodoRouterWeb, :html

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
          What would you like to improve?
        </h2>
        <p class="mt-1 text-sm text-base-content/65">
          Start with recent traffic. Review the inputs and estimate before running a paid comparison.
        </p>
      </div>
      <div class="grid gap-3 sm:grid-cols-2 xl:grid-cols-5">
        <.link
          :for={{key, icon, title, detail, url} <- @goals}
          id={"start-#{key}"}
          navigate={url}
          class="group rounded-2xl border border-base-300 bg-base-100 p-4 transition-colors hover:border-primary hover:bg-primary/5 focus-visible:outline-primary"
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
