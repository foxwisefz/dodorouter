defmodule DodoRouterWeb.ExperienceReview do
  @moduledoc "Blind playback and preference collection for matched traffic samples."
  use DodoRouterWeb, :html

  attr :exp, :map, required: true

  def review(assigns) do
    groups =
      assigns.exp["runs"]
      |> Enum.group_by(& &1["scenario"])
      |> Enum.sort()
      |> Enum.map(fn {n, runs} ->
        %{
          n: n,
          runs: runs,
          choice: choice(runs),
          ready: Enum.all?(runs, &(&1["status"] == "completed"))
        }
      end)

    assigns =
      assign(assigns,
        groups: groups,
        first: Enum.find(groups, List.first(groups), &(&1.ready && !&1.choice)),
        reviewed: Enum.count(groups, & &1.choice),
        audio: Enum.any?(assigns.exp["runs"], & &1["audio"])
      )

    ~H"""
    <section
      :if={@first}
      id="experience-review"
      phx-hook="ExperienceReview"
      class="ex-surface er-panel"
    >
      <header class="pipe-title">
        <h2 class="font-semibold text-lg">Which experience would you ship?</h2>
        <span class="ex-note">{@reviewed} of {length(@groups)} reviewed</span>
      </header>
      <p :if={@audio} class="ex-note">
        After loading, each clip recreates the measured wait from the writing request to the first playable audio.
        This excludes experiment queues and device playback lag.
      </p>
      <nav :if={length(@groups) > 1} class="er-tabs" aria-label="Scenarios">
        <button
          :for={group <- @groups}
          type="button"
          data-open={group.n}
          aria-controls={"scenario-#{group.n}"}
          aria-current={if @first.n == group.n, do: "step"}
          aria-label={"Scenario #{group.n}" <> if(group.choice, do: ", reviewed", else: "")}
        >
          <.icon :if={group.choice} name="hero-check" class="size-3" />
          {group.n}
        </button>
      </nav>
      <section
        :for={group <- @groups}
        id={"scenario-#{group.n}"}
        hidden={@first.n != group.n}
        data-case={group.n}
      >
        <h3 class="ex-kicker my-3">Scenario {group.n}</h3>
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
              <% run["status"] != "completed" -> %>
                <p class="text-sm">Sample unavailable · {run["status"]}</p>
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
              :if={group.ready}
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
            :if={group.ready}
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
            Incomplete scenario. Reveal results to see what happened.
          </p>
          <button
            :if={group.n < length(@groups)}
            type="button"
            class="btn btn-sm"
            data-open={group.n + 1}
          >
            Next scenario <.icon name="hero-arrow-right" class="size-4" />
          </button>
        </div>
      </section>
    </section>
    """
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
