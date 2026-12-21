defmodule DodoRouterWeb.FlowLive do
  @moduledoc "Read-only view of observed production traffic for one application."
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Applications.Flow}

  @impl true
  def mount(%{"id" => id} = params, _, socket) do
    scope = socket.assigns.current_scope
    session = params["session_id"]
    if connected?(socket), do: Phoenix.PubSub.subscribe(DodoRouter.PubSub, Flow.app_topic(id))

    with true <- is_nil(session) or (is_binary(session) and byte_size(session) in 1..255),
         %{} = app <- Applications.get(scope, id) do
      names = Map.new(app.routers, &{&1.id, &1.name})
      ids = Map.keys(names)

      if connected?(socket) do
        for rid <- ids, do: Phoenix.PubSub.subscribe(DodoRouter.PubSub, Flow.topic(rid))
      end

      routes =
        Applications.routes(scope, ids)
        |> Map.new(fn r ->
          models = Enum.map_join(r.routing_steps, " → ", & &1.model)

          {r.id,
           %{
             name: r.name,
             slug: r.slug,
             configured:
               if(models == "",
                 do: if(r.speech_provider_key_id, do: "Speech", else: "No model configured"),
                 else: models
               )
           }}
        end)

      socket =
        socket
        |> assign(
          page_title: "Live flow · " <> app.name,
          app: app,
          ids: ids,
          names: names,
          routes: routes,
          session: session,
          mode: :live,
          timer: nil,
          playback: nil,
          pulses: %{},
          lanes: %{},
          rows: []
        )
        |> stream_configure(:feed, dom_id: &("flow-" <> &1.id))
        |> stream_configure(:lanes, dom_id: &("lane-" <> &1.id))
        |> stream(:lanes, [])
        |> stream(:feed, [])
        |> load()

      {:ok, socket}
    else
      _ -> {:ok, redirect(socket, to: ~p"/applications")}
    end
  end

  defp load(socket) do
    a = socket.assigns
    state = Flow.snapshot(a.current_scope, a.ids, a.session)
    socket |> assign(flow: state, mode: :live, playback: nil, pulses: %{}) |> paint()
  end

  @impl true
  def handle_info(:flow_membership_changed, socket),
    do: {:noreply, redirect(socket, to: ~p"/applications/#{socket.assigns.app.id}/flow")}

  def handle_info({:flow, row}, socket) do
    a = socket.assigns

    if is_map_key(a.routes, row.router_id) and (is_nil(a.session) or row.session == a.session) do
      socket = assign(socket, flow: Flow.put(a.flow, row))
      {:noreply, if(a.mode == :live, do: schedule(socket, row), else: socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:flow_end, router_id, id}, socket) do
    a = socket.assigns
    key = "call-" <> id

    case a.flow.pending[key] do
      %{router_id: ^router_id} ->
        socket = assign(socket, flow: %{a.flow | pending: Map.delete(a.flow.pending, key)})
        {:noreply, if(a.mode == :live, do: schedule(socket, nil), else: socket)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(:paint_flow, socket) do
    socket = assign(socket, timer: nil)
    {:noreply, if(socket.assigns.mode == :live, do: paint(socket), else: socket)}
  end

  def handle_info(
        {:advance, ref},
        %{assigns: %{playback: %{ref: ref, remaining: [row | rest]} = p}} = socket
      ) do
    played = Flow.put(p.played, row)
    if rest != [], do: Process.send_after(self(), {:advance, ref}, 1000)

    {:noreply,
     socket
     |> assign(
       playback: %{p | remaining: rest, played: played},
       mode: if(rest == [], do: :finished, else: :playing)
     )
     |> pulse(row)
     |> paint()}
  end

  def handle_info({:advance, _}, socket), do: {:noreply, socket}

  defp schedule(socket, row) do
    socket = if row, do: pulse(socket, row), else: socket

    if socket.assigns.timer,
      do: socket,
      else: assign(socket, timer: Process.send_after(self(), :paint_flow, 120))
  end

  defp pulse(socket, row),
    do:
      assign(socket,
        pulses: Map.put(socket.assigns.pulses, row.router_id, System.unique_integer([:positive]))
      )

  @impl true
  def handle_event("pause", _, socket) do
    if socket.assigns.mode == :live do
      {:noreply, assign(socket, mode: :paused)}
    else
      {:noreply, socket |> assign(mode: :live, playback: nil, pulses: %{}) |> paint()}
    end
  end

  def handle_event("watch", _, socket) do
    rows = socket.assigns.shown

    if rows == [] do
      {:noreply, socket}
    else
      ref = make_ref()
      send(self(), {:advance, ref})

      {:noreply,
       assign(socket,
         mode: :playing,
         pulses: %{},
         playback: %{
           ref: ref,
           remaining: Enum.reverse(rows),
           played: %{pending: %{}, history: []}
         }
       )}
    end
  end

  defp paint(socket) do
    a = socket.assigns
    state = if a.playback, do: a.playback.played, else: a.flow
    rows = Flow.feed(state)
    by_router = Enum.group_by(state.history, & &1.router_id)
    active = Enum.group_by(Map.values(state.pending), & &1.router_id)

    lanes =
      for {id, route} <- a.routes do
        pending = Map.get(active, id, [])
        history = Map.get(by_router, id, [])
        latest = Enum.max_by(pending, & &1.at, DateTime, fn -> List.first(history) end)
        Map.merge(route, %{id: id, latest: latest, count: length(pending), pulse: a.pulses[id]})
      end

    lanes = Enum.sort_by(lanes, &{&1.name, &1.slug})
    calls = Enum.reject(state.history, &(&1.status == "event"))

    socket =
      socket
      |> assign(
        memory_activity:
          Enum.find(rows, fn r ->
            r.session && r.status == "event" &&
              String.starts_with?(r.model, ["context.", "memory."])
          end),
        handoff: Flow.handoff(rows),
        shown: state.history,
        total: map_size(state.pending),
        calls: length(calls),
        errors: Enum.count(calls, &(&1.status == "error"))
      )

    # Preserve unchanged DOM nodes so active lanes animate independently.
    socket =
      Enum.reduce(lanes, socket, fn lane, s ->
        if a.lanes[lane.id] == lane, do: s, else: stream_insert(s, :lanes, lane)
      end)

    socket = if a.rows == rows, do: socket, else: stream(socket, :feed, rows, reset: true)
    assign(socket, lanes: Map.new(lanes, &{&1.id, &1}), rows: rows)
  end

  defp label("pending"), do: "In flight"
  defp label("error"), do: "Failed"
  defp label("fallback"), do: "Fallback"
  defp label("event"), do: "App event"
  defp label(_), do: "Complete"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-6xl mx-auto space-y-5">
        <.link navigate={~p"/applications/#{@app.id}"} class="text-sm text-primary">
          ← {@app.name} / Overview
        </.link>
        <div class="flex flex-wrap justify-between gap-3 items-center">
          <div>
            <h1 class="text-3xl font-semibold tracking-tight">Live flow</h1>
            <p class="text-sm opacity-65">
              Production traffic · {if @session, do: "One conversation", else: "All conversations"}
            </p>
          </div>
          <div class="flex gap-2">
            <button
              id="flow-watch"
              class="btn btn-sm btn-outline"
              phx-click="watch"
              disabled={@shown == [] or @mode == :playing}
            >
              <.icon name="hero-play" class="size-4" /> Play recent activity
            </button>
            <button id="flow-pause" class="btn btn-sm btn-primary" phx-click="pause">
              {if @mode == :live, do: "Pause", else: "Return to live"}
            </button>
          </div>
        </div>
        <div :if={@session} class="flex flex-wrap gap-4 text-sm">
          <span class="font-mono break-all">{@session}</span>
          <.link
            class="link"
            navigate={~p"/sessions/#{@session}/timeline?#{[application_id: @app.id]}"}
          >
            Open timeline
          </.link>
          <.link class="link" navigate={~p"/applications/#{@app.id}/flow"}>Show all</.link>
        </div>
        <section id="flow-map" data-mode={@mode}>
          <div class="flow-head">
            <strong>
              <span class="flow-led"></span>{%{
                live: "Live",
                paused: "Paused",
                playing: "Playback",
                finished: "Playback ended"
              }[@mode]}
            </strong>
            <span>{@total} in flight</span>
            <span>{@errors} errors in {@calls} recent requests</span>
          </div>
          <div class="flow-stage">
            <div class="flow-source">
              <.icon name="hero-cube-transparent" class="size-7" />
              <b>{@app.name}</b>
              <small>
                {map_size(@routes)} {if map_size(@routes) == 1, do: "route", else: "routes"}
              </small>
            </div>
            <div id="flow-lanes" phx-update="stream">
              <div
                :for={{dom, lane} <- @streams.lanes}
                id={dom}
                class="flow-lane"
                data-status={if lane.latest, do: lane.latest.status, else: "idle"}
              >
                <div class="flow-wire"><i :if={lane.pulse} id={"pulse-in-#{lane.pulse}"}></i></div>
                <div class="flow-node">
                  <span>{if lane.count > 0, do: "#{lane.count} in flight", else: "Route"}</span>
                  <b>{lane.name}</b><small>{lane.slug}</small>
                </div>
                <div class="flow-wire flow-out">
                  <i :if={lane.pulse} id={"pulse-out-#{lane.pulse}"}></i>
                </div>
                <div class="flow-node flow-target">
                  <%= if row=lane.latest do %>
                    <span>{row.provider} · {label(row.status)}</span>
                    <b>{row.model}</b>
                    <small>
                      {if row.latency, do: "#{row.latency} ms · "}<.local_time
                        id={"lane-time-"<>lane.id}
                        datetime={row.at}
                        format="datetime"
                      />
                    </small>
                  <% else %>
                    <span>Configured · Idle</span><b>{lane.configured}</b>
                  <% end %>
                </div>
              </div>
            </div>
          </div>
          <div :if={@memory_activity} id="flow-memory" class="flow-handoff">
            <strong>Latest memory observation</strong>
            <div class="flex flex-wrap gap-3 items-center">
              <span>{@names[@memory_activity.router_id]}</span>
              <.icon name="hero-arrow-right" class="size-4" />
              <b>{@memory_activity.model}</b>
              <.link
                class="link"
                navigate={~p"/sessions/#{@memory_activity.session}/timeline?#{[application_id: @app.id]}" <> "#memory"}
              >
                Inspect memory ↗
              </.link>
            </div>
          </div>
          <div :if={@handoff != []} class="flow-handoff">
            <div class="flex flex-wrap items-center gap-3 justify-between">
              <strong>Latest linked path</strong>
              <.link navigate={
                ~p"/sessions/#{hd(@handoff).session}/timeline?#{[application_id: @app.id]}"
              }>
                Inspect timeline ↗
              </.link>
            </div>
            <div class="flow-chain">
              <div :for={node <- @handoff} class="flow-hop">
                <span>{@names[node.router_id]}</span>
                <b>{node.model}</b>
              </div>
            </div>
          </div>
          <div class="flow-caption">
            <%= if @playback do %>
              Recorded arrivals · One step per second · No provider calls
            <% else %>
              Each lane shows the latest observed destination or event. Pulses group nearby updates.
            <% end %>
          </div>
        </section>
        <div class="flex flex-wrap gap-3 items-baseline justify-between">
          <h2 class="font-semibold text-lg">Activity</h2>
          <span class="text-sm opacity-65">Up to 32 recent entries · Arrows mark recorded links</span>
        </div>
        <div id="flow-feed" phx-update="stream">
          <div id="flow-empty" class="hidden only:block py-8 text-center text-base-content/60">
            {if @ids == [],
              do: "Add a router to see traffic here.",
              else: "Waiting for requests or application events."}
          </div>
          <div :for={{dom, row} <- @streams.feed} id={dom} class="flow-entry">
            <.local_time id={dom<>"-time"} datetime={row.at} format="datetime" />
            <div>
              <span :if={row.origin} class="flow-parent">{@names[row.origin]}       → </span>
              <strong>{@names[row.router_id]}</strong>
              <p>{row.model}</p>
            </div>
            <div>
              <span class={["font-medium", row.status == "error" && "text-error"]}>
                {label(row.status)}
              </span>
              <p :if={row.latency}>{row.latency} ms</p>
            </div>
            <div class="flex flex-wrap gap-3">
              <.link
                :if={row.session && !@session}
                navigate={~p"/applications/#{@app.id}/flow?#{[session_id: row.session]}"}
                title={row.session}
                class="link link-primary"
              >
                Follow {String.slice(row.session, 0, 10)}
              </.link>
              <.link
                :if={
                  row.session && row.status == "event" &&
                    String.starts_with?(row.model, ["context.", "memory."])
                }
                navigate={~p"/sessions/#{row.session}/timeline?#{[application_id: @app.id]}" <> "#memory"}
                class="link link-primary"
              >
                Memory ↗
              </.link>
              <.link :if={row.log_id} navigate={~p"/logs/#{row.log_id}"} class="link">
                Inspect ↗
              </.link>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
