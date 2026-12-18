defmodule DodoRouterWeb.ExperimentLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Providers, Routers, Traces.Experiment}

  @impl true
  def mount(params, _, socket) do
    scope = socket.assigns.current_scope
    ids = Enum.map(Routers.list_routers(scope.user), & &1.id)
    socket = assign(socket, page_title: "Experiments", ids: ids, run: nil, replies: nil)

    if params["id"] do
      case Experiment.get(scope, ids, params["id"]) do
        {:ok, run} ->
          {:ok, assign(socket, run: run, highlight: highlight(run))}

        {:error, message} ->
          {:ok, socket |> put_flash(:error, message) |> redirect(to: ~p"/experiments")}
      end
    else
      keys =
        Enum.map(
          Providers.list_model_keys(scope.user),
          &{"#{&1.label} · #{&1.provider_slug}", &1.id}
        )

      recent = DodoRouter.Pipelines.list(scope, ids) |> Enum.take(5)

      {:ok,
       socket
       |> stream(:comparisons, recent)
       |> assign(
         has_comparisons: recent != [],
         keys: keys,
         batch: nil,
         selected: [],
         rows: [],
         sessions: 0,
         running: false,
         form: to_form(%{"logs" => []}, as: :batch)
       )
       |> search("")
       |> refresh()}
    end
  end

  defp refresh(socket) do
    list =
      Experiment.recent_results(socket.assigns.current_scope, socket.assigns.ids)
      |> Enum.map(&Map.put(&1, :highlight, highlight(&1)))

    socket |> assign(empty: list == []) |> stream(:saved, list, reset: true)
  end

  defp search(socket, term) do
    rows = Experiment.recent(socket.assigns.current_scope, term)

    kept = Enum.filter(socket.assigns.rows, &(&1.id in socket.assigns.selected))
    choices = Enum.uniq_by(kept ++ rows, & &1.id)
    assign(socket, rows: choices, matches: length(rows), query: to_form(%{"q" => term}))
  end

  @impl true
  def handle_params(params, _, socket) do
    view =
      case params["view"] do
        "batch" -> :batch
        "compare" -> :compare
        _ -> :saved
      end

    {:noreply, assign(socket, view: view)}
  end

  defp selection(socket, params) do
    ids = List.wrap(params["logs"])
    selected = socket.assigns.rows |> Enum.filter(&(&1.id in ids)) |> Enum.take(10)
    sessions = selected |> Enum.uniq_by(& &1.session) |> length()

    assign(socket,
      selected: Enum.map(selected, & &1.id),
      sessions: sessions,
      form: to_form(params, as: :batch)
    )
  end

  @impl true
  def handle_event(
        "replies",
        _,
        %{assigns: %{run: %{result: %{"comparisons" => _} = result}}} = socket
      ) do
    previews =
      unless socket.assigns.replies, do: Experiment.replies(socket.assigns.current_scope, result)

    {:noreply, assign(socket, replies: previews)}
  end

  def handle_event("pick", %{"batch" => params}, socket),
    do: {:noreply, selection(socket, params)}

  def handle_event("clear", _, socket) do
    params = Map.put(socket.assigns.form.params, "logs", [])
    {:noreply, socket |> selection(params) |> search(socket.assigns.query.params["q"])}
  end

  def handle_event("search", %{"q" => term}, socket) when is_binary(term),
    do: {:noreply, search(socket, String.slice(term, 0, 160))}

  def handle_event("batch", %{"batch" => params}, %{assigns: %{running: false}} = socket)
      when is_map(params) do
    %{current_scope: scope, rows: rows, ids: ids} = socket.assigns

    target = %{
      name: params["name"],
      mode: params["mode"],
      provider_key_id: params["key"],
      model: params["model"],
      system_prompt: if(params["prompt"] != "", do: params["prompt"])
    }

    {:noreply,
     socket
     |> selection(params)
     |> assign(running: true, batch: nil)
     |> start_async(:batch, fn -> Experiment.batch(scope, rows, params["logs"], target, ids) end)}
  end

  def handle_event("batch", _, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:batch, {:ok, {:ok, batch}}, socket),
    do: {:noreply, socket |> assign(running: false, batch: batch) |> refresh()}

  def handle_async(:batch, {:ok, {:error, reason}}, socket),
    do: {:noreply, socket |> assign(running: false) |> put_flash(:error, reason)}

  def handle_async(:batch, {:exit, _}, socket),
    do:
      {:noreply,
       socket
       |> assign(running: false)
       |> refresh()
       |> put_flash(:error, "Batch stopped. Check logs before retrying.")}

  defp cost(nil), do: "—"
  defp cost(value), do: format_usd(Decimal.new(to_string(value)))

  defp paired?(c) do
    c["original_status"] in ["success", "fallback"] and
      c["replay_status"] in ["success", "fallback"] and is_nil(c["error"]) and
      is_integer(c["original_latency_ms"]) and is_integer(c["replay_latency_ms"])
  end

  defp change(nil), do: "No comparison"
  defp change(n) when n == 0, do: "Unchanged"
  defp change(n) when n > 0, do: "#{format_ms(n)} slower"
  defp change(n), do: "#{format_ms(-n)} faster"

  defp highlight(%{result: %{"comparisons" => rows}}) do
    timed = Enum.filter(rows, &paired?/1)
    n = length(timed)
    average = fn field -> if n > 0, do: round(Enum.sum_by(timed, & &1[field]) / n) end
    a = average.("original_latency_ms")
    b = average.("replay_latency_ms")
    delta = if a, do: b - a

    %{
      label: "Mean request latency",
      summary: change(delta),
      delta: delta,
      a: a,
      b: b,
      note:
        "#{n} of #{length(rows)} paired timings available. Failed or skipped requests are excluded."
    }
  end

  defp highlight(%{result: result}) do
    first = get_in(result, ["comparison", "first_playback_ms"]) || %{}
    lost = result["lost_playback"]

    %{
      label: "First playback",
      summary: if(lost, do: "No playback reported", else: change(first["delta"])),
      delta: first["delta"],
      a: first["observed"],
      b: first["alternative"],
      note:
        if(lost,
          do: "The recording includes a playback start. The simulation has none.",
          else: "Playback times come from the recorded and simulated events."
        )
    }
  end

  defp tint(d) when is_number(d) and d < 0, do: "text-success"
  defp tint(d) when is_number(d) and d > 0, do: "text-warning"
  defp tint(_), do: "text-base-content/70"

  defp metric(_, nil), do: "—"
  defp metric("cost_usd", v), do: cost(v)
  defp metric(k, v) when k in ["first_playback_ms", "longest_silence_ms"], do: "#{v} ms"
  defp metric(_, v), do: to_string(v)
  defp difference(_, nil), do: "—"
  defp difference("cost_usd", v) when v < 0, do: "−" <> cost(-v)
  defp difference(k, v) when v > 0, do: "+" <> metric(k, v)
  defp difference(k, v), do: metric(k, v)
  defp mode("counterfactual"), do: "Simulated listener"
  defp mode("deterministic"), do: "Fixed inputs"
  defp mode("independent"), do: "Independent"
  defp mode("stateful"), do: "Stateful"
  defp mode(other), do: other

  @metrics [
    {"first_playback_ms", "First playback"},
    {"longest_silence_ms", "Longest silence"},
    {"repeated_requests", "Repeated requests"},
    {"interruptions", "Interruptions"},
    {"writer_cancellations", "Writer cancellations"},
    {"discarded", "Discarded segments"},
    {"discarded_words", "Discarded words"},
    {"cost_usd", "Cost"}
  ]

  defp results(assigns) do
    assigns = assign(assigns, metrics: @metrics)

    ~H"""
    <section id="experiment-highlight" class="ex-surface ex-highlight">
      <div>
        <p class="ex-kicker">{@highlight.label}</p>
        <h2 class="mt-1 text-2xl font-semibold tracking-tight tabular-nums">{@highlight.summary}</h2>
        <p class="ex-note mt-1">{@highlight.note}</p>
      </div>
      <div class="space-y-3">
        <div
          :for={
            {side, ms} <- [
              {"Recorded", @highlight.a},
              {if(@run.result["comparison"], do: "Simulated", else: "Replay"), @highlight.b}
            ]
          }
          class="ex-meter"
        >
          <span>{side}</span>
          <div>
            <div
              :if={ms}
              style={"width: #{100 * ms/max(max(@highlight.a || 0,@highlight.b || 0),1)}%"}
            >
            </div>
          </div>
          <strong>{if ms, do: format_ms(ms), else: "—"}</strong>
        </div>
      </div>
    </section>
    <section
      :if={@run.result["comparison"]}
      id="application-results"
      class="ex-surface overflow-x-auto"
    >
      <table class="table tabular-nums text-right">
        <thead>
          <tr>
            <th class="text-left">Metric</th>
            <th>Recorded</th>
            <th>Simulation</th>
            <th>Change</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{key, title} <- @metrics} :if={row = @run.result["comparison"][key]}>
            <th class="text-left font-medium">{title}</th>
            <td>{metric(key, row["observed"])}</td>
            <td>{metric(key, row["alternative"])}</td>
            <td class="font-semibold">{difference(key, row["delta"])}</td>
          </tr>
        </tbody>
      </table>
      <p class="ex-note p-4">External simulation · A dash means the measurement is unavailable.</p>
    </section>
    <section
      :if={@run.result["comparisons"]}
      id="saved-results"
      class="ex-surface divide-y divide-base-300"
    >
      <div class="flex items-center justify-between px-5 py-3 gap-3">
        <h3 class="font-semibold">Request comparison</h3>
        <button
          id="experiment-replies"
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="replies"
          aria-pressed={to_string(!is_nil(@replies))}
        >
          <.icon name={if @replies, do: "hero-eye-slash", else: "hero-eye"} class="size-4" />
          {if @replies, do: "Hide replies", else: "Preview replies"}
        </button>
      </div>
      <div class="ex-pair ex-kicker">
        <span>Recorded</span><span>Replay</span><span>Latency</span>
      </div>
      <div :for={c <- @run.result["comparisons"]} class="ex-pair">
        <div :for={side <- ["original", "replay"]} class="min-w-0 break-words">
          <.link
            :if={c[side <> "_id"]}
            navigate={~p"/logs/#{c[side <> "_id"]}"}
            class="font-medium text-primary hover:underline"
          >
            {c[side <> "_model"] || "Open log"} <.icon name="hero-arrow-up-right" class="size-3" />
          </.link>
          <p class="ex-note mt-1">
            {c[side <> "_status"]} · {format_ms(c[side <> "_latency_ms"])} · {cost(
              c[side <> "_cost_usd"]
            )}
          </p>
          <p :if={@replies && c[side <> "_id"]} class="mt-3 whitespace-pre-wrap leading-relaxed">
            {@replies[c[side <> "_id"]] || "Preview unavailable"}
          </p>
          <p :if={side == "replay" && c["error"]} class="text-xs text-error">{c["error"]}</p>
        </div>
        <% delta = if paired?(c), do: c["replay_latency_ms"] - c["original_latency_ms"] %>
        <span class={["text-right font-semibold", tint(delta)]}>{change(delta)}</span>
      </div>
    </section>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="ex-workspace space-y-5">
        <.link
          :if={@run}
          navigate={~p"/experiments"}
          class="inline-flex items-center gap-1.5 text-sm text-base-content/65 hover:text-primary"
        >
          <.icon name="hero-arrow-left" class="size-4" />{if @run,
            do: "Experiments",
            else: "Conversations"}
        </.link>
        <header class="flex flex-wrap items-center justify-between gap-4">
          <div class="min-w-0">
            <h1 class="text-3xl font-semibold tracking-tight break-words">
              {if @run, do: @run.name, else: "Experiments"}
            </h1>
            <p :if={@run} class="ex-note mt-2">
              {mode(@run.mode)} · {@run.model} ·
              <.local_time id="experiment-date" datetime={@run.inserted_at} format="datetime" />
            </p>
          </div>
          <.link
            :if={!@run}
            id="open-pipelines"
            class="btn btn-sm btn-ghost"
            navigate={~p"/experiments/pipelines"}
          >
            <.icon name="hero-adjustments-horizontal" class="size-4" /> Custom pipelines
          </.link>
          <.link
            :if={@run}
            class="btn btn-sm btn-outline"
            navigate={~p"/sessions/#{@run.session_id}/timeline"}
          >
            <.icon name="hero-clock" class="size-4" />Original timeline
          </.link>
        </header>
        <%= if @run do %>
          <.results replies={@replies} run={@run} highlight={@highlight} />
        <% else %>
          <div class="grid gap-4 md:grid-cols-2">
            <.link
              id="compare-experiences"
              navigate={~p"/experiments/pipelines/from-traffic"}
              class="xp-entry pipe-hero"
            >
              <.icon name="hero-speaker-wave" class="size-6 text-primary" />
              <h2>Compare experiences <.icon name="hero-arrow-right" class="size-4" /></h2>
              <p>
                Try a change on recent conversations. Hear the wait for the first word, listen blind and review the winning route.
              </p>
            </.link>
            <.link id="compare-models" navigate={~p"/evals"} class="xp-entry ex-surface">
              <.icon name="hero-beaker" class="size-6 text-primary" />
              <h2>Compare models <.icon name="hero-arrow-right" class="size-4" /></h2>
              <p>
                Score individual answers against a rubric. Compare quality, cost and latency across models.
              </p>
            </.link>
          </div>
          <section :if={@has_comparisons} class="ex-surface p-5">
            <div class="pipe-title mb-3">
              <h2 class="font-semibold">Recent comparisons</h2>
              <.link class="text-primary text-sm" navigate={~p"/experiments/pipelines"}>
                All pipelines
              </.link>
            </div>
            <div id="recent-comparisons" phx-update="stream" class="divide-y divide-base-300">
              <.link
                :for={{dom_id, c} <- @streams.comparisons}
                id={dom_id}
                navigate={~p"/experiments/pipelines/#{c.id}"}
                class="pipe-title py-3 text-sm hover:text-primary"
              >
                <span>{c.name}</span><span class="ex-note"><span class="capitalize">{c.status}</span> · <.local_time
                  id={"#{dom_id}-time"}
                  datetime={c.inserted_at}
                  format="datetime"
                /></span>
              </.link>
            </div>
          </section>
          <h2 class="font-semibold text-lg">Conversation replays</h2>
          <nav class="ex-tabs" aria-label="Experiment views">
            <.link
              :for={
                {key, title} <- [saved: "Saved", batch: "Batch replay", compare: "Compare timelines"]
              }
              patch={~p"/experiments?view=#{key}"}
              aria-current={if key == @view, do: "page"}
              id={"open-#{key}"}
            >
              {title}<span :if={key == :batch && @running} class="loading loading-spinner loading-xs"></span>
            </.link>
          </nav>
          <section hidden={@view != :saved} class="ex-surface">
            <div :if={@empty} class="py-10 px-5 text-center">
              <.icon name="hero-beaker" class="size-8 text-primary" />
              <h2 class="mt-3 font-semibold">Try a different model on the same conversation</h2>
              <p class="ex-note mx-auto mt-1 max-w-md">
                Fork a conversation or run a batch to save your first result. Preview a simulated timeline before making any paid calls.
              </p>
              <div class="mt-5 flex flex-wrap gap-3 justify-center">
                <.link navigate={~p"/conversations"} class="btn btn-primary btn-sm">
                  Choose conversation
                </.link>
                <.link patch={~p"/experiments?view=compare"} class="btn btn-sm btn-outline">
                  Preview example
                </.link>
              </div>
            </div>
            <div :if={!@empty} class="ex-row ex-kicker">
              <span>Recent experiments</span><span>Change</span><span>Saved</span>
            </div>
            <div id="saved" phx-update="stream">
              <.link
                :for={{id, row} <- @streams.saved}
                id={id}
                navigate={~p"/experiments/#{row.id}"}
                class="ex-row"
              >
                <div class="min-w-0">
                  <p class="truncate font-semibold">{row.name}</p>
                  <p class="ex-note truncate">
                    {row.session_id} · {mode(row.mode)}{if row.model != row.name,
                      do: " · " <> row.model}
                  </p>
                </div>
                <div>
                  <p class={["font-semibold", tint(row.highlight.delta)]}>{row.highlight.summary}</p>
                  <p class="ex-note">{row.highlight.label}</p>
                </div>
                <.local_time
                  id={"at-"<>id}
                  datetime={row.inserted_at}
                  format="datetime"
                  class="ex-note"
                />
                <.icon name="hero-chevron-right" class="size-4 text-base-content/45" />
              </.link>
            </div>
          </section>
          <div id="compare-panel" hidden={@view != :compare}>
            <DodoRouterWeb.ExperimentCompare.viewer policies />
          </div>
          <section id="batch-panel" hidden={@view != :batch} class="ex-surface p-5">
            <div
              :if={@batch}
              id="batch-summary"
              role="status"
              class="mb-5 space-y-2 rounded-xl bg-base-200 p-4 text-sm"
            >
              <h3 class="font-semibold">
                {@batch.faster} faster · {@batch.slower} slower across {@batch.measured} successful timed pairs
              </h3>
              <div :for={{session, result} <- @batch.runs}>
                <%= case result do %>
                  <% {:ok,r} -> %>
                    <.link
                      navigate={~p"/experiments/#{r.experiment_id}"}
                      class="text-primary hover:underline"
                    >
                      {session} · See results →
                    </.link>
                  <% {:error,reason} -> %>
                    {session} · {reason}
                <% end %>
              </div>
            </div>
            <h2 class="font-semibold">Choose up to 10 text requests</h2>
            <p class="ex-note mt-1">
              Each conversation runs separately and saves its own result. Selections carry over when you search.
            </p>
            <.form id="batch-search" for={@query} phx-change="search" phx-submit="search" class="mt-3">
              <.input
                field={@query[:q]}
                type="search"
                aria-label="Search requests"
                phx-debounce="250"
                placeholder="Find a conversation, ID or router"
                disabled={@running}
              />
            </.form>
            <.form id="batch-form" for={@form} phx-submit="batch" phx-change="pick">
              <div class="flex justify-between items-center mb-2">
                <span class="ex-note">
                  {if @matches == 100,
                    do: "Latest 100 matches",
                    else: ngettext("%{count} match", "%{count} matches", @matches)}
                </span>
                <button
                  :if={@selected != []}
                  type="button"
                  class="text-xs text-primary hover:underline cursor-pointer"
                  disabled={@running}
                  id="batch-clear"
                  phx-click="clear"
                >
                  Clear selection
                </button>
              </div>
              <fieldset disabled={@running} class="ex-choices">
                <label :for={row <- @rows}>
                  <input
                    type="checkbox"
                    class="checkbox checkbox-primary checkbox-sm"
                    name="batch[logs][]"
                    id={"choose-#{row.id}"}
                    value={row.id}
                    checked={row.id in @selected}
                    disabled={length(@selected) >= 10 && row.id not in @selected}
                  />
                  <span class="min-w-0">
                    <span class="block truncate font-medium">{row.name || row.session}</span>
                    <span class="ex-note block truncate">
                      {row.router} · {row.model} · {String.slice(row.id, 0, 8)}
                    </span>
                  </span>
                  <.local_time id={"at-"<>row.id} datetime={row.at} format="datetime" class="ex-note" />
                </label>
                <p :if={@rows == []} class="p-6 text-center ex-note">
                  No matching text requests. Try another name or router.
                </p>
              </fieldset>
              <fieldset class="mt-5 grid gap-x-5 sm:grid-cols-2" disabled={@running}>
                <.input
                  field={@form[:key]}
                  label="Provider"
                  type="select"
                  prompt="Choose provider"
                  options={@keys}
                  required
                />
                <.input field={@form[:model]} label="Model ID" required />
                <.input
                  field={@form[:name]}
                  label="Experiment name"
                  maxlength="120"
                  placeholder="Use model name"
                />
                <.input
                  field={@form[:mode]}
                  type="select"
                  label="History"
                  options={[
                    {"Independent · 20-second window", "independent"},
                    {"Stateful · consecutive turns", "stateful"}
                  ]}
                />
                <p class="ex-note sm:col-span-2">
                  {if @form[:mode].value == "stateful",
                    do:
                      "Each new answer feeds the next turn. Select consecutive turns from a plain text conversation.",
                    else:
                      "Each request keeps its recorded history. Start times within a conversation must be at most 20 seconds apart."}
                </p>
                <details class="mt-3 text-sm sm:col-span-2">
                  <summary class="cursor-pointer text-primary">Replace system prompt</summary>
                  <.input
                    field={@form[:prompt]}
                    type="textarea"
                    label="Optional prompt for all selected requests"
                  />
                </details>
              </fieldset>
              <div class="mt-5 border-t border-base-300 pt-4 flex flex-wrap gap-3 items-center justify-between">
                <div id="batch-scope" role="status">
                  <strong class="text-sm">
                    {pluralize(length(@selected), "request")} · {pluralize(@sessions, "conversation")}
                  </strong>
                  <p class="ex-note">
                    Each call may incur charges. Stay here until the batch finishes.
                  </p>
                </div>
                <button
                  class="btn btn-primary btn-sm"
                  disabled={@running || @selected == [] || length(@selected) > 10 || @keys == []}
                  data-confirm={"Send #{pluralize(length(@selected),"request")} across #{pluralize(@sessions,"conversation")} to #{@form[:model].value || "the selected provider"}? Each call may incur charges."}
                >
                  {if @running, do: "Running…", else: "Run paid batch"}
                </button>
              </div>
              <p :if={@keys == []} class="ex-note">
                <.link navigate={~p"/providers"} class="text-primary hover:underline">
                  Connect a model provider
                </.link>
                to run paid experiments.
              </p>
            </.form>
          </section>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
