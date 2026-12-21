defmodule DodoRouterWeb.ExperienceReview do
  @moduledoc "Blind playback and preference collection for matched traffic samples."
  use DodoRouterWeb, :html

  attr :exp, :map, required: true

  def review(assigns) do
    cancelled = assigns.exp["status"] == "cancelled"

    groups =
      assigns.exp["runs"]
      |> Enum.group_by(& &1["scenario"])
      |> Enum.sort()
      |> Enum.map(fn {n, runs} ->
        ready = length(runs) >= 2 and Enum.all?(runs, &available?/1)
        %{n: n, runs: runs, choice: ready && choice(runs), ready: ready}
      end)

    eligible = Enum.filter(groups, & &1.ready)
    pending = for g <- eligible, !g.choice, do: g.n

    assigns =
      assign(assigns,
        groups: groups,
        first: List.first(pending) || (groups != [] && hd(groups).n),
        pending: pending,
        total: length(eligible),
        reviewed: length(eligible) - length(pending),
        incomplete: length(groups) - length(eligible),
        cancelled: cancelled,
        audio: Enum.any?(assigns.exp["runs"], &(&1["audio"] && available?(&1)))
      )

    ~H"""
    <section
      id="experience-review"
      phx-hook="ExperienceReview"
      class="ex-surface er-panel"
      tabindex="0"
      aria-labelledby="review-question"
    >
      <header class="pipe-title">
        <h2 id="review-question" class="font-semibold text-lg">
          {if @total > 0 and !@cancelled,
            do:
              if(@exp["objective"] in [nil, ""],
                do: "Which experience would you ship?",
                else: @exp["objective"]
              ),
            else: "No comparison available"}
        </h2>
        <div :if={@total > 0 and !@cancelled} class="er-count" role="status">
          <progress
            class="progress progress-primary"
            value={@reviewed}
            max={@total}
            aria-label="Reviewed scenarios"
          >
          </progress>
          {@reviewed} of {@total} reviewed
        </div>
      </header>
      <p :if={@incomplete > 0} class="ex-note">
        {@incomplete} incomplete · Only scenarios with a full set of samples can receive a vote.
      </p>
      <p :if={@audio} class="ex-note">
        Playback includes the measured wait for speech when available. Loading, experiment queues and device lag are excluded.
      </p>
      <p :if={@audio || length(@groups) > 1} class="er-keys">
        <span :if={@audio}><kbd>A</kbd> <kbd>B</kbd> Press a sample’s letter to play or stop</span>
        <span :if={length(@groups) > 1}><kbd>←</kbd> <kbd>→</kbd> Switch scenarios</span>
        <span :if={@audio}><kbd>Esc</kbd> Stop</span>
      </p>
      <nav :if={length(@groups) > 1} class="er-tabs" aria-label="Scenarios">
        <button
          :for={group <- @groups}
          type="button"
          data-open={group.n}
          aria-controls={"scenario-#{group.n}"}
          aria-current={if @first == group.n, do: "step"}
          aria-label={"Scenario #{group.n}" <> scenario_state(group)}
          data-ready={to_string(group.ready)}
        >
          <.icon :if={!group.ready} name="hero-minus" class="size-3" />
          <.icon :if={group.choice} name="hero-check" class="size-3" />
          {group.n}
        </button>
      </nav>
      <section
        :for={group <- @groups}
        id={"scenario-#{group.n}"}
        hidden={@first != group.n}
        data-case={group.n}
      >
        <div class="pipe-title my-3">
          <h3 class="ex-kicker" tabindex="-1">Scenario {group.n}</h3>
          <span :if={group.choice} class="er-saved" role="status">
            <.icon name="hero-check-circle" class="size-4" />
            {if group.choice == "tie", do: "Saved · No preference", else: "Choice saved"}
          </span>
        </div>
        <div class="er-grid">
          <article
            :for={run <- group.runs}
            class="er-take"
            data-picked={to_string(run["id"] == group.choice)}
          >
            <% label = run["label"] |> String.split("-") |> List.last() %>
            <h4 class="flex items-center gap-2 font-semibold">
              <span class="er-letter">{label}</span> Experience {label}
            </h4>
            <%= cond do %>
              <% !available?(run) -> %>
                <p class="er-unavailable">
                  <.icon name="hero-minus-circle" class="size-5" />
                  {if run["status"] == "completed",
                    do: "No output recorded",
                    else: "Sample unavailable · #{run["status"]}"}
                </p>
              <% run["audio"] -> %>
                <div
                  id={"playback-#{run["id"]}"}
                  phx-update="ignore"
                  data-clip={~p"/experiments/pipelines/#{@exp["id"]}/audio/#{run["id"]}"}
                  data-delay={run["first_audio_ms"]}
                  data-state="idle"
                  class="er-player"
                >
                  <button
                    type="button"
                    data-play
                    aria-keyshortcuts={label}
                    aria-label={"Play experience #{label}"}
                    aria-pressed="false"
                  >
                    <.icon name="hero-play-solid" class="size-6" />
                    <.icon name="hero-stop-solid" class="size-6" />
                  </button>
                  <div class="grow min-w-0">
                    <div class="er-progress" aria-hidden="true">
                      <div></div>
                    </div>
                    <div class="flex justify-between mt-2 text-xs">
                      <span role="status" data-message>Play from start</span>
                      <button data-skip type="button" class="link text-primary" hidden>
                        Skip wait
                      </button>
                    </div>
                  </div>
                </div>
                <details :if={run["output"]} class="text-sm">
                  <summary class="cursor-pointer ex-note">Read transcript</summary>
                  <p class="er-text">{run["output"]}</p>
                </details>
              <% true -> %>
                <p class="er-text">{run["output"]}</p>
            <% end %>
            <button
              :if={group.ready and !@cancelled}
              id={"prefer-#{run["id"]}"}
              class="btn mt-auto"
              aria-pressed={to_string(run["id"] == group.choice)}
              phx-click="prefer"
              phx-value-scenario={group.n}
              phx-value-run={run["id"]}
            >
              <.icon :if={run["id"] == group.choice} name="hero-check" class="size-4" />
              {if run["id"] == group.choice, do: "Preferred #{label}", else: "Prefer #{label}"}
            </button>
          </article>
        </div>
        <div class="pipe-title mt-4">
          <button
            :if={group.ready and !@cancelled}
            class="btn btn-sm btn-ghost"
            aria-pressed={to_string(group.choice == "tie")}
            id={"tie-#{group.n}"}
            phx-click="prefer"
            phx-value-scenario={group.n}
            phx-value-run="tie"
          >
            <.icon :if={group.choice == "tie"} name="hero-check" class="size-4" /> No preference
          </button>
          <p :if={!group.ready} class="ex-note">
            This scenario can’t be rated. Reveal results for details.
          </p>
          <% next = next_pending(@pending, group.n) %>
          <button
            :if={next && !@cancelled}
            type="button"
            class={["btn btn-sm", group.choice && "btn-primary"]}
            data-next
            data-open={next}
          >
            {if group.ready && !group.choice, do: "Skip for now", else: "Next unreviewed"}
            <.icon name="hero-arrow-right" class="size-4" />
          </button>
        </div>
      </section>
      <footer class="pipe-title er-footer">
        <div role="status">
          <%= cond do %>
            <% @cancelled -> %>
              <strong>Trial cancelled</strong>
              <p class="ex-note">Any available samples are read-only.</p>
            <% @total == 0 -> %>
              <p class="ex-note">Reveal results to inspect the run and any errors.</p>
            <% @pending == [] -> %>
              <strong>Review complete</strong>
              <p class="ex-note">See which models you preferred and compare their speed and cost.</p>
            <% true -> %>
              <p class="ex-note">Revealing shows model names and ends blind voting on this page.</p>
          <% end %>
        </div>
        <button
          type="button"
          id="pipeline-reveal"
          phx-click="reveal"
          class={[
            "btn btn-sm",
            if(@pending == [] or @cancelled, do: "btn-primary", else: "btn-ghost")
          ]}
        >
          <.icon name="hero-eye" class="size-4" /> Reveal results
        </button>
      </footer>
    </section>
    """
  end

  defp available?(%{"status" => "completed", "audio" => true}), do: true

  defp available?(%{"status" => "completed", "output" => output}) when is_binary(output),
    do: String.trim(output) != ""

  defp available?(_), do: false

  defp scenario_state(%{ready: false}), do: ", incomplete"
  defp scenario_state(%{choice: nil}), do: ""
  defp scenario_state(_), do: ", reviewed"

  defp next_pending(pending, current) do
    Enum.find(pending, &(&1 > current)) || Enum.find(pending, &(&1 < current))
  end

  defp choice(runs) do
    Enum.find_value(runs, fn run ->
      Enum.find_value(run["ratings"], fn
        %{"source" => "preference", "choice" => "preferred"} -> run["id"]
        %{"source" => "preference", "choice" => "tie"} -> "tie"
        _ -> nil
      end)
    end)
  end
end
