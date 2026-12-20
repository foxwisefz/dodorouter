defmodule DodoRouterWeb.TrafficStudy do
  @moduledoc false
  use DodoRouterWeb, :html

  import Phoenix.LiveView,
    only: [stream_insert: 3, stream: 4, stream_configure: 3, put_flash: 3, redirect: 2]

  alias DodoRouter.{Models, Pipelines, Providers}
  alias DodoRouter.Pipelines.{Sources, Trials}
  alias DodoRouter.Routers.RoutingStep

  def start(socket, routers, params) do
    initialize(socket, routers, setup(socket.assigns, params))
  end

  def customize(socket, routers, seed, filters) do
    initialize(socket, routers, {:ok, seed, Map.take(filters, ~w(session_id router_id))})
  end

  defp initialize(socket, routers, setup) do
    a = socket.assigns
    keys = Providers.list_provider_keys(a.current_scope.user)
    writers = Enum.reject(keys, &(&1.provider_slug == "elevenlabs"))

    with {:ok, definition, filters} <- setup do
      cases = definition["cases"] || []
      candidates = definition["candidates"] || [%{}]

      values =
        %{"name" => "Model comparison", "concurrency" => 2, "seconds" => 30, "max_cost_usd" => 5}
        |> Map.merge(Map.take(definition, ~w(name objective max_cost_usd seconds concurrency)))
        |> Map.put(
          "candidate",
          Map.new(Enum.with_index(candidates, 1), fn {c, i} ->
            {to_string(i), Map.update(c, "reasoning_effort", "", &(&1 || "default"))}
          end)
        )
        |> Map.put("speech", Map.new(cases, &{&1["writer_log_id"], &1["speech_log_id"]}))

      socket
      |> assign(
        page_title: "New experiment",
        saved_voice_id: definition["voice_log_id"],
        saved_voice:
          if(definition["voice_log_id"],
            do: Sources.voice(a.current_scope, a.ids, definition["voice_log_id"])
          ),
        estimate: nil,
        routers: Enum.map(routers, &{&1.slug, &1.id}),
        labels: Map.new(keys, &{&1.id, &1.label}),
        writers: Enum.map(writers, &{"#{&1.label} · #{&1.provider_slug}", &1.id}),
        providers: Map.new(writers, &{&1.id, &1.provider_slug}),
        candidate_ids: Enum.map(1..length(candidates), &to_string/1),
        study: to_form(values, as: :study)
      )
      |> load_models(values)
      |> stream_configure(:sources, dom_id: &"source-#{&1["id"]}")
      |> discover(filters, Enum.map(cases, & &1["writer_log_id"]))
    else
      _ ->
        socket
        |> put_flash(:error, "Experiment unavailable.")
        |> redirect(to: ~p"/experiments/pipelines")
    end
  end

  defp setup(a, %{"experiment_id" => id}) do
    with {:ok, %{"study" => true, "definition" => d, "router_id" => router}} <-
           Pipelines.get(a.current_scope, a.ids, id, true) do
      {:ok, d, %{"router_id" => router}}
    end
  end

  defp setup(_, params), do: {:ok, %{}, Map.take(params, ~w(session_id router_id))}

  defp discover(socket, filters, selected) do
    a = socket.assigns
    filters = Map.reject(filters, fn {_, v} -> v in ["", nil] end)

    saved =
      if selected == [],
        do: {:ok, []},
        else:
          Sources.discover(
            a.current_scope,
            a.ids,
            %{"log_ids" => selected},
            a.study.params["speech"]
          )

    {rows, error} =
      with {:ok, original} <- saved,
           {:ok, recent} <- Sources.discover(a.current_scope, a.ids, filters) do
        warning =
          if length(original) != length(selected),
            do: "Some saved inputs are unavailable. Check the selection before continuing."

        remaining = Enum.reject(recent, &(&1["id"] in selected))
        {original ++ remaining, warning}
      else
        {:error, msg} -> {[], msg}
      end

    sources = Map.new(rows, &{&1["id"], &1})
    selected = Enum.filter(selected, &Map.has_key?(sources, &1))

    socket
    |> assign(
      filters: to_form(filters, as: :filters),
      sources: sources,
      selected: selected,
      error: error,
      estimate: nil
    )
    |> stream(:sources, rows, reset: true)
  end

  def change(socket, "filter", %{"filters" => params}) do
    socket |> discover(Map.take(params, ~w(router_id session_id)), [])
  end

  def change(socket, "select", %{"id" => id}) do
    a = socket.assigns
    source = a.sources[id]
    first = a.sources[List.first(a.selected)]
    socket = if source, do: stream_insert(socket, :sources, source), else: socket

    cond do
      !source ->
        socket

      id in a.selected ->
        assign(socket, selected: List.delete(a.selected, id), estimate: nil, error: nil)

      first && source["router_id"] != first["router_id"] ->
        assign(socket, error: "Select inputs from a single writer router.")

      length(a.selected) >= 20 ->
        assign(socket, error: "Choose up to 20 inputs.")

      true ->
        assign(socket, selected: a.selected ++ [id], estimate: nil, error: nil)
    end
  end

  def change(socket, "add", _) do
    ids = socket.assigns.candidate_ids

    if length(ids) < 5 do
      next = to_string(String.to_integer(List.last(ids)) + 1)
      assign(socket, candidate_ids: ids ++ [next], estimate: nil)
    else
      socket
    end
  end

  def change(socket, "remove", %{"id" => id}) do
    ids = socket.assigns.candidate_ids

    if length(ids) > 1,
      do: assign(socket, candidate_ids: List.delete(ids, id), estimate: nil),
      else: socket
  end

  def change(socket, "update", %{"study" => p}) do
    socket |> load_models(p) |> assign(study: to_form(p, as: :study), estimate: nil, error: nil)
  end

  def submit(socket, %{"study" => p} = payload) do
    a = socket.assigns

    cases =
      for id <- a.selected do
        case get_in(p, ["speech", id]) do
          v when v in [nil, ""] -> %{"writer_log_id" => id}
          speech -> %{"writer_log_id" => id, "speech_log_id" => speech}
        end
      end

    candidates =
      for i <- a.candidate_ids do
        c =
          Map.take(
            get_in(p, ["candidate", i]) || %{},
            ~w(model provider_key_id reasoning_effort system_prompt name)
          )

        c = Map.reject(c, fn {_, v} -> v in ["", nil] end)

        c =
          if c["reasoning_effort"] == "default", do: Map.put(c, "reasoning_effort", nil), else: c

        Map.put_new(c, "name", c["model"])
      end

    attrs = %{
      "name" => p["name"],
      "objective" => p["objective"],
      "cases" => cases,
      "candidates" => candidates,
      "concurrency" => number(p["concurrency"]),
      "max_cost_usd" => number(p["max_cost_usd"]),
      "seconds" => number(p["seconds"])
    }

    attrs = if a.saved_voice_id, do: Map.put(attrs, "voice_log_id", a.saved_voice_id), else: attrs
    action = if payload["action"] in ~w(save run), do: payload["action"], else: "estimate"
    Trials.submit(a.current_scope, a.ids, attrs, action)
  end

  defp number(value) do
    case Jason.decode(to_string(value)) do
      {:ok, n} when is_number(n) -> n
      _ -> nil
    end
  end

  defp speech_options(row, routers) do
    for speech <- row["speech"] do
      router =
        Enum.find_value(routers, fn {name, id} -> if id == speech["router_id"], do: name end)

      relation =
        if speech["relationship"] == "same_session", do: "Same session only", else: "Linked"

      {"#{relation} · #{router} · #{speech["model"]} · #{speech["voice"]} · #{String.slice(speech["id"], 0, 6)}",
       speech["id"]}
    end
  end

  def editor(assigns) do
    assigns =
      assign(
        assigns,
        :candidate_label,
        if(length(assigns.candidate_ids) == 1, do: "candidate", else: "candidates")
      )

    ~H"""
    <section class="ex-surface pipe-rail">
      <h2 class="pipe-step"><span class="pipe-letter">1</span>Choose real requests</h2>
      <p class="text-sm">
        Each request becomes a test case. Replay its prompt on the recorded model and every candidate, then rate the results blind.
      </p>
      <.form for={@filters} id="study-filters" phx-submit="study-filter" class="pipe-row my-4">
        <.input
          field={@filters[:router_id]}
          type="select"
          options={@routers}
          prompt="All routers"
          label="Writer router"
        />
        <.input field={@filters[:session_id]} label="Session ID" placeholder="Any session" />
        <button
          class="btn btn-sm mb-1"
          data-confirm={if @selected != [], do: "Replace selected inputs with a new search?"}
        >
          Find requests
        </button>
      </.form>
      <p :if={map_size(@sources) == 0} class="pipe-hero text-sm">
        No replayable text requests found. Try another session or router.
      </p>
      <div id="study-inputs" phx-update="stream" class="study-inputs">
        <div :for={{id, row} <- @streams.sources} id={id} class="study-input">
          <button
            type="button"
            phx-click="study-select"
            phx-value-id={row["id"]}
            class="text-left w-full"
            aria-pressed={to_string(row["id"] in @selected)}
          >
            <.icon
              name={
                if row["id"] in @selected, do: "hero-check-circle-solid", else: "hero-plus-circle"
              }
              class="size-5 text-primary mr-1"
            />
            <span class="font-medium text-sm">{row["preview"]}</span>
            <span class="block ex-note mt-1">
              {row["router"]} · {row["model"]} · {@labels[row["provider_key_id"]]} {row[
                "reasoning_effort"
              ]} <span :if={row["session_id"]}>· {row["session_id"]}</span>
              ·
              <.local_time
                id={"#{id}-at"}
                datetime={elem(DateTime.from_iso8601(row["inserted_at"]), 1)}
                format="datetime"
              />
              <span :if={row["speech"] != []} class="text-primary">
                · <.icon name="hero-speaker-wave" class="size-4" /> Speech available
              </span>
            </span>
          </button>
          <.link
            href={~p"/logs/#{row["id"]}"}
            target="_blank"
            class="btn btn-xs btn-ghost"
            aria-label="Inspect original request"
          >
            <.icon name="hero-arrow-up-right" class="size-4" />
          </.link>
        </div>
      </div>
    </section>
    <.form
      for={@study}
      id="study-form"
      phx-change="study-update"
      phx-submit="study-submit"
      class="pipe-layout"
    >
      <div class="ex-surface pipe-form">
        <section :if={@selected != []} class="space-y-3">
          <h2 class="font-semibold">Recorded baseline · {length(@selected)} selected</h2>
          <div :if={@saved_voice_id} id="saved-voice" class="text-sm">
            <%= if @saved_voice do %>
              Test voice · {@saved_voice["voice"]} · {@saved_voice["model"]} · {@saved_voice[
                "connection"
              ]} across all takes
            <% else %>
              Saved voice unavailable. Start a new comparison to choose another voice.
            <% end %>
          </div>
          <div :for={id <- @selected} class="study-case" id={"selected-#{id}"}>
            <% row = @sources[id] %>
            <div class="pipe-title">
              <span class="text-sm font-medium">
                {row["model"]} · {@labels[row["provider_key_id"]]} {row["reasoning_effort"]}
              </span>
              <button
                type="button"
                phx-click="study-select"
                phx-value-id={id}
                class="btn btn-ghost btn-xs"
              >
                Remove
              </button>
            </div>
            <p class="text-sm">{row["preview"]}</p>
            <.input
              :if={!@saved_voice_id && row["speech"] != []}
              type="select"
              name={"study[speech][#{id}]"}
              id={"speech-#{id}"}
              label="Use the same speech settings for every take"
              prompt="Text only"
              options={speech_options(row, @routers)}
              value={get_in(@study.params, ["speech", id])}
            />
          </div>
        </section>
        <section class="space-y-4">
          <h2 class="pipe-step"><span class="pipe-letter">2</span>Challenge the baseline</h2>
          <div
            :for={{i, index} <- Enum.with_index(@candidate_ids, 1)}
            id={"challenger-#{i}"}
            class="space-y-3"
          >
            <% candidate =
              to_form(get_in(@study.params, ["candidate", i]) || %{},
                as: "study[candidate][#{i}]",
                id: "candidate_#{i}"
              ) %>
            <div class="pipe-title">
              <h3 class="font-medium text-sm text-primary">Candidate {index}</h3>
              <button
                :if={length(@candidate_ids) > 1}
                class="btn btn-ghost btn-xs"
                type="button"
                phx-click="study-remove"
                phx-value-id={i}
              >
                Remove
              </button>
            </div>
            <div class="pipe-split">
              <.input
                field={candidate[:provider_key_id]}
                label="Connection"
                type="select"
                options={@writers}
                prompt="Choose connection"
                required
              />
              <.input
                field={candidate[:model]}
                label="Model ID"
                placeholder="Select or enter a model"
                list={"models-#{i}"}
                required
              />
              <datalist id={"models-#{i}"}>
                <option
                  :for={model <- @catalog[@providers[candidate[:provider_key_id].value]] || []}
                  value={model}
                />
              </datalist>
              <.input
                field={candidate[:reasoning_effort]}
                label="Reasoning"
                type="select"
                options={[{"Provider default", "default"} | RoutingStep.reasoning_efforts()]}
                prompt="Keep recorded setting"
              />
              <.input
                field={candidate[:name]}
                label="Label after reveal"
                placeholder="Use model ID"
              />
            </div>
            <details open={candidate[:system_prompt].value not in ["", nil]}>
              <summary class="cursor-pointer text-sm">Override system instructions</summary>
              <.input
                field={candidate[:system_prompt]}
                type="textarea"
                rows="3"
                label="Candidate instructions"
                placeholder="Leave blank to keep each recorded prompt"
              />
            </details>
          </div>
          <button
            :if={length(@candidate_ids) < 5}
            id="study-add"
            class="btn btn-sm btn-ghost text-primary"
            type="button"
            phx-click="study-add"
          >
            <.icon name="hero-plus" class="size-4" />Add candidate
          </button>
        </section>
        <section class="space-y-3">
          <h2 class="pipe-step"><span class="pipe-letter">3</span>Set the review criteria</h2>
          <.input field={@study[:name]} label="Experiment name" required />
          <.input
            field={@study[:objective]}
            label="What makes a winner?"
            placeholder="Keep the story engaging while cutting time to first audio."
          />
          <div class="pipe-row">
            <.input
              field={@study[:max_cost_usd]}
              type="number"
              label="Budget (USD)"
              step="any"
              min="0.01"
              required
            />
            <.input
              field={@study[:concurrency]}
              type="number"
              label="Concurrent runs"
              min="1"
              max="4"
              required
            />
            <.input
              field={@study[:seconds]}
              type="number"
              label="Clip length (s)"
              min="1"
              max="60"
              required
            />
          </div>
        </section>
      </div>
      <aside class="pipe-hero space-y-4 study-recap">
        <h2 class="font-semibold text-lg" id="study-count">
          {length(@selected) * (length(@candidate_ids) + 1)} runs
        </h2>
        <p class="text-sm">
          {length(@selected)} of 20 inputs · 1 baseline + {length(@candidate_ids)} {@candidate_label}
        </p>
        <p class="ex-note">
          Running sends selected prompts to the chosen providers. For spoken comparisons, select a speech request for every input. Leave all on text only to skip synthesis.
        </p>
        <p :if={@error} role="alert" id="pipeline-error" class="alert alert-error">{@error}</p>
        <div :if={@estimate} id="study-estimate" class="space-y-2 text-sm">
          <p>Estimated maximum <strong>${Float.round(@estimate.estimated_max_usd / 1, 4)}</strong></p>
          <p :if={@estimate.estimated_max_usd > @estimate.max_cost_usd} class="text-error">
            Over budget. Select fewer requests or adjust your limit.
          </p>
          <p :for={warning <- @estimate.warnings} class="ex-note">{warning}</p>
        </div>
        <div class="grid gap-2">
          <button
            type="submit"
            name="action"
            value="estimate"
            class="btn"
            disabled={@selected == []}
          >
            Estimate cost
          </button>
          <button
            type="submit"
            name="action"
            value="save"
            phx-disable-with="Saving…"
            class="btn"
            disabled={@selected == []}
          >
            Save draft
          </button>
          <button
            type="submit"
            name="action"
            value="run"
            phx-disable-with="Starting…"
            class="btn btn-primary"
            data-confirm="Run this comparison now? Provider charges may apply."
            disabled={@selected == []}
          >
            Run experiment
          </button>
        </div>
      </aside>
    </.form>
    """
  end

  def results(assigns) do
    assigns = assign(assigns, :application_id, get_in(assigns, [:app_params, "application_id"]))
    summary = assigns.exp["summary"] || []
    baseline = Enum.find(summary, &(&1["variant"] == 0)) || %{}
    sources = assigns.exp["sources"] || []

    speech =
      sources
      |> Enum.map(&get_in(&1, ["speech", "model"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    assigns =
      assign(assigns,
        rows: Enum.reject(summary, &(&1["variant"] == 0)),
        baseline: baseline,
        speech: speech,
        sources: sources
      )

    ~H"""
    <section id="study-results" class="pipe-hero">
      <header class="space-y-1">
        <p class="ex-kicker">Compared with the recorded writer</p>
        <h2 class="font-semibold text-lg">{@baseline["name"]}</h2>
        <p :for={line <- descriptions(@sources, nil)} class="text-sm">{line}</p>
        <p :if={@speech != []} class="text-sm">
          <.icon name="hero-speaker-wave" class="size-4" />
          {if Enum.any?(@sources, &(&1["relationship"] == "experiment_voice")),
            do: "Selected test voice across all pairs",
            else: "Same narration within each pair"} · {Enum.join(@speech, ", ")}
        </p>
      </header>
      <div id="experience-decision" class="divide-y divide-base-300">
        <article :for={row <- @rows} id={"decision-#{row["variant"]}"} class="space-y-4 py-5">
          <% candidate = candidate(@exp, row["variant"]) %>
          <% evidence = row["evidence"] %>
          <% action = evidence["recommendation"] %>
          <% {headline, advice} = decision(action) %>
          <DodoRouterWeb.ExperimentDecision.verdict
            label={Enum.join([row["name"] | descriptions(@sources, candidate)], " · ")}
            headline={headline}
            note={advice}
          />
          <div class="rounded-xl bg-base-100 p-4">
            <div class="flex items-baseline justify-between flex-wrap gap-2 text-sm">
              <strong>{row["paired"]} of {pluralize(evidence["expected"], "pair")} reviewed</strong>
              <span class="ex-note">
                {pluralize(evidence["matched"], "completed pair")} · {pluralize(
                  evidence["choices"],
                  "preference vote"
                )} · {pluralize(evidence["scores"], "score comparison")}
              </span>
            </div>
            <div class="mt-3 flex gap-px rounded-full overflow-hidden h-2 bg-base-200">
              <span
                :for={
                  {key, color} <- [
                    {"wins", "bg-primary"},
                    {"ties", "bg-base-content/25"},
                    {"losses", "bg-base-content/65"}
                  ]
                }
                :if={row[key] > 0}
                class={color}
                style={"width: #{100 * row[key] / evidence["expected"]}%"}
              />
            </div>
            <div class="mt-2 flex flex-wrap gap-x-5 text-sm tabular-nums">
              <span>
                <span class="inline-block size-2 rounded-full bg-primary"></span> {row["wins"]} challenger
              </span>
              <span>
                <span class="inline-block size-2 rounded-full bg-base-content/25"></span> {row["ties"]} tied
              </span>
              <span>
                <span class="inline-block size-2 rounded-full bg-base-content/65"></span> {row[
                  "losses"
                ]} recorded writer
              </span>
            </div>
          </div>

          <div class="grid gap-3 md:grid-cols-2">
            <.matched_measure
              title={
                if evidence["wait"]["metric"] == "first_audio_ms",
                  do: "First playable audio",
                  else: "Time to finish"
              }
              measure={evidence["wait"]}
            />
            <.matched_measure title="Estimated list cost per run" measure={evidence["cost"]} />
          </div>
          <p :if={@audio} class="ex-note">
            Average time to finish including queues · Recorded {value(
              "elapsed_ms",
              evidence["elapsed"]["baseline"]
            )} · Challenger {value("elapsed_ms", evidence["elapsed"]["challenger"])}. Streamed first audio excludes queue time.
          </p>
          <p :if={candidate["system_prompt"]} class="ex-note">
            Test the routing change separately from the prompt change.
          </p>
          <.link
            :if={action in ["consider", "tradeoff"] && row["run_id"] && !candidate["system_prompt"]}
            id={"study-review-#{row["variant"]}"}
            class="btn btn-sm btn-primary btn-soft"
            navigate={
              if @application_id,
                do:
                  ~p"/applications/#{@application_id}/changes/new?#{[experiment_id: @exp["id"], run_id: row["run_id"]]}",
                else:
                  ~p"/routers/#{@exp["router_id"]}?#{[experiment_id: @exp["id"], run_id: row["run_id"]]}" <>
                    "#routing-draft"
            }
          >
            Review routing change <.icon name="hero-arrow-right" class="size-4" />
          </.link>
        </article>
      </div>
      <p class="ex-note">
        A preference vote takes priority over paired human scores. Each average uses only cases measured on both sides. These examples describe this test alone. Reviewing a draft leaves production unchanged.
      </p>
    </section>
    """
  end

  def matched_measure(assigns) do
    ~H"""
    <div class="xp-timing">
      <div class="flex justify-between items-baseline flex-wrap gap-2">
        <h4 class="text-sm font-semibold">{@title}</h4>
        <strong class="text-sm tabular-nums">
          {delta(@measure["challenger"], @measure["baseline"])}
        </strong>
      </div>
      <p class="ex-note">{pluralize(@measure["pairs"], "measured pair")}</p>
      <p :if={@measure["pairs"] == 0} class="text-sm mt-2">No comparable measurements</p>
      <div
        :for={{key, label} <- [{"baseline", "Recorded"}, {"challenger", "Challenger"}]}
        :if={@measure["pairs"] > 0}
        class="xp-time"
      >
        <span>{label}</span>
        <div>
          <div style={"width: #{100 * @measure[key] / max(0.000000001,max(@measure["baseline"],@measure["challenger"]))}%"}>
          </div>
        </div>
        <strong>{value(@measure["metric"], @measure[key])}</strong>
      </div>
    </div>
    """
  end

  def decision("incomplete"),
    do:
      {"The comparison is incomplete",
       "Check missing or failed runs before drawing a conclusion."}

  def decision("review"),
    do:
      {"More pairs need a verdict",
       "Finish comparing the same examples before deciding. For a fresh blind review, use new cases."}

  def decision("tie"),
    do: {"No clear preference", "Try more examples where the differences matter to your users."}

  def decision("keep"),
    do:
      {"Keep the recorded writer for now",
       "It led on the reviewed examples. Try a different challenger on the same cases."}

  def decision("measure"),
    do:
      {"Check the missing measurements",
       "The challenger led on the reviewed examples. Confirm its wait and cost across all pairs before deciding."}

  def decision("tradeoff"),
    do:
      {"Weigh the trade-off",
       "The challenger led on the reviewed examples. Check whether the increase in wait or cost is worth it."}

  def decision("consider"),
    do:
      {"Consider the challenger",
       "It led on these examples without increasing average wait or list cost. Verify the result on fresh traffic before switching."}

  defp candidate(exp, v), do: Enum.at(exp["definition"]["candidates"] || [], v - 1, %{})

  defp descriptions(sources, nil) do
    for source <- sources, uniq: true do
      writer = source["writer"]
      "#{writer["model"]} · #{writer["reasoning_effort"] || "Provider default"}"
    end
  end

  defp descriptions(_, candidate) do
    effort = Map.get(candidate, "reasoning_effort", "Recorded reasoning") || "Provider default"

    [
      Enum.join(
        Enum.reject(
          [if(candidate["name"] != candidate["model"], do: candidate["model"]), effort],
          &is_nil/1
        ),
        " · "
      )
    ]
  end

  defp value(_, v) when not is_number(v), do: "—"
  defp value("cost_usd", v), do: "$" <> :erlang.float_to_binary(v / 1, decimals: 4)
  defp value(_, v) when v < 1000, do: "#{Float.round(v / 1, 1)} ms"
  defp value(_, v), do: :erlang.float_to_binary(v / 1000, decimals: 2) <> " s"

  defp delta(v, b) when is_number(v) and is_number(b) and b > 0 do
    diff = round((v - b) * 100 / b)

    cond do
      v == b -> "No change"
      diff == 0 -> if v > b, do: "Up <1%", else: "Down <1%"
      diff > 0 -> "+#{diff}%"
      true -> "#{diff}%"
    end
  end

  defp delta(_, _), do: nil

  defp load_models(socket, p) do
    a = socket.assigns

    models =
      Enum.reduce(a.candidate_ids, a[:catalog] || %{}, fn i, acc ->
        provider = a.providers[get_in(p, ["candidate", i, "provider_key_id"])]

        if provider,
          do: Map.put_new_lazy(acc, provider, fn -> Models.offerable_model_ids(provider, []) end),
          else: acc
      end)

    assign(socket, :catalog, models)
  end
end
