defmodule DodoRouterWeb.ExperimentCompare do
  use DodoRouterWeb, :html

  attr :policies, :boolean, default: false

  def viewer(assigns) do
    ~H"""
    <section id="experiment-compare" phx-hook="ExperimentCompare" phx-update="ignore" class="ec">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 class="text-lg font-semibold tracking-tight">Compare timelines</h2>
          <p class="text-sm text-base-content/70" data-label>Loading example…</p>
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
      <p class="mt-2 text-xs text-base-content/65">
        Choose a replay bundle or two JSON traces and optional WAV files together. Files stay in this tab.
      </p>
      <details :if={@policies} class="mt-3 rounded-lg bg-base-200 p-3 text-sm">
        <summary class="font-medium cursor-pointer">
          Simulate interruption policies across Walkbot sessions
        </summary>
        <p class="my-2 text-base-content/70">
          Select up to 100 exported JSON traces with story.requested events. Compare cancelling on speech with continuing the story. This local simulation assumes 2.8 s to write and 0.5 s to synthesize.
        </p>
        <input
          type="file"
          multiple
          accept=".json"
          data-policies
          aria-label="Walkbot trace exports"
          class="file-input file-input-sm"
        />
        <div data-reports class="mt-3 grid gap-3 sm:grid-cols-2"></div>
      </details>
      <p data-error class="mt-2 text-sm text-error empty:hidden" role="alert"></p>
      <div class="mt-5 flex flex-wrap items-center gap-3">
        <button type="button" data-play class="btn btn-sm btn-primary min-w-18" disabled>Play</button>
        <span data-clock class="font-mono text-xs"></span>
        <div class="join ml-auto">
          <button
            :for={{name, index} <- [{"A · Original", 0}, {"B · Candidate", 1}]}
            class="btn btn-sm join-item"
            type="button"
            data-side={index}
            aria-pressed={to_string(index == 0)}
          >
            {name}
          </button>
        </div>
        <label class="flex items-center gap-2 text-xs">
          <.icon name="hero-speaker-wave" class="size-4" />
          <select id="compare-mode" class="select select-sm" aria-label="Audio source">
            <option value="source">Source audio</option>
            <option value="device">Device playback</option>
          </select>
        </label>
      </div>
      <div class="my-3 text-xs text-base-content/65" data-sound></div>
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
      <div class="my-4 grid gap-2 sm:grid-cols-2" data-inspect></div>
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
      <p class="mt-2 text-xs text-base-content/65" data-window></p>
    </section>
    """
  end
end
