defmodule DodoRouterWeb.ExperimentDecision do
  @moduledoc "Shared navigation for saved experiments, independently of the review method."
  use DodoRouterWeb, :html

  attr :title, :string, required: true
  attr :method, :string, required: true
  attr :app_id, :string, default: nil
  attr :decision_id, :string, default: nil
  attr :evidence_id, :string, default: nil
  slot :inner_block
  slot :actions

  def header(assigns) do
    ~H"""
    <header id="experiment-decision-header" class="space-y-3 mb-5">
      <.link
        id="experiment-back"
        navigate={if @app_id, do: ~p"/applications/#{@app_id}/experiments", else: ~p"/experiments"}
        class="inline-flex items-center gap-1 text-sm font-medium text-primary hover:underline"
      >
        <.icon name="hero-arrow-left" class="size-4" /> Experiments
      </.link>
      <div class="flex items-center gap-4 justify-between flex-wrap">
        <div class="min-w-0">
          <p class="text-xs font-semibold tracking-wide text-base-content/65">{@method}</p>
          <h1 class="mt-1 text-3xl font-semibold tracking-tight wrap-anywhere">{@title}</h1>
          {render_slot(@inner_block)}
        </div>
        {render_slot(@actions)}
      </div>
      <nav
        :if={@decision_id && @evidence_id}
        aria-label="Experiment results"
        class="flex flex-wrap items-center gap-2 border-t border-base-300 pt-3 text-sm"
      >
        <a class="btn btn-sm btn-soft" href={"#"<>@decision_id}>Decision</a>
        <a class="btn btn-sm btn-ghost" href={"#"<>@evidence_id}>
          Evidence <.icon name="hero-arrow-down" class="size-3" />
        </a>
        <.link
          :if={@app_id}
          navigate={~p"/experiments/pipelines/from-traffic?application_id=#{@app_id}"}
          class="ml-auto font-medium text-primary hover:underline"
        >
          New experiment →
        </.link>
      </nav>
    </header>
    """
  end

  attr :label, :string, required: true
  attr :headline, :string, required: true
  attr :note, :string, required: true

  def verdict(assigns) do
    ~H"""
    <div class="space-y-1 min-w-0 wrap-anywhere" data-experiment-verdict>
      <p class="text-sm font-semibold text-primary">{@label}</p>
      <h2 class="font-semibold text-2xl tracking-tight tabular-nums">{@headline}</h2>
      <p class="text-sm text-base-content/75">{@note}</p>
    </div>
    """
  end

  # Only compare fully scored sets. A missing sample can otherwise make
  # a provider appear to lead simply because the hard cases failed.
  def score_summary(entries, unit) do
    scored = for {label, score} <- entries, is_number(score), do: {label, score}
    count = length(scored)
    total = length(entries)
    label = "#{count} of #{total} scored"

    cond do
      count < total ->
        {label, "Incomplete comparison", "Inspect missing results before comparing scores."}

      count < 2 ->
        {label, "No comparison yet", "You need at least two scored alternatives."}

      true ->
        [{name, top}, {_, next} | _] = Enum.sort_by(scored, &elem(&1, 1), :desc)

        if top == next do
          {label, "Tied at #{top}/#{unit}",
           "Check the individual responses, wait and cost before choosing."}
        else
          {label, "#{name} scored highest",
           "#{top}/#{unit} versus #{next}/#{unit} for the next highest score. Check the examples and cost before switching."}
        end
    end
  end
end
