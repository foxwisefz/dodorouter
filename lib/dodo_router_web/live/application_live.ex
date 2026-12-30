defmodule DodoRouterWeb.ApplicationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Routers, Traces.Conversations}

  alias DodoRouter.Activity
  alias DodoRouter.Applications.{Flow, Heartbeat, Investigation}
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
          session_route: nil,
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
          refresh_opportunities(socket)
        else
          socket
        end

      {:ok, watch(socket, apps)}
    end
  end

  defp watch(socket, apps) do
    a = socket.assigns
    home = a.live_action == :index and a.destination == %{}

    if home or a.live_action in [:overview, :conversations] do
      watched = if home, do: apps, else: [Map.take(a.app, [:id, :name])]

      routes =
        if home,
          do: Heartbeat.routes(a.current_scope, Enum.map(apps, & &1.id)),
          else: %{a.app.id => Enum.map(a.app.routers, &{&1.id, &1.name})}

      ids = routes |> Map.values() |> List.flatten() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

      if connected?(socket) do
        for app <- watched,
            do: Phoenix.PubSub.subscribe(DodoRouter.PubSub, Flow.app_topic(app.id))

        for id <- ids do
          Phoenix.PubSub.subscribe(DodoRouter.PubSub, Activity.voice_topic(id))

          if home or a.live_action == :overview,
            do: Phoenix.PubSub.subscribe(DodoRouter.PubSub, Flow.topic(id))
        end

        if home, do: Process.send_after(self(), :sample, 60_000)
      end

      socket
      |> assign(
        watched: watched,
        monitored: ids,
        route_names: routes,
        painting: false,
        recent: if(home, do: Heartbeat.recent(a.current_scope, ids), else: [])
      )
      |> stream_configure(:online,
        dom_id: &("online-" <> Base.url_encode64(&1.session_id, padding: false))
      )
      |> paint()
    else
      socket
    end
  end

  defp paint(socket) do
    a = socket.assigns
    socket = assign(socket, painting: false)

    if a.live_action == :index do
      current = Heartbeat.current(a.monitored)

      cards =
        a.watched
        |> Enum.map(&Heartbeat.card(&1, Map.get(a.route_names, &1.id, []), current, a.recent))
        |> Enum.sort_by(&{&1.voice == [] and &1.pending == [], -&1.count, &1.name})

      socket
      |> assign(
        online_count: length(Heartbeat.sessions(current.voice)),
        busy: length(current.pending)
      )
      |> stream(:apps, cards, reset: true)
    else
      current = Heartbeat.current(if a.session_route, do: [a.session_route], else: a.ids)
      rows = Heartbeat.sessions(current.voice)

      socket =
        socket
        |> assign(busy: length(current.pending))
        |> stream(:running_calls, current.pending,
          reset: true,
          dom_id: &("busy-" <> &1.request_id)
        )

      socket
      |> assign(online_count: length(rows), names: Map.new(a.route_names[a.app.id]))
      |> stream(:online, rows, reset: true)
    end
  end

  defp schedule(%{assigns: %{painting: true}} = socket), do: {:noreply, socket}

  defp schedule(socket) do
    Process.send_after(self(), :paint, 100)
    {:noreply, assign(socket, painting: true)}
  end

  @impl true
  def handle_info(:flow_membership_changed, socket),
    do: {:noreply, redirect(socket, to: ~p"/applications")}

  def handle_info({:voice_changed, _}, socket), do: schedule(assign(socket, reload_rows: true))
  def handle_info({:flow_end, _, _}, socket), do: schedule(socket)
  def handle_info({:flow, %{status: "event"}}, socket), do: {:noreply, socket}
  def handle_info({:flow, %{status: "pending"}}, socket), do: schedule(socket)

  def handle_info({:flow, _}, %{assigns: %{live_action: :overview}} = socket),
    do: schedule(socket)

  def handle_info({:flow, row}, socket) do
    schedule(update(socket, :recent, &Heartbeat.record(&1, row)))
  end

  def handle_info(:sample, socket) do
    Process.send_after(self(), :sample, 60_000)

    {:noreply,
     socket
     |> assign(recent: Heartbeat.recent(socket.assigns.current_scope, socket.assigns.monitored))
     |> paint()}
  end

  def handle_info(:paint, socket) do
    a = socket.assigns
    socket = paint(socket)

    if a[:reload_rows] && a.live_action in [:overview, :conversations] && !a.incident do
      overview = a.live_action == :overview
      limit = if overview, do: 3, else: 20

      rows =
        Conversations.list(
          a.current_scope,
          a.ids,
          a[:q] || "",
          limit + 1,
          ((a[:page] || 1) - 1) * limit,
          a[:view] || "all",
          a.session_route
        )

      {:noreply,
       socket
       |> assign(reload_rows: false, more: length(rows) > limit)
       |> show_rows(a.current_scope, a.ids, Enum.take(rows, limit), overview || a.previews)}
    else
      {:noreply, socket}
    end
  end

  defp voice_link(assigns) do
    params = with_route([application_id: assigns.app.id], assigns[:session_route])
    assigns = assign(assigns, :params, params)

    ~H"""
    <.link
      navigate={~p"/sessions/#{@row.session_id}/timeline?#{@params}"}
      class="flex items-center gap-3 rounded-xl bg-emerald-500/10 p-3 hover:bg-emerald-500/15 transition-colors"
    >
      <.icon name="hero-microphone" class="size-5 shrink-0 text-emerald-600" />
      <div class="min-w-0 flex-1">
        <div class="truncate font-semibold">{@row[:session_name] || @row.session_id}</div>
        <div class="text-xs text-base-content/70 break-all">
          {@names[@row.router_id]} · {@row.final_provider} / {@row.final_model}
        </div>
      </div>
      <div class="text-right text-xs">
        <div class="font-medium text-emerald-700 dark:text-emerald-300">Connected</div>
        <.local_time
          id={"since-#{@app.id}-#{Base.url_encode64(@row.session_id, padding: false)}"}
          datetime={@row.connected_at}
          format="time"
        />
      </div>
      <.icon name="hero-chevron-right" class="size-4 shrink-0" />
    </.link>
    """
  end

  defp heartbeat_card(assigns) do
    ~H"""
    <article id={@id} class="rounded-2xl border border-base-300 bg-base-100 shadow-sm p-5 space-y-4">
      <div class="flex items-center justify-between gap-3">
        <.link
          navigate={~p"/applications/#{@item.id}"}
          class="text-xl tracking-tight font-semibold hover:text-primary break-all"
        >
          {@item.name} <.icon name="hero-chevron-right" class="size-4" />
        </.link>
        <.link navigate={~p"/applications/#{@item.id}/flow"} class="btn btn-sm btn-ghost text-primary">
          <.icon name="hero-signal" class="size-4" /> Live flow
        </.link>
      </div>
      <div class="grid gap-4 sm:grid-cols-2 items-center">
        <div>
          <div class="flex gap-2 text-sm items-center font-medium">
            <span class={[
              "size-2 rounded-full",
              if(@item.voice != [] or @item.pending != [],
                do: "bg-emerald-500 motion-safe:animate-pulse",
                else: "bg-base-content/25"
              )
            ]} />
            {if @item.voice == [] and @item.pending == [],
              do: "Quiet now",
              else: "#{length(@item.voice)} connected · #{length(@item.pending)} in flight"}
          </div>
          <p :if={@item.latest} class="mt-1 text-sm text-base-content/65 break-all">
            Last request · {@item.names[@item.latest.router_id]} · {@item.latest.model}
            <.local_time id={"last-#{@item.id}"} datetime={@item.latest.at} format="time" />
          </p>
          <p :if={!@item.latest} class="mt-1 text-sm text-base-content/65">
            {if map_size(@item.names) == 0,
              do: "Add a route to start seeing traffic.",
              else: "No completed requests in the last 30 minutes."}
          </p>
        </div>
        <div>
          <div
            class="flex h-10 gap-1 items-end"
            role="img"
            aria-label="Completed requests per minute, newest on the right"
          >
            <div
              :for={{bar, i} <- Enum.with_index(@item.bars)}
              class={[
                "flex-1 rounded-sm",
                cond do
                  bar.errors > 0 -> "bg-error"
                  bar.count > 0 -> "bg-primary/75"
                  true -> "bg-base-content/10"
                end
              ]}
              style={"height: #{if bar.count==0, do: 4, else: max(12, round(100*bar.count/@item.peak))}%"}
              title={"#{if i==29, do: "This minute", else: "#{29-i} min ago"} · #{bar.count} requests · #{bar.errors} failed"}
            />
          </div>
          <div class="flex justify-between text-xs mt-2 text-base-content/65">
            <span>30 min · {@item.count} requests</span>
            <span :if={@item.errors > 0} class="text-error">
              {@item.errors} of {@item.count} failed
            </span>
            <span>Now</span>
          </div>
        </div>
      </div>
      <.voice_link :for={row <- @item.voice} row={row} app={@item} names={@item.names} />
      <.link
        :for={row <- @item.pending}
        class="flex items-center gap-2 text-sm hover:text-primary break-all"
        navigate={
          ~p"/applications/#{@item.id}/flow?#{if row[:session_id], do: [session_id: row.session_id], else: []}"
        }
      >
        <span class="loading loading-dots loading-xs text-primary" /> {@item.names[row.router_id]} · {row.final_provider} / {row.final_model} · {row[
          :session_id
        ] || "In flight"}
      </.link>
    </article>
    """
  end

  defp refresh_opportunities(socket) do
    %{current_scope: scope, app: app, ids: ids} = socket.assigns

    assign_async(
      socket,
      :opportunity,
      fn ->
        case DodoRouter.Applications.Opportunities.list(scope, app.id, ids, include_trials: true) do
          {:ok, report} -> {:ok, %{opportunity: report}}
          :error -> {:error, :unavailable}
        end
      end,
      reset: true
    )
  end

  @impl true
  def handle_params(
        %{"filter" => "captures"} = params,
        _,
        %{assigns: %{live_action: :conversations}} = socket
      ) do
    destination =
      DodoRouterWeb.ApplicationPath.destination(socket.assigns.app, params, "recordings")

    {:noreply, push_navigate(socket, to: destination, replace: true)}
  end

  def handle_params(
        %{"router_id" => id},
        _,
        %{assigns: %{live_action: :conversations, names: names, app: app}} = socket
      )
      when not is_map_key(names, id) do
    {:noreply,
     socket
     |> put_flash(:error, "This route is not in this application.")
     |> redirect(to: ~p"/applications/#{app.id}/conversations")}
  end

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
            if params["filter"] in Conversations.filters(),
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

          route = params["router_id"]

          socket =
            if socket.assigns.session_route == route,
              do: socket,
              else: paint(assign(socket, session_route: route))

          rows = Conversations.list(scope, ids, q, 21, (page - 1) * 20, view, route)

          socket
          |> assign(more: length(rows) > 20)
          |> show_rows(scope, ids, Enum.take(rows, 20), previews)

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
  def handle_event("refresh_opportunities", _, %{assigns: %{live_action: action}} = socket)
      when action in [:overview, :experiments] do
    {:noreply, refresh_opportunities(socket)}
  end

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
       to:
         directory(
           socket.assigns.app,
           q,
           1,
           socket.assigns.view,
           socket.assigns.previews,
           socket.assigns.session_route
         )
     )}
  end

  defp query(q, page, view, previews) do
    [q: q, page: page, filter: view, previews: if(previews, do: "on", else: "off")]
    |> Enum.reject(&(&1 in [{:q, ""}, {:page, 1}, {:filter, "all"}, {:previews, "on"}]))
  end

  defp with_route(params, nil), do: params
  defp with_route(params, id), do: Keyword.put(params, :router_id, id)

  defp directory(app, q, page, view, previews, route) do
    options = with_route(query(q, page, view, previews), route)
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

    params =
      with_route(
        query(assigns.q, assigns.page, assigns.view, assigns.previews),
        assigns.session_route
      )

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

    badges = DodoRouter.Traces.Continuity.badges(scope, ids, sessions)

    entries =
      Enum.map(rows, fn row ->
        Map.merge(row, %{
          id: row.session_id,
          memory: badges[row.session_id],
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
            <div
              :if={@destination == %{} and @app_count > 0}
              id="heartbeat"
              class="flex flex-wrap items-center gap-x-6 gap-y-2 text-lg tabular-nums"
            >
              <span class="font-semibold">
                <.icon name="hero-microphone" class="size-5 text-emerald-600" /> {@online_count} connected
              </span>
              <span class="font-semibold">
                <.icon name="hero-bolt" class="size-5 text-primary" /> {@busy} in flight
              </span>
              <span class="text-sm text-base-content/60">Live production activity</span>
            </div>
            <p :if={@destination != %{}}>Choose an application to continue.</p>
            <div :if={@app_count == 0} class="rounded-2xl bg-base-100 p-8">
              <h2 class="text-xl font-semibold">Start with a product you’re building</h2>
              <p class="mt-2 max-w-xl">
                For a voice assistant, choose the routes that handle conversation, writing and narration. Keep using the same keys and endpoints.
              </p>
            </div>
            <div id="applications" phx-update="stream" class="grid gap-4">
              <%= if @destination == %{} do %>
                <.heartbeat_card :for={{id, item} <- @streams.apps} id={id} item={item} />
              <% else %>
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
              <% end %>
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
              <.link
                :if={@live_action == :experiments and @ids != []}
                id="new-experiment"
                navigate={~p"/experiments/pipelines/from-traffic?application_id=#{@app.id}"}
                class="btn btn-primary"
              >
                <.icon name="hero-plus" class="size-4" /> New experiment
              </.link>
              <.link
                :if={@live_action != :experiments}
                navigate={~p"/applications/#{@app.id}/edit"}
                class="btn btn-outline btn-sm"
              >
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
                navigate={~p"/logs?#{with_route([application_id: @app.id], @session_route)}"}
                class="btn btn-sm btn-outline"
              >
                Search requests
              </.link>
              <.link
                :if={@live_action == :routing}
                id="routing-changes"
                navigate={~p"/applications/#{@app.id}/changes"}
                class="btn btn-sm btn-outline"
              >
                <.icon name="hero-clock" class="size-4" /> Change history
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
                id="routing-providers"
                navigate={~p"/providers"}
                class="btn btn-sm btn-outline"
              >
                Provider connections
              </.link>
              <.link
                :if={@live_action == :routing}
                navigate={~p"/applications/#{@app.id}/keys"}
                class="btn btn-sm btn-outline"
              >
                Application keys
              </.link>
            </div>
            <div
              :if={@session_route}
              id="session-route-filter"
              class="flex flex-wrap items-center gap-x-3 gap-y-1 rounded-xl border border-primary/20 bg-primary/5 px-4 py-3 text-sm"
            >
              <.icon name="hero-rectangle-stack" class="size-4 text-primary" />
              <span>Sessions using <strong>{@names[@session_route]}</strong></span>
              <span class="text-base-content/65">Includes related activity on other routes.</span>
              <.link
                id="clear-session-route"
                patch={directory(@app, @q, 1, @view, @previews, nil)}
                class="ml-auto inline-flex items-center gap-1 text-primary hover:underline"
              >
                All routes <.icon name="hero-x-mark" class="size-4" />
              </.link>
            </div>
            <section
              :if={@live_action in [:overview, :conversations]}
              id="live-now"
              class={["space-y-2 w-full", @online_count == 0 && "hidden"]}
            >
              <h2 class="font-semibold">Connected now · {@online_count}</h2>
              <div id="voice-sessions" phx-update="stream" class="space-y-2">
                <div :for={{id, row} <- @streams.online} id={id}>
                  <.voice_link row={row} app={@app} names={@names} session_route={@session_route} />
                </div>
              </div>
            </section>
            <div :if={@live_action == :overview} class={["space-y-2", @busy == 0 && "hidden"]}>
              <h2 class="font-semibold">In flight · {@busy}</h2>
              <div id="running-calls" phx-update="stream">
                <.link
                  :for={{dom, row} <- @streams.running_calls}
                  id={dom}
                  class="flex items-center gap-2 text-sm hover:text-primary break-all"
                  navigate={
                    ~p"/applications/#{@app.id}/flow?#{if row[:session_id], do: [session_id: row.session_id], else: []}"
                  }
                >
                  <span class="loading loading-dots loading-xs text-primary" /> {@names[row.router_id]} · {row.final_provider} / {row.final_model} · {row[
                    :session_id
                  ] || "In flight"}
                </.link>
              </div>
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
              <DodoRouterWeb.ExperimentHistory.queue
                :if={@live_action == :experiments && @pending?}
                app={@app}
                pending={@streams.pending_reviews}
              />
              <DodoRouterWeb.OpportunityPanel.panel
                :if={@live_action == :experiments && @history_page == 1}
                mode={:experiments}
                app={@app}
                opportunity={@opportunity}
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
              <DodoRouterWeb.OpportunityPanel.panel
                :if={@live_action == :overview}
                mode={:overview}
                app={@app}
                opportunity={@opportunity}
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
                    Recent conversations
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
                      placeholder="Name, route or session ID"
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
                        {"multiple_routers", "Multiple routes"}
                      ]
                    }
                    id={"view-"<>key}
                    class={[
                      "btn btn-sm",
                      if(@view == key, do: "bg-base-content text-base-100", else: "btn-ghost")
                    ]}
                    patch={directory(@app, @q, 1, key, @previews, @session_route)}
                  >
                    {label}
                  </.link>
                  <.link
                    id="toggle-excerpts"
                    class="btn btn-sm btn-ghost ml-auto"
                    patch={directory(@app, @q, @page, @view, !@previews, @session_route)}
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
                <div
                  id="app-conversations"
                  class="cv-directory"
                  phx-update="stream"
                >
                  <div id="app-empty" class="hidden only:block py-4">
                    No matching saved conversations. Send a shared session ID to group related calls.
                  </div>
                  <div
                    :for={{dom, c} <- @streams.conversations}
                    id={dom}
                    class="flex flex-wrap items-center justify-end gap-2 pb-3 border-b border-base-300 last:border-0"
                  >
                    <.link
                      :if={c.memory}
                      class="btn btn-sm btn-outline"
                      navigate={~p"/sessions/#{c.session_id}/timeline?#{with_route([application_id: @app.id], @session_route)}" <> "#memory"}
                    >
                      <.icon name="hero-circle-stack" class="size-4" /> {c.memory}
                    </.link>
                    <.conversation
                      id={dom<>"-row"}
                      row={c}
                      session_route={@session_route}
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
                        ~p"/sessions/#{c.session_id}/timeline?#{with_route([application_id: @app.id], @session_route)}" <> "#try-change"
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
                    patch={directory(@app, @q, @page - 1, @view, @previews, @session_route)}
                    class="btn btn-sm"
                  >
                    Newer
                  </.link>
                  <.link
                    :if={@more}
                    patch={directory(@app, @q, @page + 1, @view, @previews, @session_route)}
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
                      navigate={~p"/applications/#{@app.id}/conversations?router_id=#{r.id}"}
                      class="btn btn-sm btn-ghost text-primary"
                    >
                      Sessions
                    </.link>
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
