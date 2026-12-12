defmodule DodoRouterWeb.ExperimentCompare do
  use DodoRouterWeb, :html

  attr :policies, :boolean, default: false

  def viewer(assigns) do
    ~H"""
    <section id="experiment-compare" phx-hook="ExperimentCompare" phx-update="ignore" class="ec">
      <div class="ec-head">
        <div class="min-w-0">
          <h2 class="text-lg font-semibold tracking-tight">Compare timelines</h2>
          <p class="text-sm text-base-content/65 break-words" data-label>Loading example…</p>
        </div>
        <div class="flex items-center gap-2">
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
      <p class="ec-caption">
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
