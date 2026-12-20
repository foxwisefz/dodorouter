defmodule DodoRouterWeb.ApplicationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Pipelines, Routers, Traces.Conversations}

  @impl true
  def mount(params, _, socket) do
    scope = socket.assigns.current_scope
    app = if params["id"], do: Applications.get(scope, params["id"])

    if params["id"] && !app do
      {:ok,
       socket |> put_flash(:error, "Application unavailable.") |> redirect(to: ~p"/applications")}
    else
      apps = Applications.list(scope)
      ids = if app, do: Enum.map(app.routers, & &1.id), else: []

      socket =
        socket
        |> assign(
          app: app,
          page_title: if(app, do: app.name, else: "Applications"),
          ids: ids,
          app_count: length(apps),
          error: nil,
          selected: ids,
          form: to_form(%{"name" => app && app.name}, as: :application)
        )
        |> stream(:apps, apps)
        |> stream_configure(:conversations,
          dom_id: fn row ->
            "app-session-" <> Base.url_encode64(row.session_id, padding: false)
          end
        )

      socket =
        if socket.assigns.live_action in [:overview, :experiments] and ids != [] do
          assign_async(socket, :opportunity, fn ->
            with {:ok, paths} <- DodoRouter.Pipelines.Experiences.discover(scope, ids, %{}) do
              {:ok, %{opportunity: opportunity(List.first(paths))}}
            end
          end)
        else
          socket
        end

      {:ok, socket}
    end
  end

  defp opportunity(nil), do: nil

  defp opportunity(path) do
    alternative = Enum.find(path["suggestions"], &(&1["goal"] == "model"))

    %{
      model: path["model"],
      router: path["router"],
      id: path["id"],
      candidate: alternative && alternative["model"],
      speech: get_in(path, ["speech", "model"]),
      count: length(path["cases"])
    }
  end

  @impl true
  def handle_params(params, _, socket) do
    %{current_scope: scope, ids: ids, live_action: action} = socket.assigns

    socket =
      case action do
        :index ->
          socket

        a when a in [:edit, :new] ->
          options = Routers.list_routers(scope.user)

          socket
          |> assign(
            available: length(options),
            members: Applications.memberships(scope, Enum.map(options, & &1.id))
          )
          |> stream(:options, options, reset: true)

        :experiments ->
          studies = Pipelines.list(scope, ids)
          socket |> assign(study_count: length(studies)) |> stream(:studies, studies, reset: true)

        :conversations ->
          q =
            case params["q"] do
              value when is_binary(value) -> String.slice(value, 0, 150)
              _ -> ""
            end

          page =
            case Integer.parse(to_string_if_binary(params["page"])) do
              {n, ""} when n in 1..100_000 -> n
              _ -> 1
            end

          rows = Conversations.list(scope, ids, q, 21, (page - 1) * 20)

          socket
          |> assign(q: q, search: to_form(%{"q" => q}), page: page, more: length(rows) > 20)
          |> stream(:conversations, Enum.take(rows, 20), reset: true)

        a when a in [:overview, :routing, :costs] ->
          socket =
            if a == :routing,
              do: socket,
              else: assign(socket, usage: Applications.usage(scope, ids))

          socket =
            if a == :overview,
              do:
                stream(socket, :conversations, Conversations.list(scope, ids, "", 3, 0),
                  reset: true
                ),
              else: socket

          socket
          |> assign(
            members: Applications.memberships(scope, ids),
            spend: if(a == :costs, do: Applications.by_router(scope, ids), else: %{})
          )
          |> stream(:routes, Applications.routes(scope, ids), reset: true)
      end

    {:noreply, socket}
  end

  defp to_string_if_binary(s) when is_binary(s) and byte_size(s) <= 6, do: s
  defp to_string_if_binary(_), do: ""

  @impl true
  def handle_event("save", %{"application" => attrs}, %{assigns: %{live_action: action}} = socket)
      when is_map(attrs) and action in [:new, :edit] do
    ids = for {id, "true"} <- Map.get(attrs, "routes", %{}) |> checked_map(), do: id

    case Applications.save(socket.assigns.current_scope, socket.assigns.app, attrs["name"], ids) do
      {:ok, app} ->
        {:noreply, push_navigate(socket, to: ~p"/applications/#{app.id}")}

      {:error, msg} ->
        {:noreply,
         assign(socket,
           error: msg,
           selected: ids,
           form: to_form(%{"name" => attrs["name"]}, as: :application)
         )}
    end
  end

  def handle_event("remove", _, %{assigns: %{live_action: :edit}} = socket) do
    case Applications.delete(socket.assigns.current_scope, socket.assigns.app) do
      {:ok, _} -> {:noreply, push_navigate(socket, to: ~p"/applications")}
      _ -> {:noreply, put_flash(socket, :error, "Reload before removing this application.")}
    end
  end

  def handle_event("search", %{"q" => q}, socket) when is_binary(q) do
    {:noreply,
     push_patch(socket, to: ~p"/applications/#{socket.assigns.app.id}/conversations?#{[q: q]}")}
  end

  defp checked_map(m) when is_map(m), do: m
  defp checked_map(_), do: %{}
  defp cost(nil), do: "Unknown"
  defp cost(%Decimal{} = v), do: "$" <> Decimal.to_string(Decimal.round(v, 5), :normal)
  defp cost(v), do: cost(Decimal.from_float(v))

  defp others(members, id, app),
    do:
      Map.get(members, id, [])
      |> Enum.reject(&(&1.id == (app && app.id)))
      |> Enum.map_join(", ", & &1.name)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-5xl mx-auto space-y-6">
        <%= cond do %>
          <% @live_action==:index -> %>
            <div class="flex flex-wrap items-center justify-between gap-3">
              <h1 class="text-3xl font-semibold tracking-tight">Applications</h1>
              <.link navigate={~p"/applications/new"} class="btn btn-primary" id="new-application">
                New application
              </.link>
            </div>
            <p class="text-base-content/70">
              Group the routers behind a product to see its conversations, experiments and costs together.
            </p>
            <div :if={@app_count == 0} class="rounded-2xl bg-base-100 p-8">
              <h2 class="text-xl font-semibold">Start with a product you’re building</h2>
              <p class="mt-2 max-w-xl">
                For a voice assistant, choose the routers that handle conversation, writing and narration. Keep using the same keys and endpoints.
              </p>
            </div>
            <div id="applications" phx-update="stream" class="grid gap-4 sm:grid-cols-2">
              <.link
                :for={{id, item} <- @streams.apps}
                id={id}
                navigate={~p"/applications/#{item.id}"}
                class="card bg-base-100 border border-base-300 p-6 hover:border-primary flex-row items-center justify-between gap-4"
              >
                <span class="font-semibold text-lg break-all">{item.name}</span>
                <.icon name="hero-arrow-right" class="size-5 shrink-0" />
              </.link>
            </div>
          <% @live_action in [:new,:edit] -> %>
            <.link navigate={~p"/applications"} class="text-sm text-primary">← Applications</.link>
            <h1 class="text-3xl font-semibold">
              {if @app, do: "Edit application", else: "New application"}
            </h1>
            <.form
              for={@form}
              id="application-form"
              phx-submit="save"
              class="space-y-5 rounded-2xl bg-base-100 p-6"
            >
              <.input
                field={@form[:name]}
                label="Application name"
                required
                maxlength="80"
                placeholder="Walkbot"
              />
              <p class="font-semibold">Which routers serve this application?</p>
              <p class="text-sm text-base-content/70">
                Includes all past and future traffic on selected routers. Shared routers count in each application. Membership never changes production routing.
              </p>
              <div id="application-options" phx-update="stream" class="grid sm:grid-cols-2 gap-3">
                <div
                  :for={{dom, r} <- @streams.options}
                  id={dom}
                  class="rounded-lg border border-base-300 px-4 py-2"
                >
                  <.input
                    id={"route-"<>r.id}
                    name={"application[routes][#{r.id}]"}
                    type="checkbox"
                    checked={r.id in @selected}
                    label={r.name}
                  />
                  <p class="text-xs text-base-content/60 break-all">{r.slug}</p>
                  <p :if={others(@members, r.id, @app) != ""} class="text-xs">
                    Also in {others(@members, r.id, @app)}
                  </p>
                </div>
              </div>
              <p :if={@available == 0}>
                Save the application first, then create a router and add it here.
              </p>
              <p :if={@error} role="alert" class="alert alert-error">{@error}</p>
              <button class="btn btn-primary" type="submit">Save application</button>
            </.form>
            <button
              :if={@app}
              class="btn btn-ghost text-error"
              phx-click="remove"
              data-confirm="Remove this application grouping? All routers, keys, experiments and logs will remain."
            >
              Remove application
            </button>
          <% true -> %>
            <div class="flex flex-wrap justify-between items-center gap-3">
              <div>
                <details class="dropdown mb-1">
                  <summary class="text-sm text-primary cursor-pointer">
                    Switch application <.icon name="hero-chevron-down" class="size-4" />
                  </summary>
                  <div class="dropdown-content rounded-box shadow-lg bg-base-100 w-60 p-2 z-20">
                    <div id="app-switcher" phx-update="stream" class="max-h-64 overflow-y-auto">
                      <.link
                        :for={{dom, item} <- @streams.apps}
                        id={dom}
                        navigate={~p"/applications/#{item.id}"}
                        class="block hover:bg-base-200 rounded-lg p-2 break-all"
                      >
                        {item.name}
                      </.link>
                    </div>
                    <.link class="btn btn-ghost btn-sm" navigate={~p"/applications/new"}>
                      New application
                    </.link>
                  </div>
                </details>
                <h1 class="text-3xl font-semibold tracking-tight break-all">{@app.name}</h1>
              </div>
              <.link navigate={~p"/applications/#{@app.id}/edit"} class="btn btn-outline btn-sm">
                Edit application
              </.link>
            </div>
            <div class="flex flex-wrap items-center gap-3">
              <h2 class="text-lg font-semibold">
                {%{
                  overview: "Overview",
                  routing: "Routing",
                  experiments: "Experiments",
                  conversations: "Conversations",
                  costs: "Costs"
                }[@live_action]}
              </h2>
              <.link
                :if={@live_action in [:overview, :routing]}
                id="open-live-flow"
                navigate={~p"/applications/#{@app.id}/flow"}
                class="btn btn-sm bg-slate-900 text-emerald-200 border-none"
              >
                <.icon name="hero-signal" class="size-4" /> Live flow
              </.link>
              <.link
                :if={@live_action == :conversations}
                id="open-collections"
                navigate={~p"/applications/#{@app.id}/collections"}
                class="btn btn-sm btn-outline"
              >
                <.icon name="hero-bookmark" class="size-4" /> Saved collections
              </.link>
            </div>
            <%= if @ids==[] do %>
              <div class="bg-base-100 rounded-xl p-6 space-y-4">
                <h2 class="text-xl font-semibold">Connect your first router</h2>
                <.link navigate={~p"/applications/#{@app.id}/edit"} class="btn btn-primary">
                  Choose existing routers
                </.link>
                <.link navigate={~p"/routers/new"} class="btn btn-ghost">Create a router</.link>
              </div>
            <% else %>
              <DodoRouterWeb.ExperimentGoals.chooser
                :if={@live_action == :experiments}
                application_id={@app.id}
              />
              <div :if={@live_action == :routing} class="rounded-xl bg-base-100 p-5 space-y-2">
                <h2 class="font-semibold">One application URL</h2>
                <code class="block break-all text-sm text-primary">
                  {DodoRouterWeb.Endpoint.url()}/a/{@app.id}/v1
                </code>
                <p class="text-sm">
                  Send <code>X-Dodo-Route</code>
                  with the route slug below and authenticate with that route’s own key. Existing router URLs still work.
                </p>
              </div>
              <div
                :if={@live_action == :overview && @usage.errors > 0}
                class="rounded-xl border border-warning/40 p-4 flex flex-wrap items-center justify-between gap-2"
              >
                <span>
                  {@usage.errors} of {@usage.requests} requests failed in the last 24 hours.
                </span>
                <.link navigate={~p"/dashboard?router_id=all#incidents"} class="link text-sm">
                  Review workspace incidents
                </.link>
              </div>
              <div :if={@live_action in [:overview, :costs]} class="space-y-2">
                <p class="text-sm text-base-content/60">Production requests · Last 24 hours</p>
                <div class="grid gap-3 sm:grid-cols-3">
                  <div
                    :for={
                      {label, value, hint} <- [
                        {"Conversations", @usage.sessions, "Distinct session IDs"},
                        {"Errors", @usage.errors, "Across #{@usage.requests} requests"},
                        {"Estimated cost", cost(@usage.cost),
                         "#{@usage.priced} of #{@usage.requests} requests priced"}
                      ]
                    }
                    class="bg-base-100 p-5 rounded-xl"
                  >
                    <p class="text-sm">{label}</p>
                    <p class="text-2xl font-semibold tabular-nums">{value}</p>
                    <p class="text-xs opacity-65">{hint}</p>
                  </div>
                </div>
              </div>
              <div
                :if={@live_action in [:overview, :experiments]}
                class="rounded-2xl bg-slate-900 text-white p-7 space-y-3"
              >
                <.async_result :let={path} assign={@opportunity}>
                  <:loading>Looking for recent examples…</:loading>
                  <:failed>
                    Recent examples unavailable.
                    <.link
                      class="link"
                      navigate={~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id]}"}
                    >
                      Open comparison
                    </.link>
                  </:failed>
                  <%= if path do %>
                    <p class="text-sm text-emerald-200 break-all">
                      {path.router} · {path.count} recent {if path.count == 1,
                        do: "example",
                        else: "examples"}
                    </p>
                    <h2 class="text-2xl font-semibold tracking-tight break-words">
                      {if path.candidate,
                        do: "Would #{path.candidate} work better than #{path.model}?",
                        else: "How does #{path.model} compare?"}
                    </h2>
                    <p class="text-slate-300 max-w-xl">
                      {if path.speech,
                        do: "Keep #{path.speech} and the recorded voice settings fixed.",
                        else: "No linked narration. Compare text or choose a test voice."} Review the examples and price before you run.
                    </p>
                    <.link
                      id="compare-application"
                      navigate={
                        ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, path: path.id]}"
                      }
                      class="btn bg-emerald-200 text-slate-900 border-none"
                    >
                      Compare experiences <.icon name="hero-arrow-right" class="size-4" />
                    </.link>
                  <% else %>
                    <h2 class="text-2xl font-semibold">No eligible writing requests yet</h2>
                    <p class="text-slate-300">
                      Send a text request with prompt capture enabled on a connected router. Voice-only sessions remain available in Conversations.
                    </p>
                    <.link
                      id="compare-application"
                      navigate={~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id]}"}
                      class="btn"
                    >
                      Find traffic
                    </.link>
                  <% end %>
                </.async_result>
              </div>
              <div :if={@live_action == :experiments}>
                <h2 class="text-lg font-semibold">Recent experiments</h2>
                <p :if={@study_count == 0}>No comparisons yet for these routers.</p>
                <div id="app-studies" phx-update="stream">
                  <.link
                    :for={{dom, s} <- @streams.studies}
                    id={dom}
                    navigate={~p"/experiments/pipelines/#{s.id}?#{[application_id: @app.id]}"}
                    class="flex justify-between gap-3 py-4 border-b border-base-300 hover:text-primary"
                  >
                    <span>{s.name}</span><span>{s.status}</span>
                  </.link>
                </div>
              </div>
              <div
                :if={@live_action in [:overview, :conversations]}
                class="bg-base-100 rounded-xl p-5"
              >
                <div class="flex flex-wrap gap-3 items-center justify-between">
                  <h2 class="text-lg font-semibold">Recent conversations</h2>
                  <.link
                    :if={@live_action == :overview}
                    navigate={~p"/applications/#{@app.id}/conversations"}
                    class="text-primary text-sm"
                  >
                    View all →
                  </.link>
                  <.form
                    :if={@live_action == :conversations}
                    for={@search}
                    id="app-search"
                    phx-submit="search"
                    class="flex gap-2"
                  >
                    <.input
                      field={@search[:q]}
                      placeholder="Name, router or session ID"
                      aria-label="Search conversations"
                    />
                    <button class="btn">Find</button>
                  </.form>
                </div>
                <div id="app-conversations" phx-update="stream">
                  <div id="app-empty" class="hidden only:block py-4">
                    No matching conversations. Send a shared session ID to group related calls.
                  </div>
                  <div
                    :for={{dom, c} <- @streams.conversations}
                    id={dom}
                    class="flex flex-wrap items-center gap-3 py-4 border-b border-base-300 last:border-0"
                  >
                    <.link
                      navigate={~p"/sessions/#{c.session_id}/timeline?#{[application_id: @app.id]}"}
                      class="flex-1 min-w-40 hover:text-primary"
                    >
                      <p class="font-semibold truncate">{c.name || c.session_id}</p>
                      <p class="text-sm opacity-70">
                        {Enum.join(c.routers, " · ")} · {c.requests} {if c.requests == 1,
                          do: "request",
                          else: "requests"} ·
                        <.local_time id={dom<>"-time"} datetime={c.last_activity} format="datetime" />
                      </p>
                    </.link>
                    <span class="text-sm tabular-nums">
                      {cost(c.cost_usd)}{if c.unpriced_requests > 0,
                        do: " · #{c.unpriced_requests} unpriced"}
                    </span>
                    <.link
                      navigate={~p"/applications/#{@app.id}/flow?#{[session_id: c.session_id]}"}
                      class="btn btn-ghost btn-sm"
                    >
                      View flow
                    </.link>
                    <.link
                      :if={c.requests > 0}
                      navigate={
                        ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, session_id: c.session_id]}"
                      }
                      class="btn btn-ghost btn-sm text-primary"
                    >
                      Compare
                    </.link>
                  </div>
                </div>
                <div :if={@live_action == :conversations} class="flex gap-3">
                  <.link
                    :if={@page > 1}
                    patch={~p"/applications/#{@app.id}/conversations?#{[q: @q, page: @page - 1]}"}
                    class="btn btn-sm"
                  >
                    Newer
                  </.link>
                  <.link
                    :if={@more}
                    patch={~p"/applications/#{@app.id}/conversations?#{[q: @q, page: @page + 1]}"}
                    class="btn btn-sm"
                  >
                    Older
                  </.link>
                </div>
              </div>
              <div
                :if={@live_action in [:overview, :routing, :costs]}
                class="bg-base-100 rounded-xl p-5"
              >
                <h2 class="text-lg font-semibold">
                  {if @live_action == :costs, do: "Cost by router · Last 24 hours", else: "Routing"}
                </h2>
                <p class="text-sm text-base-content/60">
                  {if @live_action == :costs,
                    do:
                      "Shared traffic counts in each application. Unpriced requests are excluded from the estimate.",
                    else: "Changes to shared routers affect all applications using them."}
                </p>
                <div id="app-routes" phx-update="stream">
                  <div
                    :for={{dom, r} <- @streams.routes}
                    id={dom}
                    class="flex flex-wrap gap-3 items-center justify-between py-4 border-b border-base-300 last:border-0"
                  >
                    <.link
                      id={"app-route-"<>r.id}
                      navigate={~p"/routers/#{r.id}"}
                      class="hover:text-primary"
                    >
                      <p class="font-semibold">{r.name}</p>
                      <p class="text-sm break-all">
                        {r.slug} · {Enum.map_join(r.routing_steps, " → ", & &1.model)}
                      </p>
                      <p :if={others(@members, r.id, @app) != ""} class="text-xs opacity-75">
                        Also in {others(@members, r.id, @app)}
                      </p>
                    </.link>
                    <div :if={@live_action == :costs} class="text-right tabular-nums">
                      <%= if entry=@spend[r.id] do %>
                        <p class="font-semibold">{cost(entry.cost)}</p>
                        <p class="text-xs opacity-70">{entry.priced} of {entry.requests} priced</p>
                      <% else %>
                        No requests
                      <% end %>
                    </div>
                    <.link
                      :if={@live_action == :routing}
                      navigate={~p"/playground?#{[router_id: r.id]}"}
                      class="btn btn-ghost btn-sm"
                    >
                      Try it
                    </.link>
                    <.link
                      :if={@live_action != :costs}
                      navigate={~p"/routers/#{r.id}" <> "#routing-chain-container"}
                      class="btn btn-sm btn-ghost"
                    >
                      Review routing →
                    </.link>
                  </div>
                </div>
              </div>
            <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
