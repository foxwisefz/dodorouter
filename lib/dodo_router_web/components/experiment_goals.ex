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
              <h2 class="text-2xl font-semibold tracking-tight">Worth trying</h2>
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
