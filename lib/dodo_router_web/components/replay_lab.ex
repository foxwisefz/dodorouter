defmodule DodoRouterWeb.ReplayLab do
  use DodoRouterWeb, :html

  def lab(assigns) do
    ~H"""
    <button type="button" popovertarget="replay-lab" class="btn btn-sm btn-ghost">
      <.icon name="hero-play" class="size-4" /> Try a replay
    </button>
    <section
      popover="auto"
      id="replay-lab"
      phx-hook="ReplayLab"
      phx-update="ignore"
      aria-labelledby="lab-title"
      class="m-auto w-[min(42rem,94vw)] max-h-[90vh] rounded-2xl border border-base-300 bg-base-100 text-base-content p-6 shadow-2xl backdrop:bg-black/35"
    >
      <div class="flex items-center justify-between gap-3">
        <p class="text-xs font-medium text-primary">
          Simulated example · No provider calls
        </p>
        <div class="flex gap-2">
          <button type="button" id="reset-replay" data-reset class="btn btn-xs btn-ghost">
            <.icon name="hero-arrow-path" class="size-3.5" /> Reset
          </button>
          <button
            type="button"
            popovertarget="replay-lab"
            popovertargetaction="hide"
            aria-label="Close example"
            class="btn btn-sm btn-circle btn-ghost"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>
      </div>
      <h2 id="lab-title" class="mt-2 text-lg font-semibold tracking-tight">
        Should speech cancel an unfinished story?
      </h2>
      <p class="mt-1 text-sm text-base-content/70">
        A listener asks for a story at 0 s. Speech is detected at 3 s. The request repeats at 4 s.
        Both policies stop active playback when speech begins.
      </p>
      <div class="my-5 grid gap-4 sm:grid-cols-2 sm:gap-6">
        <div :for={
          {key, label, initial, upper} <- [
            {"writer", "Time to first sentence", 2800, 6000},
            {"synthesis", "Speech synthesis", 500, 2000}
          ]
        }>
          <div class="mb-1 flex justify-between gap-2 text-sm font-medium">
            <label for={"replay-#{key}"}>{label}</label>
            <output :if={key == "writer"} for="replay-writer" data-writer-time class="tabular-nums">
              2.8 s
            </output>
            <output
              :if={key == "synthesis"}
              for="replay-synthesis"
              data-synthesis-time
              class="tabular-nums"
            >
              0.5 s
            </output>
          </div>
          <input
            type="range"
            id={"replay-#{key}"}
            min="100"
            max={upper}
            step="100"
            value={initial}
            class="w-full cursor-pointer accent-primary"
          />
        </div>
      </div>
      <div class="grid gap-3 sm:grid-cols-2">
        <article
          :for={{title, i} <- [{"Cancel on speech", 0}, {"Keep working until playback", 1}]}
          class={["min-w-0 rounded-xl p-4", if(i == 1, do: "bg-primary/5", else: "bg-base-200/70")]}
        >
          <h3 class="text-sm font-semibold">{title}</h3>
          <div class="mt-2 flex flex-wrap items-baseline gap-x-2">
            <span data-first-playback={i} class="text-2xl font-semibold tracking-tight tabular-nums">
              —
            </span>
            <span class="text-xs text-base-content/65">to first playback</span>
          </div>
          <div aria-hidden="true" class="mt-3">
            <div class="relative h-2 rounded-full bg-base-content/10">
              <div
                data-delay={i}
                class={[
                  "h-full w-0 rounded-full motion-safe:transition-[width]",
                  if(i == 1, do: "bg-primary", else: "bg-base-content/55")
                ]}
              >
              </div>
              <span class="absolute top-1/2 left-1/4 h-4 w-px -translate-y-1/2 bg-base-content">
              </span>
            </div>
            <div class="relative mt-2 flex justify-between text-[11px] tabular-nums text-base-content/65">
              <span>0 s</span>
              <span class="absolute left-1/4 -translate-x-1/2">3 s · speech</span>
              <span>12 s</span>
            </div>
          </div>
          <p data-note={i} class="mt-3 text-sm text-base-content/75"></p>
        </article>
      </div>
      <p data-outcome role="status" class="mt-4 text-sm font-medium"></p>
      <.link data-compare navigate={~p"/experiments?view=compare"} class="btn btn-sm btn-primary mt-4">
        Compare these timelines <.icon name="hero-arrow-right" class="size-4" />
      </.link>
    </section>
    """
  end
end
