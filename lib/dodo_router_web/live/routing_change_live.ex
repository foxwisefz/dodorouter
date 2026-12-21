defmodule DodoRouterWeb.RoutingChangeLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Providers, Pipelines}
  alias DodoRouter.Routers.{Impact, Proposal, RoutingVersion}
  alias DodoRouterWeb.{RoutingDecision, ProductionImpact}

  @impl true
  def handle_params(params, _, socket) do
    scope = socket.assigns.current_scope

    socket =
      assign(socket, reviewing: false, proposal: nil, version: nil, problem: nil, params: params)

    case Applications.get(scope, params["id"]) do
      nil ->
        {:noreply, missing(socket)}

      app ->
        routes = Map.new(app.routers, &{&1.id, &1.name})
        keys = Map.new(Providers.list_model_keys(scope.user), &{&1.id, &1.label})

        socket =
          assign(socket, app: app, routes: routes, keys: keys, page_title: "Routing changes")

        {:noreply, load(socket, socket.assigns.live_action, params)}
    end
  end

  defp load(socket, :index, params) do
    page =
      case Integer.parse(to_string_page(params["page"])) do
        {n, ""} when n in 1..1_000_000 -> n
        _ -> 1
      end

    changes =
      RoutingVersion.list(socket.assigns.current_scope, Map.keys(socket.assigns.routes), page)

    socket
    |> assign(page: page, more: length(changes) > 20)
    |> stream(:changes, Enum.take(changes, 20), reset: true)
  end

  defp load(socket, :proposal, %{"experiment_id" => id, "run_id" => run})
       when is_binary(id) and is_binary(run) do
    %{current_scope: scope, routes: routes} = socket.assigns

    case Proposal.review(scope, Map.keys(routes), id, run) do
      {:ok, p} when is_map_key(routes, p.baseline.router_id) ->
        socket
        |> prepare(p.baseline, p.draft)
        |> assign(proposal: p, page_title: "Review routing change")

      {:error, message} when is_binary(message) ->
        assign(socket, problem: message)

      _ ->
        missing(socket)
    end
  end

  defp load(socket, :show, %{"change_id" => id}) do
    %{current_scope: scope, routes: routes, app: app} = socket.assigns

    with %{router_id: route} = v when is_map_key(routes, route) <- RoutingVersion.get(scope, id),
         {:ok, report} <- Impact.fetch(scope, id) do
      socket
      |> prepare(RoutingVersion.before_snapshot(v), RoutingVersion.after_snapshot(v))
      |> assign(version: v, report: report, origin: origin(scope, app.id, Map.keys(routes), v))
    else
      _ -> missing(socket)
    end
  end

  defp load(socket, _, _), do: missing(socket)
  defp to_string_page(p) when is_binary(p) and byte_size(p) <= 7, do: p
  defp to_string_page(_), do: "1"

  defp prepare(socket, before, updated) do
    route = before.router_id

    assign(socket,
      route: route,
      shared: affected(socket.assigns.current_scope, route),
      rows: RoutingDecision.rows(before, updated, socket.assigns.keys)
    )
  end

  defp affected(scope, id),
    do: Applications.memberships(scope, [id]) |> Map.get(id, []) |> Enum.sort_by(& &1.id)

  defp missing(socket),
    do:
      socket
      |> put_flash(:error, "Routing change unavailable.")
      |> push_navigate(to: ~p"/applications")

  defp origin(scope, app, ids, %{source: "experiment", source_id: id}) do
    if match?({:ok, _}, Pipelines.find(scope, ids, id)),
      do: {"Open experiment", ~p"/experiments/pipelines/#{id}?application_id=#{app}"}
  end

  defp origin(_, app, _, %{source: "automated", source_id: id}) when is_binary(id),
    do: {"Open evaluation", ~p"/evals/#{id}?application_id=#{app}"}

  defp origin(_, app, _, %{source: "rollback", source_id: id}) when is_binary(id),
    do: {"Original change", ~p"/applications/#{app}/changes/#{id}"}

  defp origin(_, _, _, _), do: nil

  @impl true
  def handle_event("refresh", _, socket), do: handle_params(socket.assigns.params, nil, socket)

  def handle_event(
        "review",
        _,
        %{assigns: %{live_action: :show, report: %{status: "live"}}} = socket
      ), do: {:noreply, assign(socket, reviewing: true)}

  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, reviewing: false)}

  def handle_event("apply", _, %{assigns: %{live_action: :proposal, proposal: %{} = p}} = socket) do
    publish(socket, fn scope, ids -> Proposal.publish(scope, ids, p) end)
  end

  def handle_event(
        "undo",
        _,
        %{assigns: %{live_action: :show, reviewing: true, version: v}} = socket
      ) do
    publish(socket, fn scope, _ ->
      RoutingVersion.publish_with_version(
        scope,
        RoutingVersion.after_snapshot(v),
        RoutingVersion.before_snapshot(v), source: "rollback", source_id: v.id)
    end)
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp publish(socket, fun) do
    %{current_scope: scope, app: app, route: route, shared: shared} = socket.assigns

    with %{routers: routers} <- Applications.get(scope, app.id),
         ids = Enum.map(routers, & &1.id),
         true <- route in ids and affected(scope, route) == shared,
         {:ok, change} <- fun.(scope, ids) do
      {:noreply,
       socket
       |> put_flash(:info, "Routing updated for new requests.")
       |> push_navigate(to: ~p"/applications/#{app.id}/changes/#{change.id}")}
    else
      {:error, :invalid_key} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A connection is unavailable. Check its health or choose a replacement in Routing."
         )}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not apply this change. Reload and review the latest routing, connections and evidence."
         )}
    end
  end

  defp source(%{after_steps: nil}), do: "Earlier snapshot"
  defp source(%{source: "experiment"}), do: "Experiment"
  defp source(%{source: "automated"}), do: "Evaluation"
  defp source(%{source: "rollback"}), do: "Rollback"
  defp source(_), do: "Manual edit"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <main class="mx-auto max-w-5xl space-y-6 py-5">
        <nav class="flex items-center gap-2 text-sm text-base-content/70">
          <.link navigate={~p"/applications/#{@app.id}/routing"} class="hover:text-primary">
            {@app.name} / Routing
          </.link>
          <.link
            :if={@live_action != :index}
            navigate={~p"/applications/#{@app.id}/changes"}
            class="hover:text-primary"
          >
            / Change history
          </.link>
        </nav>
        <%= cond do %>
          <% @problem -> %>
            <h1 class="text-3xl font-semibold">Proposal unavailable</h1>
            <p>{@problem}</p>
            <.link class="btn btn-primary" navigate={~p"/applications/#{@app.id}/experiments"}>
              Back to experiments
            </.link>
          <% @live_action == :index -> %>
            <h1 class="text-3xl font-semibold tracking-tight">Change history</h1>
            <div
              id="changes"
              phx-update="stream"
              class="divide-y divide-base-200 overflow-hidden rounded-2xl border border-base-300 bg-base-100"
            >
              <p id="changes-empty" class="hidden only:block p-6 text-base-content/65">
                No changes here yet. Applied routing drafts and evaluation decisions appear here.
              </p>
              <div :for={{dom, v} <- @streams.changes} id={dom}>
                <.link
                  navigate={~p"/applications/#{@app.id}/changes/#{v.id}"}
                  id={"change-#{v.id}"}
                  class="flex items-center gap-4 p-5 transition-colors hover:bg-primary/5"
                >
                  <.icon
                    name={
                      if v.source == "rollback",
                        do: "hero-arrow-uturn-left",
                        else: "hero-adjustments-horizontal"
                    }
                    class="size-5 text-primary"
                  />
                  <div class="min-w-0 flex-1">
                    <strong>{@routes[v.router_id]}</strong>
                    <span class="badge badge-sm badge-ghost ml-1">{source(v)}</span>
                    <p class="mt-1 break-words text-sm">
                      {RoutingDecision.summary(v, RoutingVersion.after_snapshot(v), @keys)}
                    </p>
                    <p class="mt-1 text-xs text-base-content/65">
                      <.local_time id={dom<>"-date"} datetime={v.inserted_at} format="datetime" />
                    </p>
                  </div>
                  <.icon name="hero-chevron-right" class="size-4" />
                </.link>
              </div>
            </div>
            <div class="flex justify-between">
              <.link
                :if={@page > 1}
                patch={~p"/applications/#{@app.id}/changes?page=#{@page - 1}"}
                class="btn btn-sm"
              >
                Newer changes
              </.link>
              <.link
                :if={@more}
                patch={~p"/applications/#{@app.id}/changes?page=#{@page + 1}"}
                class="btn btn-sm ml-auto"
              >
                Older changes
              </.link>
            </div>
          <% @proposal -> %>
            <h1 class="text-3xl font-semibold tracking-tight">Review changes to {@routes[@route]}</h1>
            <RoutingDecision.diff rows={@rows} left="Production" right="Proposed" />
            <RoutingDecision.evidence row={@proposal.evidence} />
            <div class="text-sm space-y-1">
              <p :for={w <- @proposal.warnings}>{w}</p>
            </div>
            <.notice shared={@shared} />
            <div class="flex flex-wrap justify-end gap-3">
              <.link
                navigate={~p"/experiments/pipelines/#{@proposal.id}?application_id=#{@app.id}"}
                class="btn btn-ghost"
              >
                Back to experiment
              </.link>
              <button
                id="publish-proposal"
                phx-click="apply"
                phx-disable-with="Applying…"
                data-confirm={"Apply this change to #{@routes[@route]} for all new requests?"}
                class="btn btn-primary"
              >
                Apply to production
              </button>
            </div>
          <% @version -> %>
            <header class="flex flex-wrap justify-between items-center gap-3">
              <div>
                <h1 class="text-3xl font-semibold tracking-tight">{@routes[@route]}</h1>
                <p class="mt-2 text-sm text-base-content/65">
                  {source(@version)} ·
                  <.local_time id="changed-at" datetime={@version.inserted_at} format="datetime" />
                </p>
              </div>
              <.link :if={@origin} navigate={elem(@origin, 1)} class="btn btn-sm btn-outline">
                {elem(@origin, 0)}
              </.link>
            </header>
            <p :if={!@version.after_steps}>
              Only the previous configuration was recorded. Review earlier snapshots in the route editor.
            </p>
            <RoutingDecision.diff
              :if={@version.after_steps && !@reviewing}
              rows={@rows}
              left="Before"
              right="Applied"
            />
            <section
              :if={@reviewing}
              id="rollback-review"
              class="space-y-4 rounded-2xl border border-warning p-5"
            >
              <h2 class="text-xl font-semibold">Restore the previous configuration?</h2>
              <RoutingDecision.diff
                rows={Enum.map(@rows, fn {label, a, b} -> {label, b, a} end)}
                left="Production"
                right="After rollback"
              />
              <p :if={@version.steps == []} class="text-error">
                This removes every step. New requests will have no model.
              </p>
              <.notice shared={@shared} />
              <div class="flex justify-end gap-2">
                <button class="btn btn-ghost" phx-click="cancel">Cancel</button>
                <button
                  class="btn btn-error"
                  id="confirm-rollback"
                  phx-click="undo"
                  phx-disable-with="Restoring…"
                >
                  Roll back production
                </button>
              </div>
            </section>
            <div :if={!@reviewing} class="flex justify-end gap-2">
              <button class="btn btn-sm btn-ghost" phx-click="refresh">
                <.icon name="hero-arrow-path" class="size-4" /> Refresh impact
              </button>
              <button
                :if={@report.status == "live"}
                class="btn btn-sm btn-outline"
                id="review-rollback"
                phx-click="review"
              >
                Review rollback
              </button>
            </div>
            <ProductionImpact.panel report={@report} app_id={@app.id} />
            <RoutingDecision.evidence row={@version.evidence} />
        <% end %>
      </main>
    </Layouts.app>
    """
  end

  defp notice(assigns) do
    ~H"""
    <div class="rounded-xl bg-base-200 p-4 text-sm">
      <strong :if={length(@shared) > 1} class="block mb-1">
        Shared route · {Enum.map_join(@shared, ", ", & &1.name)}
      </strong>
      This affects all new requests on this route. Existing connections continue. You can review impact and roll back from Change history.
    </div>
    """
  end
end
