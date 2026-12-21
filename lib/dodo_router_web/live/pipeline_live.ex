defmodule DodoRouterWeb.PipelineLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.Pipelines

  alias DodoRouterWeb.{TrafficStudy, ExperiencePlan, ExperienceReview}

  @impl true
  def mount(params, _, socket) do
    scope = socket.assigns.current_scope

    case DodoRouter.Applications.resolve(scope, params) do
      :error ->
        {:ok,
         socket
         |> put_flash(:error, "Application unavailable.")
         |> redirect(to: ~p"/applications")}

      {:ok, app, routers} ->
        open(
          assign(socket, client_app: app, app_params: DodoRouter.Applications.params(app)),
          params,
          routers
        )
    end
  end

  defp open(socket, params, routers) do
    scope = socket.assigns.current_scope
    ids = Enum.map(routers, & &1.id)

    socket =
      assign(socket,
        page_title: "New experiment",
        source_routes: routers,
        ids: ids,
        reveal: false,
        error: nil,
        planner: nil,
        experiment: nil
      )

    cond do
      socket.assigns.live_action == :traffic and is_nil(params["experiment_id"]) and
          params["manual"] != "1" ->
        {:ok, ExperiencePlan.start(socket, routers, params)}

      socket.assigns.live_action == :traffic ->
        {:ok, TrafficStudy.start(socket, routers, params)}

      id = params["id"] ->
        {:ok, socket |> assign(:id, id) |> refresh()}

      true ->
        destination =
          cond do
            is_binary(params["copy"]) ->
              ~p"/experiments/pipelines/#{params["copy"]}?#{socket.assigns.app_params}"

            params["new"] == "1" ->
              ~p"/experiments/pipelines/from-traffic?#{socket.assigns.app_params}"

            true ->
              DodoRouterWeb.ApplicationPath.for_section(scope, params, :experiments)
          end

        {:ok, redirect(socket, to: destination)}
    end
  end

  defp refresh(socket) do
    a = socket.assigns
    if a[:timer], do: Process.cancel_timer(a.timer)

    case Pipelines.get(a.current_scope, a.ids, a.id, a.reveal) do
      {:ok, exp} ->
        timer =
          if exp["status"] == "running" and connected?(socket),
            do: Process.send_after(self(), :poll, 1500)

        title =
          if exp["study"] && !a.reveal && exp["status"] != "draft",
            do: "Experience comparison",
            else: exp["name"]

        assign(socket, experiment: exp, timer: timer, page_title: title)

      {:error, _} ->
        socket
        |> put_flash(:error, "Experiment unavailable.")
        |> redirect(to: ~p"/experiments/pipelines")
    end
  end

  @impl true
  def handle_info(:poll, socket), do: {:noreply, refresh(socket)}

  @impl true
  def handle_async(:journeys, result, socket),
    do: {:noreply, ExperiencePlan.loaded(socket, result)}

  @impl true
  def handle_event("plan-filter", %{"filter" => params}, socket) do
    filters =
      params |> Map.take(~w(router_id session_id)) |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    filters = Map.put(filters, "goal", socket.assigns.planner.goal)

    {:noreply,
     push_navigate(socket,
       to:
         ~p"/experiments/pipelines/from-traffic?#{Map.merge(filters, socket.assigns.app_params)}"
     )}
  end

  def handle_event("plan-customize", _, %{assigns: %{planner: plan} = a} = socket)
      when is_map(plan) do
    seed = ExperiencePlan.selection(plan)

    {:noreply,
     socket
     |> assign(planner: nil, error: nil)
     |> TrafficStudy.customize(a.source_routes, seed, plan.filters)}
  end

  def handle_event("plan-" <> action, payload, socket) do
    case ExperiencePlan.change(socket, action, payload) do
      {:launch, result} -> navigate(socket, result)
      updated -> {:noreply, updated}
    end
  end

  def handle_event(
        "prefer",
        %{"scenario" => n, "run" => run},
        %{assigns: %{reveal: false} = a} = socket
      ) do
    updated(socket, Pipelines.prefer(a.current_scope, a.ids, a.id, number(n), run))
  end

  def handle_event("study-submit", payload, socket) do
    socket = TrafficStudy.change(socket, "update", payload)

    case TrafficStudy.submit(socket, payload) do
      {:ok, %{estimated_max_usd: _} = estimate} -> {:noreply, assign(socket, estimate: estimate)}
      result -> navigate(socket, result)
    end
  end

  def handle_event("study-" <> action, payload, socket),
    do: {:noreply, TrafficStudy.change(socket, action, payload)}

  def handle_event("reveal", _, socket),
    do: {:noreply, socket |> assign(:reveal, true) |> refresh()}

  def handle_event("rerun", _, socket) do
    a = socket.assigns
    navigate(socket, Pipelines.rerun(a.current_scope, a.ids, a.id))
  end

  def handle_event("cancel", _, socket) do
    a = socket.assigns
    updated(socket, Pipelines.cancel(a.current_scope, a.ids, a.id))
  end

  def handle_event(
        "rate",
        %{"rating" => %{"run_id" => id, "score" => score, "note" => note}},
        socket
      ) do
    a = socket.assigns

    updated(
      socket,
      Pipelines.rate(a.current_scope, a.ids, a.id, id, number(score), note, "human")
    )
  end

  defp navigate(socket, {:ok, %{id: id}}),
    do:
      {:noreply,
       push_navigate(socket, to: ~p"/experiments/pipelines/#{id}?#{socket.assigns.app_params}")}

  defp navigate(socket, {:error, msg}), do: failure(socket, msg)
  defp updated(socket, {:ok, _}), do: {:noreply, socket |> assign(:error, nil) |> refresh()}
  defp updated(socket, {:error, msg}), do: failure(socket, msg)
  defp failure(socket, msg), do: {:noreply, assign(socket, :error, msg)}

  defp number(n) when is_binary(n) do
    case Integer.parse(n) do
      {value, ""} ->
        value

      _ ->
        case Float.parse(n) do
          {value, ""} -> value
          _ -> nil
        end
    end
  end

  defp number(_), do: nil

  defp money(value) when is_number(value),
    do: "$" <> :erlang.float_to_binary(value / 1, decimals: 4)

  defp money(_), do: "Unknown"

  defp time(value) when is_number(value),
    do: :erlang.float_to_binary(value / 1000, decimals: 2) <> " s"

  defp time(_), do: "—"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <main class="pipeline space-y-5">
        <%= if @experiment do %>
          <DodoRouterWeb.ExperimentDecision.header
            title={@page_title}
            method="Blind review"
            app_id={@app_params["application_id"]}
            decision_id={
              if @reveal && @experiment["status"] != "draft",
                do: if(@experiment["study"], do: "experience-decision", else: "pipeline-timing")
            }
            evidence_id={if @reveal && @experiment["runs"] != [], do: "experiment-evidence"}
          />
          <p :if={@error} role="alert" class="alert alert-error" id="pipeline-error">{@error}</p>
          <.review app_params={@app_params} exp={@experiment} reveal={@reveal} />
        <% else %>
          <.link
            navigate={
              if @client_app,
                do: ~p"/applications/#{@client_app.id}/experiments",
                else: ~p"/experiments"
            }
            class="inline-flex items-center gap-1 text-primary text-sm"
          >
            <.icon name="hero-arrow-left" class="size-4" /> {if @client_app,
              do: @client_app.name <> " / "}Experiments
          </.link>
          <header class="pipe-title">
            <h1 class="text-3xl font-semibold tracking-tight">New experiment</h1>
            <span class="ex-note flex items-center gap-1">
              <.icon name="hero-lock-closed" class="size-4" /> Production routing stays unchanged
            </span>
          </header>
          <DodoRouterWeb.ExperimentGoals.methods app_params={@app_params} />
          <%= if @planner do %>
            <ExperiencePlan.editor plan={@planner} error={@error} />
          <% else %>
            <div class="flex justify-between gap-3 flex-wrap items-center">
              <h2 class="font-semibold">Customize examples and candidates</h2>
              <.link
                navigate={
                  ~p"/experiments/pipelines/from-traffic?#{Map.merge(@app_params, Map.take(@filters.params, ~w(session_id router_id)))}"
                }
                class="text-sm text-primary"
                data-confirm="Discard edits and use suggested examples?"
              >
                Reset to suggestions
              </.link>
            </div>
            <TrafficStudy.editor
              streams={@streams}
              labels={@labels}
              saved_voice={@saved_voice}
              saved_voice_id={@saved_voice_id}
              writers={@writers}
              providers={@providers}
              catalog={@catalog}
              routers={@routers}
              filters={@filters}
              sources={@sources}
              selected={@selected}
              study={@study}
              candidate_ids={@candidate_ids}
              error={@error}
              estimate={@estimate}
            />
          <% end %>
        <% end %>
      </main>
    </Layouts.app>
    """
  end

  defp review(assigns) do
    exp = assigns.exp
    runs = exp["runs"] || []

    assigns =
      assign(assigns,
        blind:
          exp["study"] == true and !assigns.reveal and
            exp["status"] in ["completed", "failed", "cancelled"],
        study: exp["study"] == true,
        groups: runs |> Enum.group_by(& &1["scenario"]) |> Enum.sort(),
        runs: runs,
        completed: Enum.count(runs, &(&1["status"] == "completed")),
        draft: exp["status"] == "draft",
        working: exp["status"] == "running",
        audio: Enum.any?(runs, & &1["audio"])
      )

    ~H"""
    <section id="pipeline-comparison" phx-hook="PipelineAudio" class="space-y-5">
      <header class="pipe-title pipe-hero">
        <div>
          <h2 class="font-semibold">
            <%= cond do %>
              <% @draft -> %>
                Draft · No provider calls yet
              <% @reveal -> %>
                Results · {@completed} of {length(@runs)} completed
              <% true -> %>
                Blind comparison · {@completed} of {length(@runs)} completed
            <% end %>
          </h2>
          <p class="ex-note mt-1">
            <span class="capitalize">{@exp["status"]}</span>
            · {money(@exp["max_cost_usd"])} budget · {@exp["concurrency"]} concurrent
          </p>
        </div>
        <div class="flex flex-wrap gap-2">
          <button
            :if={@working}
            id="pipeline-cancel"
            class="btn btn-sm"
            phx-click="cancel"
            data-confirm="Cancel remaining work? Already submitted calls can still incur charges."
          >
            Stop experiment
          </button>
          <.link
            :if={@study && !@working}
            id="study-reuse"
            class="btn btn-sm"
            navigate={
              ~p"/experiments/pipelines/from-traffic?#{Map.put(@app_params, "experiment_id", @exp["id"])}"
            }
          >
            {if @draft, do: "Review and run draft", else: "Reuse setup"}
          </.link>
          <button
            :if={!@working and !@study}
            id="pipeline-rerun"
            class="btn btn-sm"
            phx-click="rerun"
            phx-disable-with="Starting…"
            data-confirm="Start a new run with this configuration? Provider charges may apply."
          >
            {if @draft, do: "Run draft", else: "Run again"}
          </button>
          <button
            :if={!@blind and !@reveal and !(@study and (@draft or @working))}
            id="pipeline-reveal"
            class="btn btn-sm btn-primary"
            phx-click="reveal"
          >
            <.icon name="hero-eye" class="size-4" />{if @draft,
              do: "Review setup",
              else: "Reveal results"}
          </button>
        </div>
      </header>
      <p :if={@study && !@blind && @exp["objective"] not in [nil, ""]} class="text-sm font-medium">
        Review goal · {@exp["objective"]}
      </p>
      <section :if={@study && @working} id="study-progress" class="ex-surface space-y-4">
        <h2 class="font-semibold text-lg">Preparing the blind review</h2>
        <p class="ex-note">
          {@completed} of {length(@runs)} samples complete. You can leave and return from Experiments. Provider calls continue in the background.
        </p>
        <progress
          aria-label="Samples finished"
          class="progress progress-primary"
          max={max(length(@runs), 1)}
          value={Enum.count(@runs, &(&1["status"] != "running"))}
        >
        </progress>
        <div :for={{scenario, runs} <- @groups} class="border-t border-base-300 pt-3">
          <h3 class="text-sm font-semibold mb-2">Scenario {scenario}</h3>
          <div class="grid sm:grid-cols-2 gap-2">
            <div :for={run <- runs} class="flex gap-3 items-center rounded-xl bg-base-200 p-3 text-sm">
              <strong>{run["label"]}</strong>
              <.icon
                :if={run["status"] == "running"}
                name="hero-arrow-path"
                class="size-4 motion-safe:animate-spin text-primary"
              />
              <span class="capitalize">{run["status"]}</span>
              <span class="ml-auto text-xs">
                {run["completed_stages"]} {if run["completed_stages"] == 1,
                  do: "stage",
                  else: "stages"} recorded
              </span>
            </div>
          </div>
        </div>
      </section>
      <ExperienceReview.review :if={@blind} exp={@exp} />
      <TrafficStudy.results
        :if={@study and @reveal and !@draft}
        app_params={@app_params}
        exp={@exp}
        audio={@audio}
      />
      <details
        :if={@exp["definition"] && !@study}
        id="experiment-definition"
        class="ex-surface pipe-rail"
      >
        <summary class="text-sm cursor-pointer font-medium">Experiment definition</summary>
        <pre class="p-3 rounded-lg bg-base-200 overflow-auto max-h-72 text-xs">{Jason.encode!(@exp["definition"],pretty: true)}</pre>
      </details>
      <.summary
        :if={@reveal and !@draft and !@study}
        runs={@runs}
        audio={@audio}
        cost={@exp["cost_usd"]}
      />
      <div
        :if={!@draft && !@blind && !(@study && @working)}
        id="experiment-evidence"
        class="pipe-title"
      >
        <p class="ex-note">
          {if @reveal,
            do: "Inspect each stage to see its output and timing.",
            else: "Rate the results before revealing models, costs and timings."}
        </p>
        <label :if={@audio} class="inline-flex gap-2 items-center text-sm">
          <input
            type="checkbox"
            data-sync
            checked
            class="toggle toggle-primary toggle-sm"
            id="pipeline-sync"
          />Keep position when switching
        </label>
      </div>
      <section
        :for={{scenario, runs} <- @groups}
        :if={!@draft && !@blind && !(@study && @working)}
        id={"scenario-#{scenario}"}
      >
        <div :if={@study} class="pipe-title mb-3">
          <h2 class="font-semibold">Scenario {scenario}</h2>
          <div :if={@reveal && @exp["sources"]} class="flex gap-3 text-sm text-primary">
            <% source = Enum.at(@exp["sources"], scenario - 1) %>
            <.link
              :if={source["writer_log_id"]}
              href={~p"/logs/#{source["writer_log_id"]}"}
              target="_blank"
              class="link link-hover"
            >
              Original prompt <.icon name="hero-arrow-up-right" class="size-4" />
            </.link>
            <.link
              :if={source["speech_log_id"]}
              href={~p"/logs/#{source["speech_log_id"]}"}
              target="_blank"
              class="link link-hover"
            >
              {if source["relationship"] == "experiment_voice",
                do: "Test voice",
                else: "Original speech"} <.icon name="hero-arrow-up-right" class="size-4" />
            </.link>
          </div>
        </div>
        <div class="pipe-candidates">
          <.take_card :for={run <- runs} run={run} experiment_id={@exp["id"]} reveal={@reveal} />
        </div>
      </section>
    </section>
    """
  end

  defp summary(assigns) do
    entries =
      for run <- assigns.runs do
        rating = human_rating(run)
        {run["name"], if(run["status"] == "completed" && rating, do: rating["score"])}
      end

    {label, headline, note} = DodoRouterWeb.ExperimentDecision.score_summary(entries, 5)
    assigns = assign(assigns, label: label, headline: headline, note: note)
    metric = if assigns.audio, do: "first_audio_ms", else: "elapsed_ms"

    longest =
      assigns.runs
      |> Enum.map(& &1[metric])
      |> Enum.filter(&is_number/1)
      |> Enum.max(fn -> 0 end)

    assigns =
      assign(assigns,
        metric: metric,
        longest: longest,
        streaming: Enum.any?(assigns.runs, &is_number(&1["speech_queue_ms"]))
      )

    ~H"""
    <section id="pipeline-timing" class="ex-surface pipe-rail">
      <header class="pipe-title mb-3">
        <DodoRouterWeb.ExperimentDecision.verdict
          label={"Your ratings · "<>@label}
          headline={@headline}
          note={@note}
        />
        <span :if={is_number(@cost)} class="ex-note">
          {money(@cost)} total · Shared stages count once
        </span>
      </header>
      <div :if={@streaming} class="pipe-legend">
        <span><i class="bg-primary"></i>First sentence</span>
        <span><i class="bg-info"></i>To first audio</span>
        <span>Queue waits shown separately</span>
      </div>
      <div class="overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th>Take</th>
              <th>{if @audio, do: "First playable audio", else: "Total time"}</th>
              <th :if={@streaming}>Queue waits</th>
              <th :if={@streaming}>Estimated gaps</th>
              <th class="text-right">List cost</th>
              <th class="text-right">Your rating</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={run <- @runs}>
              <th scope="row">
                <a href={"#candidate-#{run["id"]}"} class="link link-hover text-primary">
                  {run["label"]} · {run["name"]}
                </a>
              </th>
              <td>
                <div :if={@streaming} class="pipe-start">
                  <strong>{time(run[@metric])}</strong>
                  <span :if={is_number(run["first_sentence_ms"])} class="ex-note">
                    Sentence at {time(run["first_sentence_ms"])}
                  </span>
                  <div
                    :if={@longest > 0 and is_number(run[@metric])}
                    class="pipe-track"
                    aria-hidden="true"
                  >
                    <div class="bg-info" style={"width: #{100 * run[@metric] / @longest}%"}>
                      <div
                        :if={run[@metric] > 0 and is_number(run["first_sentence_ms"])}
                        class="bg-primary"
                        style={"width: #{min(100, 100 * run["first_sentence_ms"] / run[@metric])}%"}
                      >
                      </div>
                    </div>
                  </div>
                </div>
                <div :if={!@streaming} class="flex gap-2 items-center">
                  <span class="w-16 shrink-0">{time(run[@metric])}</span>
                  <progress
                    :if={@longest > 0 and is_number(run[@metric])}
                    class="progress progress-primary min-w-16 h-1.5"
                    aria-hidden="true"
                    value={run[@metric]}
                    max={@longest}
                  />
                </div>
              </td>
              <td :if={@streaming} class="whitespace-nowrap">
                <div>Writer · {time(run["writer_queue_ms"])}</div>
                <div>Speech · {time(run["speech_queue_ms"])}</div>
              </td>
              <td :if={@streaming} class="whitespace-nowrap">
                <div>{time(run["starvation_ms"])}</div>
                <span :if={is_number(run["duration_ms"])} class="ex-note">
                  {time(run["duration_ms"])} clip
                </span>
                <div :if={is_number(run["discarded_ms"])}>
                  {time(run["discarded_ms"])} buffered at {time(run["interrupt_after_ms"])}
                </div>
              </td>
              <td class="text-right">{money(run["cost_usd"])}</td>
              <td class="text-right">
                {if rating = human_rating(run), do: "#{rating["score"]}/5", else: "—"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@streaming} class="ex-note mt-3">
        First audio measures time from the final writer request to the first audio sample, excluding queue waits.
        Gaps estimate how long playback would stall if it started with the first audio sample and no buffer.
      </p>
    </section>
    """
  end

  defp human_rating(run), do: Enum.find(run["ratings"] || [], &(&1["source"] == "human"))

  defp take_card(assigns) do
    r = assigns.run
    ratings = r["ratings"] || []
    human = human_rating(r)

    assigns =
      assign(assigns,
        ratings: ratings,
        form:
          to_form(%{"run_id" => r["id"], "score" => human["score"], "note" => human["note"]},
            as: :rating,
            id: "rate-#{r["id"]}"
          ),
        human: human,
        done: r["status"] == "completed"
      )

    ~H"""
    <article id={"candidate-#{@run["id"]}"} class="pipe-take ex-surface space-y-4">
      <header class="pipe-title">
        <h3 class="flex items-center gap-3 font-semibold">
          <span class="pipe-letter">{@run["label"]}</span>
          {if @reveal, do: @run["name"], else: "Take #{@run["label"]}"}
        </h3>
        <span class="ex-note capitalize">
          <span :if={@run["status"] == "running"} class="loading loading-spinner loading-xs"></span>
          {@run["status"]}
        </span>
      </header>
      <audio
        :if={@run["audio"]}
        controls
        preload="metadata"
        id={"take-#{@run["id"]}"}
        aria-label={"Play take #{@run["label"]}"}
        src={~p"/experiments/pipelines/#{@experiment_id}/audio/#{@run["id"]}"}
      >
      </audio>
      <p :if={@reveal && @run["error"]} class="text-error text-sm">{@run["error"]}</p>
      <dl :if={@reveal} class="pipe-metrics">
        <div :if={@run["audio"]}>
          <dt>First playable audio</dt>
          <dd>{time(@run["first_audio_ms"])}</dd>
        </div>
        <div>
          <dt>
            {if is_number(@run["speech_queue_ms"]), do: "Total incl. queues", else: "Total time"}
          </dt>
          <dd>{time(@run["elapsed_ms"])}</dd>
        </div>
        <div>
          <dt>List cost</dt>
          <dd>{money(@run["cost_usd"])}</dd>
        </div>
      </dl>
      <details :if={@run["output"] not in [nil, ""]} open={!@run["audio"]}>
        <summary>Read output</summary>
        <p class="whitespace-pre-wrap text-sm leading-relaxed">{@run["output"]}</p>
      </details>
      <.form
        :if={@done}
        for={@form}
        id={"rating-#{@run["id"]}"}
        phx-submit="rate"
        class="space-y-3 border-t border-base-300 pt-3"
      >
        <input type="hidden" name="rating[run_id]" value={@run["id"]} />
        <fieldset>
          <legend class="text-xs mb-2">
            {if @human, do: "Saved rating", else: "Your rating"} · 1 poor to 5 excellent
          </legend>
          <div class="join w-full">
            <label :for={n <- 1..5} class="join-item btn flex-1 btn-sm">
              <input
                class="sr-only"
                type="radio"
                name="rating[score]"
                value={n}
                required
                checked={@form[:score].value == n}
              />{n}
            </label>
          </div>
        </fieldset>
        <.input
          field={@form[:note]}
          label="Listening notes"
          placeholder="What stood out?"
          maxlength="2000"
        />
        <button type="submit" class="btn btn-sm w-full" phx-disable-with="Saving…">
          {if @human, do: "Update rating", else: "Save rating"}
        </button>
      </.form>
      <details :if={@reveal && @run["stages"] not in [nil, []]}>
        <summary>Stage details</summary>
        <div :for={step <- @run["stages"]} class="border-l-2 border-primary/25 pl-3 my-3 space-y-1">
          <p class="text-sm font-semibold">{step["id"]} · {step["type"]}</p>
          <p class="ex-note">{time(step["elapsed_ms"])} · {money(step["cost_usd"])}</p>
          <p class="text-xs whitespace-pre-wrap max-h-44 overflow-auto">{step["output"]}</p>
          <p :for={{key, value} <- step["metrics"] || %{}} class="ex-note">
            {String.replace(key, "_", " ")} · {Jason.encode!(value)}
          </p>
        </div>
      </details>
      <div :if={@reveal} class="space-y-1">
        <p :for={rating <- @ratings} class="ex-note">
          <%= if rating["source"] == "preference" do %>
            Blind choice · {case rating["choice"] do
              "preferred" -> "Preferred"
              "tie" -> "No preference"
              _ -> "Another sample preferred"
            end}
          <% else %>
            <strong class="capitalize">{rating["source"]} · {rating["score"]}/5</strong> {rating[
              "note"
            ]}
          <% end %>
        </p>
      </div>
    </article>
    """
  end
end
