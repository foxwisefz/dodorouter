defmodule DodoRouterWeb.ExperimentLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Providers, Routers, Traces.Experiment}

  @impl true
  def mount(params, _, socket) do
    scope = socket.assigns.current_scope
    ids = Enum.map(Routers.list_routers(scope.user), & &1.id)
    socket = assign(socket, page_title: "Experiments", ids: ids, run: nil)

    if params["id"] do
      case Experiment.get(scope, ids, params["id"]) do
        {:ok, run} ->
          {:ok, assign(socket, run: run)}

        {:error, message} ->
          {:ok, socket |> put_flash(:error, message) |> redirect(to: ~p"/experiments")}
      end
    else
      keys =
        Enum.map(
          Providers.list_model_keys(scope.user),
          &{"#{&1.label} · #{&1.provider_slug}", &1.id}
        )

      {:ok,
       socket
       |> assign(
         keys: keys,
         batch: nil,
         running: false,
         form: to_form(%{"logs" => []}, as: :batch)
       )
       |> search("")
       |> refresh()}
    end
  end

  defp refresh(socket) do
    list = Experiment.list(socket.assigns.current_scope, socket.assigns.ids, 25, 0)
    socket |> assign(empty: list == []) |> stream(:saved, list, reset: true)
  end

  defp search(socket, term) do
    rows = Experiment.recent(socket.assigns.current_scope, term)

    choices =
      Enum.map(rows, fn r ->
        {"#{r.name || r.session} · #{r.router} · #{r.model} · #{Calendar.strftime(r.at, "%b %d %H:%M:%S")} UTC",
         r.id}
      end)

    assign(socket,
      choices: choices,
      rows: Enum.map(rows, &Map.take(&1, [:session, :id])),
      query: to_form(%{"q" => term})
    )
  end

  @impl true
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
     |> assign(running: true, batch: nil, form: to_form(params, as: :batch))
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

  defp cost(nil), do: "unknown cost"
  defp cost(value), do: format_usd(Decimal.new(to_string(value)))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="min-w-0 space-y-6">
        <.link
          navigate={if @run, do: ~p"/experiments", else: ~p"/conversations"}
          class="text-sm text-primary"
        >
          ← {if @run, do: "Experiments", else: "Conversations"}
        </.link>
        <h1 class="text-3xl font-semibold tracking-tight break-words">
          {if @run, do: @run.name, else: "Experiments"}
        </h1>
        <%= if @run do %>
          <div class="flex flex-wrap items-center gap-3 text-sm text-base-content/70">
            <span class="badge badge-outline">{@run.mode}</span>
            <span>{@run.model}</span>
            <.local_time id="experiment-date" datetime={@run.inserted_at} format="datetime" />
            <.link class="link link-primary" navigate={~p"/sessions/#{@run.session_id}/timeline"}>
              View original timeline
            </.link>
          </div>
          <section :if={@run.result["comparison"]} id="application-results" class="space-y-3">
            <p class="text-sm text-base-content/70">
              External simulation · Values come from the submitted event timeline. A dash indicates an unknown measurement.
            </p>
            <p :if={@run.result["lost_playback"]} class="alert alert-warning">
              The candidate reported no playback start.
            </p>
            <table class="table bg-base-100 tabular-nums">
              <thead>
                <tr>
                  <th>Metric</th>
                  <th>Recorded</th>
                  <th>Simulation</th>
                  <th>Change</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{key, row} <- @run.result["comparison"]}>
                  <th>{String.replace(key, "_", " ")}</th>
                  <td :for={field <- ~w(observed alternative delta)}>{row[field] || "—"}</td>
                </tr>
              </tbody>
            </table>
          </section>
          <section
            :if={@run.result["comparisons"]}
            id="saved-results"
            class="rounded-xl border border-base-300 bg-base-100"
          >
            <div class="grid grid-cols-2 p-4 text-xs font-semibold tracking-wide text-base-content/65">
              <span>RECORDED</span><span>RECOMPUTED</span>
            </div>
            <div
              :for={c <- @run.result["comparisons"]}
              class="grid grid-cols-2 gap-3 border-t border-base-200 p-4 text-sm"
            >
              <div :for={side <- ["original", "replay"]} class="min-w-0 break-words">
                <.link
                  :if={c[side <> "_id"]}
                  navigate={~p"/logs/#{c[side <> "_id"]}"}
                  class="font-medium text-primary hover:underline"
                >
                  {c[side <> "_model"] || "Open log"} ↗
                </.link>
                <p class="tabular-nums">
                  {c[side <> "_status"]} · {c[side <> "_latency_ms"] || "—"} ms · {cost(
                    c[side <> "_cost_usd"]
                  )}
                </p>
                <p :if={side == "replay" && c["error"]} class="text-error">{c["error"]}</p>
              </div>
            </div>
          </section>
        <% else %>
          <DodoRouterWeb.ExperimentCompare.viewer policies />
          <details class="rounded-xl bg-base-100 border border-base-300 p-5" id="batch-panel">
            <summary class="cursor-pointer font-semibold">Run a batch of text requests</summary>
            <p class="my-3 text-sm text-base-content/70">
              Choose up to 10 requests across conversations. Each conversation runs separately and is saved as one experiment. Stay here until all calls finish.
            </p>
            <.form id="batch-search" for={@query} phx-submit="search" class="flex items-end gap-2">
              <.input
                field={@query[:q]}
                label="Find recent requests"
                placeholder="Session, name or router"
              />
              <button class="btn btn-sm mb-2" disabled={@running}>Search</button>
            </.form>
            <.form id="batch-form" for={@form} phx-submit="batch">
              <.input
                type="select"
                multiple
                size="6"
                field={@form[:logs]}
                label="Latest 100 matches · hold ⌘ or Ctrl to select several"
                options={@choices}
                required
                class="w-full rounded-lg border border-base-300 bg-base-100 p-2 text-sm"
              />
              <div class="grid gap-3 sm:grid-cols-2">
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
                <.input
                  field={@form[:key]}
                  label="Provider"
                  type="select"
                  prompt="Choose provider"
                  options={@keys}
                  required
                />
                <.input field={@form[:model]} label="Model ID" required />
              </div>
              <.input
                field={@form[:prompt]}
                type="textarea"
                label="Replacement system prompt (optional)"
              />
              <button
                class="btn btn-primary btn-sm"
                disabled={@running}
                data-confirm="Send these requests to the chosen provider? Each call may incur charges."
              >
                {if @running, do: "Running…", else: "Run paid batch"}
              </button>
            </.form>
            <div :if={@batch} id="batch-summary" class="mt-4 space-y-2 text-sm">
              <h3 class="font-semibold">
                {@batch.faster} faster · {@batch.slower} slower across {@batch.measured} successful timed pairs
              </h3>
              <div :for={{session, result} <- @batch.runs}>
                <%= case result do %>
                  <% {:ok,r} -> %>
                    <.link navigate={~p"/experiments/#{r.experiment_id}"} class="link link-primary">
                      {session} · see results →
                    </.link>
                  <% {:error,reason} -> %>
                    {session} · {reason}
                <% end %>
              </div>
            </div>
          </details>
          <section>
            <h2 class="mb-3 text-lg font-semibold">Recent experiments</h2>
            <p :if={@empty} class="text-sm text-base-content/70">
              Fork a conversation or run a batch to save your first result.
            </p>
            <div id="saved" phx-update="stream" class="divide-y divide-base-300">
              <.link
                :for={{id, row} <- @streams.saved}
                id={id}
                navigate={~p"/experiments/#{row.id}"}
                class="flex flex-wrap items-center justify-between gap-3 py-3 text-sm hover:text-primary"
              >
                <div>
                  <strong>{row.name}</strong>
                  <p class="text-base-content/65">{row.session_id} · {row.mode} · {row.model}</p>
                </div>
                <.local_time id={"at-"<>id} datetime={row.inserted_at} format="datetime" />
              </.link>
            </div>
          </section>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
