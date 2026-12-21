defmodule DodoRouterWeb.ExperimentCompare do
  use DodoRouterWeb, :html

  def picker(assigns) do
    ~H"""
    <section id="compare-panel" class="space-y-5">
      <div class="ex-surface p-5 space-y-4">
        <div class="flex flex-wrap gap-3 items-center justify-between">
          <h1 class="text-2xl tracking-tight font-semibold">Compare conversations</h1>
          <.link
            :if={@original}
            navigate={compare_path(@app_params, nil, nil)}
            id="open-local-comparison"
            class="text-sm text-primary hover:underline"
          >
            Compare files or try an example
          </.link>
        </div>
        <p :if={@error} id="comparison-error" class="text-error text-sm" role="alert">{@error}</p>
        <div :if={@original} class="grid gap-3 md:grid-cols-2">
          <div
            :for={
              {letter, side, trace} <- [{"A", "original", @original}, {"B", "candidate", @candidate}]
            }
            :if={trace}
            class="flex gap-3 items-center rounded-xl bg-base-200/70 p-3"
          >
            <strong class="text-primary">{letter}</strong>
            <.link
              navigate={~p"/sessions/#{trace.session_id}/timeline?#{@app_params}"}
              class="flex-1 min-w-0 hover:text-primary"
              id={"comparison-#{side}"}
            >
              <span class="block truncate font-semibold">{trace.name || trace.session_id}</span>
              <span class="block truncate ex-note">
                <.local_time id={"compared-#{side}"} datetime={trace.started_at} format="datetime" />
                · {trace.session_id}
              </span>
            </.link>
            <.link
              :if={side == "candidate"}
              navigate={compare_path(@app_params, @original, nil)}
              class="btn btn-ghost btn-sm"
            >
              Change
            </.link>
          </div>
        </div>
        <details :if={!@candidate} open={@original != nil || @error != nil} id="conversation-picker">
          <summary class="font-medium cursor-pointer">
            {if @original, do: "Choose B to compare with A", else: "Choose a saved conversation"}
          </summary>
          <.form
            id="conversation-search"
            for={@query}
            phx-submit="find-conversation"
            phx-change="find-conversation"
            class="mt-3"
          >
            <.input
              field={@query[:q]}
              type="search"
              aria-label="Search conversations"
              placeholder="Search by conversation name, ID or router"
              phx-debounce="250"
              maxlength="160"
            />
          </.form>
          <div
            id="conversation-options"
            phx-update="stream"
            class="max-h-80 divide-y divide-base-300 overflow-auto"
          >
            <p id="comparison-empty" class="hidden only:block text-sm py-4 text-base-content/65">
              No other matching conversations.
            </p>
            <.link
              :for={{id, row} <- @options}
              id={id}
              navigate={compare_path(@app_params, @original, row)}
              class="flex gap-3 items-center justify-between py-3 hover:text-primary"
            >
              <div class="min-w-0">
                <span class="block font-medium truncate">{row.name || row.session_id}</span>
                <span class="block ex-note truncate">
                  {Enum.join(row.routers, " · ")} · {pluralize(row.requests, "request")} · {row.session_id}
                </span>
              </div>
              <.local_time
                id={"#{id}-time"}
                datetime={row.last_activity}
                format="datetime"
                class="ex-note"
              />
              <.icon name="hero-chevron-right" class="size-4 shrink-0" />
            </.link>
          </div>
        </details>
      </div>
      <p :if={@candidate} class="ex-note">
        Aligned at each conversation’s first event. Different inputs can change the result. This comparison makes no provider calls.
      </p>
      <.viewer :if={@candidate} recordings={[@original, @candidate]} />
      <.viewer :if={!@original && !@error} policies />
    </section>
    """
  end

  defp compare_path(app, nil, nil), do: ~p"/experiments?#{Map.put(app, "view", "compare")}"
  defp compare_path(app, nil, row), do: compare_path(app, row, nil)

  defp compare_path(app, original, candidate) do
    params = Map.merge(app, %{"view" => "compare", "session_id" => original.session_id})

    ~p"/experiments?#{if candidate, do: Map.put(params, "compare_to", candidate.session_id), else: params}"
  end

  attr :recordings, :list, default: nil
  attr :policies, :boolean, default: false

  def viewer(assigns) do
    ~H"""
    <section
      id="experiment-compare"
      data-recordings={@recordings && Jason.encode!(@recordings)}
      phx-hook="ExperimentCompare"
      phx-update="ignore"
      class="ec"
    >
      <div class="ec-head">
        <div class="min-w-0">
          <h2 class="text-lg font-semibold tracking-tight">Compare timelines</h2>
          <p class="text-sm text-base-content/65 break-words" data-label>
            {if @recordings, do: "Loading conversations…", else: "Loading example…"}
          </p>
        </div>
        <div :if={!@recordings} class="flex items-center gap-2">
          <button type="button" class="btn btn-sm btn-ghost" data-example>Example</button>
          <label class="btn btn-sm btn-outline has-focus-visible:ring-2">
            <.icon name="hero-folder-open" class="size-4" /> Open files
            <input
              id="compare-files"
              type="file"
              multiple
              accept=".json,.wav"
              class="sr-only"
              aria-label="Choose an SDK comparison bundle or two timelines with optional WAV files"
            />
          </label>
        </div>
      </div>
      <p :if={!@recordings} class="ec-caption">
        Drop a replay bundle or two JSON traces here, with any WAV files. Files stay in this tab.
      </p>
      <p data-error class="text-sm text-error empty:hidden" role="alert"></p>
      <div class="ec-insight" role="status">
        <h3 data-title></h3>
        <p data-explanation></p>
      </div>
      <div class="ec-controls">
        <div class="flex items-center gap-1">
          <button
            type="button"
            data-play
            aria-label="Play"
            class="btn btn-primary btn-circle btn-sm"
            disabled
          >
            <.icon name="hero-play-solid" class="size-4 ec-play" />
            <.icon name="hero-pause-solid" class="size-4 ec-pause" />
          </button>
          <button
            type="button"
            data-back
            class="btn btn-ghost btn-circle btn-sm"
            title="Previous moment"
            aria-label="Previous moment"
          >
            <.icon name="hero-backward" class="size-4" />
          </button>
          <button
            type="button"
            data-next
            class="btn btn-ghost btn-circle btn-sm"
            title="Next moment"
            aria-label="Next moment"
          >
            <.icon name="hero-forward" class="size-4" />
          </button>
          <span data-clock class="font-mono text-xs"></span>
        </div>
        <div class="flex items-center gap-2 flex-wrap">
          <div role="group" aria-label="Listen to one side" class="ec-switch">
            <button
              :for={{name, index} <- [{"A · Original", 0}, {"B · Candidate", 1}]}
              type="button"
              data-side={index}
              aria-pressed={to_string(index == 0)}
            >
              {name}
            </button>
          </div>
          <select id="compare-mode" class="select select-sm w-auto" aria-label="Audio source">
            <option value="source">Source audio</option>
            <option value="device">Device playback</option>
          </select>
        </div>
      </div>
      <p class="ec-caption" data-sound></p>
      <input
        id="compare-position"
        type="range"
        min="0"
        max="1"
        value="0"
        step="1"
        class="block w-full cursor-pointer accent-primary"
        aria-label="Scrub both timelines"
      />
      <div data-rows></div>
      <div class="ec-inspect" data-inspect></div>
      <details class="ec-disclosure">
        <summary>All measurements <span data-window></span></summary>
        <table class="w-full text-right text-sm tabular-nums">
          <thead>
            <tr>
              <th class="text-left">Metric</th>
              <th>Original</th>
              <th>Candidate</th>
              <th>Change</th>
            </tr>
          </thead>
          <tbody data-metrics></tbody>
        </table>
        <p class="ec-caption">
          Change is B minus A. A dash means no measurement. Counts include only reported events.
        </p>
      </details>
      <details :if={@policies} class="ec-disclosure">
        <summary>Simulate interruption policies <span>Walkbot sessions</span></summary>
        <p class="my-2 text-sm text-base-content/70">
          Choose up to 100 JSON exports with story.requested events. Compare cancelling on speech with continuing the story. The simulation assumes 2.8 s to write and 0.5 s to synthesize.
        </p>
        <input
          type="file"
          multiple
          accept=".json"
          data-policies
          aria-label="Walkbot trace exports"
          class="file-input file-input-sm"
        />
        <p data-policy-error class="text-sm text-error empty:hidden" role="alert"></p>
        <div data-reports class="mt-3 grid gap-3 sm:grid-cols-2"></div>
      </details>
    </section>
    """
  end
end
