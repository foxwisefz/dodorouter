defmodule DodoRouterWeb.ApplicationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Recordings, Routers, Traces.Conversations}

  alias DodoRouter.Applications.Investigation
  alias DodoRouterWeb.InvestigationComponents

  @impl true
  def mount(params, _, socket) do
    scope = socket.assigns.current_scope
    app = if params["id"], do: Applications.get(scope, params["id"])

    if params["id"] && !app do
      {:ok,
       socket |> put_flash(:error, "Application unavailable.") |> redirect(to: ~p"/applications")}
    else
      destination = DodoRouterWeb.ApplicationPath.options(params)

      apps =
        case Ecto.UUID.cast(destination["router_id"]) do
          {:ok, route_id} -> Map.get(Applications.memberships(scope, [route_id]), route_id, [])
          _ -> Applications.list(scope)
        end

      ids = if app, do: Enum.map(app.routers, & &1.id), else: []

      socket =
        socket
        |> assign(
          incident: nil,
          app: app,
          page_title: if(app, do: app.name, else: "Applications"),
          ids: ids,
          app_count: length(apps),
          destination: destination,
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
          DodoRouterWeb.ExperimentHistory.load(socket, scope, socket.assigns.app, params)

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

          view =
            if params["filter"] in ["captures" | Conversations.filters()],
              do: params["filter"],
              else: "all"

          previews = params["previews"] != "off"

          socket =
            assign(socket,
              q: q,
              search: to_form(%{"q" => q}),
              page: page,
              view: view,
              previews: previews
            )

          if view == "captures" do
            load_captures(socket)
          else
            rows = Conversations.list(scope, ids, q, 21, (page - 1) * 20, view)

            socket
            |> assign(more: length(rows) > 20)
            |> show_rows(scope, ids, Enum.take(rows, 20), previews)
          end

        :overview ->
          overview(socket, scope, ids, params)

        a when a in [:routing, :costs] ->
          socket =
            if a == :costs,
              do: assign(socket, usage: Applications.usage(scope, ids)),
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

  defp overview(socket, scope, ids, params) do
    app = socket.assigns.app

    cond do
      params["id"] != app.id ->
        redirect(socket, to: ~p"/applications")

      Enum.any?(~w(router_id first last), &Map.has_key?(params, &1)) ->
        case Investigation.fetch(scope, app.id, params) do
          {:ok, incident} ->
            socket
            |> assign(incident: Map.delete(incident, :rows))
            |> stream(:affected, incident.rows, reset: true, dom_id: &"affected-#{&1.id}")

          :error ->
            socket
            |> put_flash(:error, "This incident is unavailable.")
            |> redirect(to: ~p"/applications/#{app.id}")
        end

      true ->
        snapshot = DodoRouter.Monitoring.snapshot(scope, app.routers, 24, hourly: true)

        socket
        |> assign(
          incident: nil,
          view: "all",
          q: "",
          page: 1,
          previews: true,
          health: InvestigationComponents.summary(snapshot),
          members: Applications.memberships(scope, ids),
          spend: %{}
        )
        |> stream(:episodes, snapshot.incidents,
          reset: true,
          dom_id: &"episode-#{&1.router_id}-#{DateTime.to_unix(&1.last, :microsecond)}"
        )
        |> stream(:routes, Applications.routes(scope, ids), reset: true)
        |> show_rows(scope, ids, Conversations.list(scope, ids, "", 3, 0), true)
    end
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
     push_patch(socket,
       to: directory(socket.assigns.app, q, 1, socket.assigns.view, socket.assigns.previews)
     )}
  end

  def handle_event(
        "start_capture",
        %{"capture" => %{"route" => id} = attrs},
        %{assigns: %{live_action: :conversations, view: "captures"}} = socket
      ) do
    %{current_scope: scope, app: app} = socket.assigns

    with %{routers: routes} <- Applications.get(scope, app.id),
         %{} = route <- Enum.find(routes, &(&1.id == id)),
         name when is_binary(name) <- Map.get(attrs, "name", ""),
         nil <- Recordings.get_active_recording(route),
         {:ok, _} <- Recordings.start_recording(route, %{name: String.trim(name)}) do
      {:noreply,
       socket |> put_flash(:info, "Capture started on #{route.name}.") |> load_captures()}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not start capture. Check the route and active captures.")
         |> load_captures()}
    end
  end

  def handle_event(
        "stop_capture",
        %{"id" => id},
        %{assigns: %{live_action: :conversations, view: "captures"}} = socket
      ) do
    %{current_scope: scope, app: app} = socket.assigns

    with %{routers: routes} <- Applications.get(scope, app.id),
         %{status: "recording"} = capture <- Recordings.get_recording(scope.user, id),
         true <- Enum.any?(routes, &(&1.id == capture.router_id)),
         {:ok, _} <- Recordings.stop_recording(capture) do
      {:noreply, socket |> put_flash(:info, "Capture stopped.") |> load_captures()}
    else
      _ ->
        {:noreply,
         socket |> put_flash(:error, "This capture is no longer available.") |> load_captures()}
    end
  end

  def handle_event(event, _, socket) when event in ["start_capture", "stop_capture"],
    do: {:noreply, socket}

  defp load_captures(socket) do
    import Ecto.Query, only: [from: 2]
    %{current_scope: scope, app: app, q: q, page: page} = socket.assigns

    case Applications.get(scope, app.id) do
      nil ->
        redirect(socket, to: ~p"/applications")

      current ->
        ids = Enum.map(current.routers, & &1.id)

        active =
          DodoRouter.Repo.all(
            from c in Recordings.Recording,
              where: c.router_id in ^ids and c.status == "recording",
              select: {c.router_id, c}
          )
          |> Map.new()

        available = for route <- current.routers, !active[route.id], do: {route.name, route.id}
        rows = DodoRouter.WorkspaceActivity.captures(scope, ids, q, page)
        counts = Recordings.log_counts(Enum.map(rows, & &1.id))

        socket
        |> assign(
          app: current,
          ids: ids,
          more: length(rows) > 30,
          active: active,
          available_routes: available,
          capture_form: to_form(%{"name" => ""}, as: :capture)
        )
        |> stream(
          :captures,
          Enum.take(rows, 30) |> Enum.map(&Map.put(&1, :requests, Map.get(counts, &1.id, 0))),
          reset: true
        )
    end
  end

  defp query(q, page, view, previews) do
    [q: q, page: page, filter: view, previews: if(previews, do: "on", else: "off")]
    |> Enum.reject(&(&1 in [{:q, ""}, {:page, 1}, {:filter, "all"}, {:previews, "on"}]))
  end

  defp directory(app, q, page, view, previews) do
    options = query(q, page, view, previews)
    ~p"/applications/#{app.id}/conversations?#{options}"
  end

  defp span(ms) when ms >= 3_600_000,
    do: "#{div(ms, 3_600_000)}h #{div(rem(ms, 3_600_000), 60000)}m"

  defp span(ms) when ms >= 60000, do: "#{div(ms, 60000)}m #{div(rem(ms, 60000), 1000)}s"
  defp span(ms) when ms >= 1000, do: "#{Float.round(ms / 1000, 1)}s"
  defp span(ms), do: "#{ms} ms"

  defp conversation(assigns) do
    row = assigns.row

    title =
      row.name || row.preview ||
        cond do
          row.voice_requests > 0 -> "Voice conversation"
          row.requests == 0 -> "Application activity"
          true -> "Conversation"
        end

    params = query(assigns.q, assigns.page, assigns.view, assigns.previews)

    params =
      if assigns.view == "interruptions",
        do: [focus: "interruptions"] ++ Keyword.delete(params, :filter),
        else: params

    params = [application_id: assigns.app.id] ++ params
    assigns = assign(assigns, title: title, path: ~p"/sessions/#{row.id}/timeline?#{params}")

    ~H"""
    <.link id={@id} data-entry-id={@row.id} navigate={@path} class="cv-line cv-row w-full min-w-0">
      <span class="cv-subject">
        <span class={[
          "cv-symbol",
          (@row.voice_requests > 0 or @row.playback_starts > 0) && "cv-sound"
        ]}>
          <.icon
            name={
              cond do
                @row.voice_requests > 0 or @row.playback_starts > 0 -> "hero-microphone"
                @row.requests == 0 -> "hero-bolt"
                true -> "hero-chat-bubble-left-right"
              end
            }
            class="size-4"
          />
        </span>
        <span class="min-w-0">
          <span class="block truncate font-semibold" title={@title}>{@title}</span>
          <span
            :if={@row.name && @row.preview && @row.name != @row.preview}
            class="cv-muted block truncate"
          >
            {@row.preview}
          </span>
          <span class="cv-muted block truncate" title={Enum.join(@row.routers," · ")<>" · "<>@row.id}>
            {Enum.join(@row.routers, " · ")} · <span class="font-mono">{@row.id}</span>
          </span>
        </span>
      </span>
      <span
        class="cv-trend"
        title="Request completions and application events over time. Taller bars mean more activity in this conversation. Red marks failed requests."
      >
        <svg viewBox="0 0 120 22" width="120" height="22" aria-hidden="true">
          <rect
            :for={{{h, failed}, i} <- Enum.with_index(@row.bars)}
            x={i * 5}
            y={(22 - h) / 2}
            width="3.5"
            height={h}
            rx="1.75"
            class={
              cond do
                failed -> "fill-error"
                h == 2 -> "fill-base-content/15"
                true -> "fill-primary/65"
              end
            }
          />
        </svg>
        <span class="cv-muted">
          {pluralize(@row.requests, "request")} · {pluralize(@row.application_events, "event")}
        </span>
      </span>
      <span class="cv-signals">
        <span :if={@row.errors > 0} class="text-error">
          <.icon name="hero-exclamation-circle" class="size-3.5" /> {@row.errors} failed
        </span>
        <span :if={@row.interruptions > 0} class="text-warning">
          <.icon name="hero-pause-circle" class="size-3.5" /> {pluralize(
            @row.interruptions,
            "interruption"
          )}
        </span>
        <span :if={@row.playback_starts > 0} class="text-success">
          <.icon name="hero-play-circle" class="size-3.5" /> {pluralize(
            @row.playback_starts,
            "playback start"
          )}
        </span>
        <span :if={@row.errors + @row.interruptions + @row.playback_starts == 0} class="cv-muted">
          {if @row.voice_requests > 0, do: "Playback unknown", else: "—"}
        </span>
      </span>
      <span class="cv-cost">
        {if @row.cost_usd, do: format_usd(@row.cost_usd), else: "—"}
        <span :if={@row.unpriced_requests > 0} class="cv-muted block">
          {@row.unpriced_requests} unpriced
        </span>
      </span>
      <span class="cv-time">
        <.local_time id={"time-"<>@id} datetime={@row.last_activity} format="datetime" />
        <span :if={@row.span > 0} class="cv-muted block">{span(@row.span)} span</span>
      </span>
      <.icon name="hero-chevron-right" class="cv-chevron size-4" />
    </.link>
    """
  end

  defp show_rows(socket, scope, ids, rows, previews) do
    sessions = Enum.map(rows, & &1.session_id)

    snippets =
      if previews && sessions != [],
        do: DodoRouter.Logs.SessionInsights.conversation_previews(scope, sessions, ids),
        else: %{}

    activity = if sessions != [], do: Conversations.activity(scope, sessions, ids), else: %{}

    entries =
      Enum.map(rows, fn row ->
        Map.merge(row, %{
          id: row.session_id,
          preview: snippets[row.session_id],
          bars: Map.get(activity, row.session_id, []),
          span: DateTime.diff(row.last_activity, row.started_at, :millisecond)
        })
      end)

    stream(socket, :conversations, entries, reset: true)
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
              {if @destination == %{},
                do:
                  "Group the routes behind a product to see its conversations, experiments and costs together.",
                else: "Choose an application to continue."}
            </p>
            <div :if={@app_count == 0} class="rounded-2xl bg-base-100 p-8">
              <h2 class="text-xl font-semibold">Start with a product you’re building</h2>
              <p class="mt-2 max-w-xl">
                For a voice assistant, choose the routes that handle conversation, writing and narration. Keep using the same keys and endpoints.
              </p>
            </div>
            <div id="applications" phx-update="stream" class="grid gap-4 sm:grid-cols-2">
              <.link
                :for={{id, item} <- @streams.apps}
                id={id}
                navigate={
                  DodoRouterWeb.ApplicationPath.destination(
                    item,
                    @destination,
                    @destination["destination"]
                  )
                }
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
              <.link
                :if={@app}
                navigate={~p"/applications/#{@app.id}/keys"}
                class="btn btn-sm btn-outline"
              >
                Application keys
              </.link>
              <p class="font-semibold">Which routes serve this application?</p>
              <p class="text-sm text-base-content/70">
                Includes past and future traffic on these routes. Keys for all routes will gain access to any route you add. Removing a route stops application keys from using it.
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
                Save your application to set up its first route.
              </p>
              <p :if={@error} role="alert" class="alert alert-error">{@error}</p>
              <button class="btn btn-primary" type="submit">Save application</button>
            </.form>
            <button
              :if={@app}
              class="btn btn-ghost text-error"
              phx-click="remove"
              data-confirm="Delete this application, its keys and saved collections? Clients using its URL or keys will stop working. Routes, legacy keys, experiments and logs will remain."
            >
              Delete application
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
              <.link
                :if={@live_action in [:overview, :costs] && @ids != []}
                navigate={~p"/applications/#{@app.id}/costs/details?router_id=all"}
                class="btn btn-sm btn-outline"
              >
                {if @live_action == :costs, do: "Route performance", else: "Route health"}
              </.link>
              <DodoRouterWeb.ReplayLab.lab :if={@live_action == :conversations} />
              <.link
                :if={@live_action == :conversations}
                navigate={~p"/logs?#{[application_id: @app.id]}"}
                class="btn btn-sm btn-outline"
              >
                Search requests
              </.link>
              <.link
                :if={@live_action == :routing}
                navigate={~p"/routers/new?#{[application_id: @app.id]}"}
                class="btn btn-sm btn-primary"
              >
                Add route
              </.link>
              <.link
                :if={@live_action == :routing}
                navigate={~p"/applications/#{@app.id}/keys"}
                class="btn btn-sm btn-outline"
              >
                Application keys
              </.link>
            </div>
            <div :if={@ids == []} class="bg-base-100 rounded-xl p-6 space-y-4">
              <h2 class="text-xl font-semibold">Connect your first route</h2>
              <.link navigate={~p"/applications/#{@app.id}/edit"} class="btn btn-primary">
                Choose existing routes
              </.link>
              <.link navigate={~p"/setup?#{[application_id: @app.id]}"} class="btn btn-ghost">
                Set up a route
              </.link>
            </div>
            <InvestigationComponents.incident
              :if={@incident}
              app={@app}
              incident={@incident}
              requests={@streams.affected}
            />
            <%= if @ids != [] and is_nil(@incident) do %>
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
                  with the route slug below and authenticate with an application key. Existing route keys still work.
                </p>
              </div>
              <InvestigationComponents.overview
                :if={@live_action == :overview}
                app={@app}
                health={@health}
                episodes={@streams.episodes}
              />
              <div :if={@live_action == :costs} class="space-y-2">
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
                :if={@live_action == :experiments}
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
                      Send a text request with prompt capture enabled on a connected route. Voice-only sessions remain available in Conversations.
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
              <DodoRouterWeb.ExperimentHistory.history
                :if={@live_action == :experiments}
                app={@app}
                history={@streams.history}
                page={@history_page}
                more={@history_more}
              />
              <div
                :if={@live_action in [:overview, :conversations]}
                class="bg-base-100 rounded-xl p-5"
              >
                <div class="flex flex-wrap gap-3 items-center justify-between">
                  <h2 class="text-lg font-semibold">
                    {if @view == "captures", do: "Captures", else: "Recent conversations"}
                  </h2>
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
                      placeholder={
                        if @view == "captures",
                          do: "Name, route or capture ID",
                          else: "Name, route or session ID"
                      }
                      aria-label="Search conversations"
                    />
                    <button class="btn">Find</button>
                  </.form>
                </div>
                <div :if={@live_action == :conversations} class="flex flex-wrap gap-2 py-3">
                  <.link
                    :for={
                      {key, label} <- [
                        {"all", "All"},
                        {"errors", "Errors"},
                        {"interruptions", "Interruptions"},
                        {"playback", "Playback"},
                        {"multiple_routers", "Multiple routes"},
                        {"captures", "Captures"}
                      ]
                    }
                    id={"view-"<>key}
                    class={[
                      "btn btn-sm",
                      if(@view == key, do: "bg-base-content text-base-100", else: "btn-ghost")
                    ]}
                    patch={directory(@app, @q, 1, key, @previews)}
                  >
                    {label}
                  </.link>
                  <.link
                    :if={@view != "captures"}
                    id="toggle-excerpts"
                    class="btn btn-sm btn-ghost ml-auto"
                    patch={directory(@app, @q, @page, @view, !@previews)}
                  >
                    {if @previews, do: "Hide previews", else: "Show previews"}
                  </.link>
                </div>
                <div
                  :if={@live_action == :conversations}
                  class="flex gap-3 items-center text-xs text-base-content/65"
                >
                  <details id="investigation-help">
                    <summary class="cursor-pointer">Keyboard shortcuts</summary>
                    J / K select a row · Enter opens · C copies its ID · F searches
                  </details>
                  <span id="request-copy-result"></span>
                </div>
                <div :if={@view == "captures"}>
                  <div class="my-4 rounded-xl bg-base-200/60 p-4 space-y-3">
                    <p class="text-sm text-base-content/70">
                      Capture all requests on one route until you stop it. Shared routes include traffic from every application using them.
                    </p>
                    <div
                      :for={r <- @app.routers}
                      :if={@active[r.id]}
                      class="flex items-center gap-3 flex-wrap"
                    >
                      <% capture = @active[r.id] %>
                      <span class="size-2 rounded-full bg-error"></span>
                      <span class="grow text-sm">
                        {r.name} · {capture.name || "Capturing requests"}
                      </span>
                      <button
                        id={"stop-capture-"<>capture.id}
                        class="btn btn-sm"
                        phx-click="stop_capture"
                        phx-value-id={capture.id}
                        phx-disable-with="Stopping…"
                      >
                        Stop capture
                      </button>
                    </div>
                    <.form
                      :if={@available_routes != []}
                      id="start-capture"
                      for={@capture_form}
                      phx-submit="start_capture"
                      class="flex items-end flex-wrap gap-3"
                    >
                      <.input
                        field={@capture_form[:route]}
                        type="select"
                        label="Route"
                        options={@available_routes}
                        required
                      />
                      <.input
                        field={@capture_form[:name]}
                        label="Capture name (optional)"
                        maxlength="255"
                      />
                      <button class="btn btn-primary" phx-disable-with="Starting…">
                        Start capture
                      </button>
                    </.form>
                  </div>
                  <div id="app-captures" phx-update="stream">
                    <p id="no-captures" class="hidden only:block py-4">No matching captures.</p>
                    <div
                      :for={{dom, row} <- @streams.captures}
                      id={dom}
                      class="flex flex-wrap items-center gap-3 py-3 border-b border-base-300"
                    >
                      <.link
                        data-entry-id={row.id}
                        navigate={
                          ~p"/logs?#{[application_id: @app.id, router_id: row.router_id, recording_id: row.id]}"
                        }
                        class="grow min-w-0 hover:text-primary"
                      >
                        <p class="font-medium break-all">{row.name || row.id}</p>
                        <p class="text-sm text-base-content/70">
                          {row.router} · {pluralize(row.requests, "request")} · {row.status} ·
                          <.local_time id={dom<>"-time"} datetime={row.at} format="datetime" />
                        </p>
                      </.link>
                      <.link
                        :if={row.status == "stopped"}
                        class="btn btn-sm btn-ghost"
                        navigate={
                          ~p"/routers/#{row.router_id}/recordings/#{row.id}/evals/new?#{[application_id: @app.id]}"
                        }
                      >
                        Score responses
                      </.link>
                    </div>
                  </div>
                </div>
                <div
                  :if={@view != "captures"}
                  id="app-conversations"
                  class="cv-directory"
                  phx-update="stream"
                >
                  <div id="app-empty" class="hidden only:block py-4">
                    No matching conversations. Send a shared session ID to group related calls.
                  </div>
                  <div
                    :for={{dom, c} <- @streams.conversations}
                    id={dom}
                    class="flex flex-wrap items-center justify-end gap-2 pb-3 border-b border-base-300 last:border-0"
                  >
                    <.conversation
                      id={dom<>"-row"}
                      row={c}
                      app={@app}
                      q={@q}
                      page={@page}
                      view={@view}
                      previews={@previews}
                    />
                    <.link
                      navigate={~p"/applications/#{@app.id}/flow?#{[session_id: c.session_id]}"}
                      class="btn btn-ghost btn-sm"
                    >
                      View flow
                    </.link>
                    <.link
                      :if={c.requests > 0}
                      navigate={
                        ~p"/sessions/#{c.session_id}/timeline?#{[application_id: @app.id]}" <> "#try-change"
                      }
                      class="btn btn-ghost btn-sm text-primary"
                    >
                      Try a change
                    </.link>
                  </div>
                </div>
                <div :if={@live_action == :conversations} class="flex gap-3">
                  <.link
                    :if={@page > 1}
                    patch={directory(@app, @q, @page - 1, @view, @previews)}
                    class="btn btn-sm"
                  >
                    Newer
                  </.link>
                  <.link
                    :if={@more}
                    patch={directory(@app, @q, @page + 1, @view, @previews)}
                    class="btn btn-sm"
                  >
                    Older
                  </.link>
                </div>
              </div>
              <div :if={@live_action == :overview}>
                <.async_result :let={path} assign={@opportunity}>
                  <.link
                    :if={path}
                    id="compare-application"
                    navigate={
                      ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, path: path.id]}"
                    }
                    class="text-sm text-primary"
                  >
                    {if path.candidate,
                      do: "Would #{path.candidate} work better than #{path.model}?",
                      else: "Compare experiences on #{path.router}"}
                    <.icon name="hero-arrow-right" class="size-4" />
                  </.link>
                </.async_result>
              </div>
              <div
                :if={@live_action in [:overview, :routing, :costs]}
                class="bg-base-100 rounded-xl p-5"
              >
                <h2 class="text-lg font-semibold">
                  {if @live_action == :costs, do: "Cost by route · Last 24 hours", else: "Routing"}
                </h2>
                <p class="text-sm text-base-content/60">
                  {if @live_action == :costs,
                    do:
                      "Shared traffic counts in each application. Unpriced requests are excluded from the estimate.",
                    else: "Changes to shared routes affect all applications using them."}
                </p>
                <div id="app-routes" phx-update="stream">
                  <div
                    :for={{dom, r} <- @streams.routes}
                    id={dom}
                    class="flex flex-wrap gap-3 items-center justify-between py-4 border-b border-base-300 last:border-0"
                  >
                    <.link
                      id={"app-route-"<>r.id}
                      navigate={
                        if @live_action == :costs,
                          do: ~p"/applications/#{@app.id}/costs/details?router_id=#{r.id}",
                          else: ~p"/routers/#{r.id}?#{[application_id: @app.id]}"
                      }
                      class="hover:text-primary grow min-w-0"
                    >
                      <p class="font-semibold">{r.name}</p>
                      <p class="text-sm break-all">
                        {r.slug}
                        <span :if={r.routing_steps != []} class="text-base-content/65">
                          · {hd(r.routing_steps).model}
                          <span :if={length(r.routing_steps) > 1}>
                            · {pluralize(length(r.routing_steps) - 1, "fallback")}
                          </span>
                        </span>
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
                      navigate={~p"/playground?#{[router_id: r.id, application_id: @app.id]}"}
                      class="btn btn-ghost btn-sm"
                    >
                      Try it
                    </.link>
                    <.link
                      :if={@live_action != :costs}
                      navigate={~p"/routers/#{r.id}?#{[application_id: @app.id]}" <> "#routing-chain-container"}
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
