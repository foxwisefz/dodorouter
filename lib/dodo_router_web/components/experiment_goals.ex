defmodule DodoRouterWeb.ExperimentGoals do
  use DodoRouterWeb, :html

  attr :app_params, :map, required: true

  def methods(assigns) do
    ~H"""
    <section class="ex-surface p-4 space-y-2" id="experiment-methods">
      <div class="flex items-center flex-wrap gap-3 text-sm">
        <div class="grow">
          <h2 class="font-semibold">Blind review</h2>
          <p class="ex-note">Compare the same examples without seeing model names.</p>
        </div>
        <details class="group">
          <summary class="btn btn-sm btn-ghost">
            Change review method
            <.icon name="hero-chevron-down" class="size-4 group-open:rotate-180" />
          </summary>
          <div class="grid gap-1 mt-2">
            <.link
              id="review-automated"
              class="rounded-xl p-3 hover:bg-base-200"
              navigate={~p"/logs?#{Map.put(@app_params, "review", "automated")}"}
            >
              <strong>Automated review</strong>
              <p class="ex-note">Choose a request and score answers against a rubric.</p>
            </.link>
            <.link
              id="choose-requests"
              class="rounded-xl p-3 hover:bg-base-200"
              navigate={~p"/experiments?#{Map.put(@app_params, "view", "batch")}"}
            >
              <strong>Replay selected requests</strong>
              <p class="ex-note">Try one model on up to ten text requests.</p>
            </.link>
          </div>
        </details>
        <.link
          :if={@app_params["application_id"]}
          id="experiment-collections"
          class="btn btn-sm btn-ghost"
          navigate={~p"/applications/#{@app_params["application_id"]}/collections"}
        >
          <.icon name="hero-bookmark" class="size-4" /> Saved collections
        </.link>
      </div>
    </section>
    """
  end
end
