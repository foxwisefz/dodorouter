defmodule DodoRouterWeb.MemoryPanel do
  use DodoRouterWeb, :html
  alias Phoenix.LiveView.JS

  def panel(assigns) do
    ~H"""
    <section
      id="memory"
      class="scroll-mt-20 rounded-2xl bg-base-100 border border-base-300 overflow-hidden"
    >
      <header class="flex flex-wrap items-center justify-between gap-3 p-5">
        <div>
          <p class="text-xs uppercase tracking-widest font-semibold text-base-content/65">
            Memory · {if @report, do: @report.observations, else: 0} observations
          </p>
          <h2 class="text-lg font-semibold mt-1">{title(@report)}</h2>
        </div>
        <span class="text-xs text-base-content/70">App evidence · No inference</span>
      </header>
      <div :if={!@report} class="px-5 pb-4 text-sm">
        Send context.started, context.lost and memory.availability on the same session to trace reconnects.
        <a class="link" href="https://www.dodorouter.com/docs/api/context-continuity/">
          See Elixir example
        </a>
      </div>
      <div :if={@report} class="text-sm">
        <p :if={@report.partial} class="px-5 pb-3">
          Only the latest 2,000 observations are available. Evidence is incomplete.
        </p>
        <p :if={@report.reconnects == []} class="px-5 pb-3">
          No linked reconnect reported. Select an event on the Memory track to inspect what the app recorded.
        </p>
        <details
          :for={{r, index} <- Enum.with_index(Enum.reverse(@report.reconnects))}
          open={index == 0}
          class="group border-t border-base-300"
        >
          <summary class="px-5 py-3 cursor-pointer hover:bg-base-200">
            <span class="font-semibold">{title(r)}</span>
            · <time>{Calendar.strftime(r.started_at, "%H:%M:%S UTC")}</time>
            <span class="ml-2 text-base-content/65 break-all">
              {r.previous_context_id || "Unknown"} → {r.context_id}
            </span>
          </summary>
          <div class="px-5 pb-5">
            <ol class="grid gap-3 md:grid-cols-3">
              <li class="bg-base-200/60 rounded-xl p-4">
                <p class="font-medium">1 · Connection</p>
                <p class="mt-2">
                  {if r.timeout_id,
                    do: "Microphone acknowledgement timeout",
                    else: "No linked client cause"}
                </p>
                <p :if={r.recovery_ms} class="font-semibold">{r.recovery_ms / 1000} s to reconnect</p>
                <p :if={r.related_timeout_id}>
                  Related timeout reported separately. Cause unconfirmed.
                </p>
                <.jump event={r.timeout_id || r.related_timeout_id} label="Device report" />
                <.jump event={r.loss_id} label="Loss" />
              </li>
              <li class="bg-base-200/60 rounded-xl p-4">
                <p class="font-medium">2 · Provider context</p>
                <p class="mt-2">
                  {String.capitalize(r.connection)} connection · {resume(r.resume_requested)}
                </p>
                <p class="font-semibold">Restoration {r.restoration}</p>
                <.jump event={r.event_id} label="Connection start" />
              </li>
              <li class="bg-base-200/60 rounded-xl p-4">
                <p class="font-medium">3 · Transcript retrieval</p>
                <p class="mt-2">Previous connection · {r.eligibility}</p>
                <p :if={r.reason} class="font-semibold break-words">
                  {String.replace(r.reason, "_", " ")}
                </p>
                <.jump event={r.policy_id} label="Policy" />
              </li>
            </ol>
            <p class="mt-3">
              <%= if r.at_reconnect do %>
                At reconnect · {r.at_reconnect.embedded} of {r.at_reconnect.passages} passages embedded.
                <.jump event={r.at_reconnect.event_id} label="Inspect" />
              <% else %>
                Indexing at reconnect is unknown.
              <% end %>
            </p>
            <p :if={r.audit}>
              Later inspection · {Calendar.strftime(r.audit.observed_at, "%Y-%m-%d %H:%M:%S UTC")} · {r.audit.embedded} of {r.audit.passages} passages embedded.
              <.jump event={r.audit.event_id} label="Inspect" />
            </p>
            <p class="mt-3 border-l-2 border-primary pl-3">{advice(r.status)}</p>
          </div>
        </details>
        <p :for={issue <- @report.issues} class="px-5 pb-3">
          {diagnosis(issue.kind)} · {Calendar.strftime(issue.at, "%H:%M:%S UTC")}
          <.jump event={issue.event_id} label="Inspect" />
          <.jump
            :for={{ref, n} <- Enum.with_index(issue.related_ids, 1)}
            event={ref}
            label={"Evidence #{n}"}
          />
        </p>
      </div>
      <div class="border-t border-base-300 p-5 space-y-3 text-sm">
        <div class="flex items-center justify-between flex-wrap gap-3">
          <div>
            <h3 class="font-semibold">Would the earlier context matter?</h3>
            <p>
              Ask a judge about one answer. Relevance alone cannot establish why the answer failed.
            </p>
          </div>
          <button
            :if={!@form}
            type="button"
            id="open-memory-judge"
            class="btn btn-sm btn-outline"
            phx-click="open_memory"
          >
            Set up paid review
          </button>
        </div>
        <div :if={@form && @keys == []}>
          <.link navigate={~p"/providers"} class="link">Connect a text provider</.link>
          to choose a judge.
        </div>
        <.form
          :if={@form && @keys != [] && !@quote}
          for={@form}
          id="memory-judge"
          phx-submit="preview_memory"
          class="space-y-2"
        >
          <p>
            Paste authorized excerpts or select a transcript in the timeline and add it here. Prefer redacted text. No audio or other session data is sent automatically.
          </p>
          <div class="grid gap-3 md:grid-cols-2">
            <.input
              field={@form[:history]}
              type="textarea"
              label="Earlier evidence"
              required
              maxlength="4096"
            />
            <.input
              field={@form[:criteria]}
              type="textarea"
              label="Assessment criteria"
              required
              maxlength="4096"
            />
            <.input
              field={@form[:question]}
              type="textarea"
              label="Subsequent question"
              required
              maxlength="4096"
            />
            <.input
              field={@form[:answer]}
              type="textarea"
              label="Actual answer"
              required
              maxlength="4096"
            />
          </div>
          <div class="grid gap-3 md:grid-cols-3">
            <.input
              field={@form[:provider_key_id]}
              type="select"
              options={@keys}
              label="Judge connection"
              prompt="Select connection"
              phx-change="memory_connection"
              required
            />
            <.input
              field={@form[:model]}
              label="Priced text model ID"
              placeholder="Choose or enter model ID"
              list="memory-models"
              required
            />
            <datalist id="memory-models">
              <option :for={id <- @models} value={id}></option>
            </datalist>
            <.input
              field={@form[:budget_usd]}
              label="List cost limit (USD)"
              type="number"
              min="0.000001"
              max="100"
              step="any"
              required
            />
          </div>
          <button class="btn btn-sm btn-primary" phx-disable-with="Checking…">
            Preview cost · Free
          </button>
        </.form>
        <div :if={@quote} id="memory-preview" class="rounded-xl p-4 bg-base-200 space-y-3">
          <p class="font-semibold">
            One call · {@quote.provider} / {@quote.model} · estimated up to {usd(@quote.estimate_usd)} · limit {usd(
              @quote.budget_usd
            )}
          </p>
          <p>
            Only these four fields and the reviewer instructions go to the provider. The result is saved and may quote your text. The limit checks estimated list cost before dispatch. Provider charges can differ.
          </p>
          <details open>
            <summary class="cursor-pointer">Check outgoing excerpts</summary>
            <p
              :for={k <- ~w(history question answer criteria)}
              class="whitespace-pre-wrap break-words mt-2"
            >
              <b>{String.capitalize(k)}</b> · {@form.params[k]}
            </p>
          </details>
          <button
            type="button"
            id="run-memory-judge"
            disabled={@busy}
            phx-click="run_memory"
            class="btn btn-primary btn-sm"
          >
            {if @busy, do: "Reviewing…", else: "Confirm paid review"}
          </button>
          <button type="button" disabled={@busy} phx-click="edit_memory" class="btn btn-ghost btn-sm">
            Edit
          </button>
        </div>
        <p :if={@error} role="alert" class="text-error">{@error}</p>
        <div id="memory-reviews" phx-update="stream" class="space-y-3">
          <article :for={{id, r} <- @reviews} id={id} class="rounded-xl border border-base-300 p-4">
            <p class="font-semibold">
              Judge · {String.capitalize(r.verdict)} · {r.provider} / {r.model} · {Calendar.strftime(
                r.inserted_at,
                "%Y-%m-%d %H:%M UTC"
              )}
            </p>
            <p class="mt-1">
              {r.explanation || "No result yet. Check provider usage before starting a new review."}
            </p>
            <p :if={r.suspected_issues != []}>
              Suspected · {Enum.map_join(r.suspected_issues, ", ", &String.replace(&1, "_", " "))}
            </p>
            <p :if={r.evidence_ids != []}>Cited excerpts · {Enum.join(r.evidence_ids, ", ")}</p>
            <p :if={r.input_tokens && r.output_tokens}>
              {r.input_tokens} input · {r.output_tokens} output tokens
            </p>
            <p :if={r.cost_usd} class="text-base-content/75">
              {usd(r.cost_usd)} · {if r.cost_basis == "reported_tokens",
                do: "list cost from reported tokens",
                else: "estimated cost, usage missing"}
            </p>
            <div
              :if={r.verdict in ~w(relevant irrelevant insufficient)}
              class="flex flex-wrap gap-2 items-center pt-2"
            >
              Your assessment
              <button
                :for={choice <- ~w(agree disagree unsure)}
                phx-click="rate_memory"
                phx-value-id={r.id}
                phx-value-choice={choice}
                aria-pressed={to_string(r.review == choice)}
                class={["btn btn-xs", r.review == choice && "btn-primary"]}
              >
                {String.capitalize(choice)}
              </button>
            </div>
          </article>
        </div>
      </div>
    </section>
    """
  end

  defp jump(assigns) do
    ~H"""
    <button
      :if={@event}
      type="button"
      class="link link-primary text-xs mr-2 mt-2"
      phx-click={JS.dispatch("memory:inspect", to: "#conversation-player", detail: %{event: @event})}
    >
      {@label} ↗
    </button>
    """
  end

  defp diagnosis("failed"), do: "Memory operation failed"
  defp diagnosis("timeout"), do: "Recall timed out"

  defp diagnosis("stale_revision"),
    do: "A superseded revision was supplied. Check whether the question was historical."

  defp diagnosis("indexing_race"),
    do:
      "The expected revision was written before recall and indexed afterward. Check other search paths."

  defp diagnosis("omitted_selection"),
    do: "Selected evidence was missing from the complete context report."

  defp resume(true), do: "resumption requested"
  defp resume(false), do: "no resumption requested"
  defp resume(nil), do: "request unknown"
  defp title(%{status: "risk"}), do: "Context continuity at risk"
  defp title(%{status: "gap"}), do: "Context continuity gap detected"
  defp title(%{status: "unknown"}), do: "Incomplete continuity evidence"
  defp title(%{status: "issue"}), do: "Memory issue reported"
  defp title(_), do: "Context and memory"

  defp advice(s) when s in ~w(gap risk),
    do:
      "Transcript recall excluded the previous connection. Check whether recent exchanges can be restored or made searchable. The effect on this answer is unknown."

  defp advice("unknown"),
    do: "Check for missing, ambiguous or delayed observations before drawing conclusions."

  defp advice(_),
    do: "Eligibility or reported restoration alone cannot prove which words reached the model."

  defp usd(n), do: "$" <> :erlang.float_to_binary(n * 1.0, decimals: 6)
end
