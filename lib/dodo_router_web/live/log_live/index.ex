defmodule DodoRouterWeb.LogLive.Index do
  use DodoRouterWeb, :live_view

  alias DodoRouter.{Applications, Logs, Recordings, Replays}
  alias DodoRouter.Logs.MessageNormalizer
  alias DodoRouter.Logs.PendingLog
  alias DodoRouter.Usage
  alias DodoRouterWeb.LogLive.Search
  alias DodoRouterWeb.{RequestComponents, RequestStream}

  @limit 100
  @ranges %{"1h" => 1, "24h" => 24, "7d" => 168, "30d" => 720}
  @statuses ~w(success fallback error)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Search requests")
     |> assign(:router_ids, MapSet.new())
     |> assign(:window_timer, nil)
     |> assign(:visible_rows, [])
     |> stream(:logs, [])}
  end

  @impl true
  def handle_params(params, _url, socket) do
    scope = socket.assigns.current_scope

    with {:ok, app, routes} <- Applications.resolve(scope, params),
         router = Enum.find(routes, &(&1.id == params["router_id"])),
         true <- params["router_id"] in [nil, ""] or not is_nil(router),
         {:ok, capture} <- capture(scope, router, params["recording_id"]) do
      filter(params, assign(socket, app: app, routers: routes, capture: capture), router)
    else
      _ -> {:noreply, redirect(socket, to: ~p"/applications")}
    end
  end

  defp capture(_, _, nil), do: {:ok, nil}

  defp capture(scope, %{id: router_id}, id) when is_binary(id) do
    case Recordings.get_recording(scope.user, id) do
      %{router_id: ^router_id} = recording -> {:ok, recording}
      _ -> :error
    end
  end

  defp capture(_, _, _), do: :error

  defp clear_filters(app, capture, automated) do
    search = if capture, do: %{"recording_id" => capture.id}, else: %{}
    logs_path(app, capture && capture.router_id, "", "", false, review_filter(search, automated))
  end

  defp review_filter(search, true), do: Map.put(search, "review", "automated")
  defp review_filter(search, false), do: search

  defp filter(params, socket, router) do
    status =
      cond do
        params["status"] in @statuses -> params["status"]
        params["failures"] == "true" -> "issues"
        true -> ""
      end

    automated = params["review"] == "automated"
    search = review_filter(Search.parse(params), automated)
    search = if Search.before(search), do: search, else: Map.delete(search, "before")

    range =
      if search["from"] || search["to"] do
        ""
      else
        case params["range"] do
          nil when status == "issues" -> "24h"
          range when is_map_key(@ranges, range) -> range
          _ -> ""
        end
      end

    router_ids = if router, do: [router.id], else: Enum.map(socket.assigns.routers, & &1.id)
    router_ids = MapSet.new(router_ids)

    live_ids = if search["before"], do: MapSet.new(), else: router_ids

    if connected?(socket) do
      Enum.each(
        MapSet.difference(socket.assigns.router_ids, live_ids),
        &Logs.unsubscribe_from_logs/1
      )

      Enum.each(
        MapSet.difference(live_ids, socket.assigns.router_ids),
        &Logs.subscribe_to_logs/1
      )
    end

    favorites = params["favorites"] == "true"

    {:noreply,
     socket
     |> assign(:automated, automated)
     |> assign(:app_params, Applications.params(socket.assigns.app))
     |> assign(:page_title, if(automated, do: "Choose a request", else: "Search requests"))
     |> assign(:router_ids, live_ids)
     |> assign(:selected_router, router)
     |> assign(:selected_router_id, router && router.id)
     |> assign(:range, range)
     |> assign(:status, status)
     |> assign(:favorites_only, favorites)
     |> assign(:failures_only, status == "issues")
     |> assign(:search, search)
     |> assign(
       :logs_path,
       logs_path(socket.assigns.app, router && router.id, range, status, favorites, search)
     )
     |> assign(:latency_percentiles, router && Logs.latency_percentiles(router))
     |> schedule_window_refresh()
     |> reload_logs()}
  end

  defp logs_path(app, router_id, range, status, favorites, search) do
    # Legacy failures URLs imply the last 24 hours, so the explicit all-time
    # selection needs its own representation on the return trip.
    range =
      case {status, range} do
        {"issues", "24h"} -> nil
        {"issues", ""} -> "all"
        _ -> range
      end

    params =
      [
        application_id: app && app.id,
        router_id: router_id,
        range: range,
        status: status in @statuses && status,
        failures: status == "issues",
        favorites: favorites
      ] ++ Map.to_list(search)

    ~p"/logs?#{Enum.reject(params, fn {_key, value} -> value in [nil, "", false] end)}"
  end

  defp window_start(range) do
    if hours = @ranges[range], do: DateTime.add(DateTime.utc_now(), -hours, :hour)
  end

  defp query_opts(assigns) do
    [
      router_ids: Enum.map(assigns.routers, & &1.id),
      limit: @limit,
      favorites_only: assigns.favorites_only,
      failures_only: assigns.failures_only,
      status: if(assigns.status in @statuses, do: assigns.status),
      from: Search.parse_time(assigns.search["from"]) || window_start(assigns.range)
    ] ++ Search.options(assigns.search)
  end

  defp reload_logs(socket) do
    assigns = socket.assigns
    counted_through = DateTime.utc_now()
    # Incident links are half-open. The context's upper bound is inclusive.
    until =
      case Search.parse_time(assigns.search["to"]) do
        nil -> counted_through
        ending -> DateTime.add(ending, -1, :microsecond)
      end

    opts = Keyword.put(query_opts(assigns), :to, until)

    {logs, count} =
      if router = assigns.selected_router do
        {Logs.list_logs(router, opts), Logs.count_logs(router, opts)}
      else
        user = assigns.current_user
        {Logs.list_logs_for_user(user, opts), Logs.count_logs_for_user(user, opts)}
      end

    persisted = MapSet.new(logs, & &1.request_id)

    pending =
      if assigns.status == "" and !assigns.favorites_only do
        assigns.router_ids
        |> MapSet.to_list()
        |> DodoRouter.Activity.list_pending()
        |> Enum.filter(
          &(matches?(&1, assigns, opts[:from]) and !MapSet.member?(persisted, &1.request_id))
        )
        |> Enum.map(&Map.put(&1, :id, &1.request_id))
      else
        []
      end

    rows = Enum.sort_by(logs ++ pending, & &1.inserted_at, {:desc, DateTime}) |> Enum.take(@limit)
    pending = rows |> Enum.filter(&(&1.status == "pending")) |> Map.new(&{&1.request_id, &1})

    socket
    |> assign(:counted_through, counted_through)
    |> assign(:log_count, count)
    |> assign(:log_shown_count, length(rows) - map_size(pending))
    |> assign(:pending_by_request, pending)
    |> assign(:visible_rows, Enum.map(rows, &{&1.id, &1.inserted_at}))
    |> assign(:failure_breakdown, failure_breakdown(assigns, opts))
    |> assign(:replay_counts, Logs.replay_counts(Enum.map(logs, & &1.id)))
    |> RequestStream.refresh(:logs, Enum.map(assigns.visible_rows, &elem(&1, 0)), rows)
  end

  defp failure_breakdown(%{failures_only: true, selected_router: %{} = router}, opts),
    do: Logs.failure_breakdown(router, opts)

  defp failure_breakdown(_, _), do: []

  defp matches?(log, assigns, since) do
    MapSet.member?(assigns.router_ids, log.router_id) and
      Map.get(log, :traffic_type, "proxy") == "proxy" and
      (!assigns.favorites_only or Map.get(log, :favorite) == true) and
      (is_nil(since) or DateTime.compare(log.inserted_at, since) != :lt) and
      Search.matches?(log, assigns.search) and matches_status?(log.status, assigns.status)
  end

  defp matches_status?(_status, ""), do: true
  defp matches_status?(status, "issues"), do: status in ["error", "fallback"]
  defp matches_status?(status, selected), do: status == selected

  defp schedule_window_refresh(socket) do
    if socket.assigns.window_timer, do: Process.cancel_timer(socket.assigns.window_timer)

    timer =
      if connected?(socket) and socket.assigns.range != "" do
        Process.send_after(self(), :refresh_window, :timer.minutes(1))
      end

    assign(socket, :window_timer, timer)
  end

  @impl true
  def handle_info(:refresh_window, socket) do
    {:noreply, socket |> schedule_window_refresh() |> reload_logs()}
  end

  def handle_info({:log_pending, pending}, socket) do
    pending = Map.put(pending, :id, pending.request_id)

    if matches?(pending, socket.assigns, window_start(socket.assigns.range)) do
      {:noreply, insert_visible(socket, pending)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:log_pending_removed, %{request_id: request_id}}, socket) do
    {:noreply, remove_pending(socket, request_id)}
  end

  def handle_info({:log_pending_update, update}, socket) do
    case socket.assigns.pending_by_request[update.request_id] do
      nil ->
        {:noreply, socket}

      pending ->
        updated = PendingLog.apply_fallback(pending, update)

        {:noreply,
         socket
         |> update(:pending_by_request, &Map.put(&1, pending.request_id, updated))
         |> stream_insert(:logs, updated)}
    end
  end

  def handle_info({:log_created, log}, socket) do
    opts = query_opts(socket.assigns)
    socket = remove_pending(socket, log.request_id)

    cond do
      !matches?(log, socket.assigns, opts[:from]) or
          List.keymember?(socket.assigns.visible_rows, log.id, 0) ->
        {:noreply, socket}

      DateTime.compare(log.inserted_at, socket.assigns.counted_through) != :gt ->
        # A delayed delivery can already be in the total and outside the
        # visible page. Reconcile with storage for these out-of-order events.
        {:noreply, reload_logs(socket)}

      true ->
        {:noreply,
         socket
         |> assign(:counted_through, log.inserted_at)
         |> update(:log_count, &(&1 + 1))
         |> assign(:failure_breakdown, failure_breakdown(socket.assigns, opts))
         |> insert_visible(log)}
    end
  end

  defp remove_pending(socket, request_id) do
    case Map.pop(socket.assigns.pending_by_request, request_id) do
      {nil, _} ->
        socket

      {pending, remaining} ->
        socket
        |> assign(:pending_by_request, remaining)
        |> update(:visible_rows, &List.keydelete(&1, request_id, 0))
        |> stream_delete(:logs, pending)
    end
  end

  # Keep only IDs and sort timestamps for completed rows. The stream holds
  # the rendered bodies in the client, and late completions still sort into
  # the same position as a fresh query.
  defp insert_visible(socket, row) do
    existing = socket.assigns.visible_rows

    index =
      Enum.find_index(existing, fn {_id, time} ->
        DateTime.compare(row.inserted_at, time) != :lt
      end) || length(existing)

    if index < @limit and !List.keymember?(existing, row.id, 0) do
      rows = existing |> List.insert_at(index, {row.id, row.inserted_at}) |> Enum.take(@limit)
      ids = Enum.map(rows, &elem(&1, 0))
      pending = Map.take(socket.assigns.pending_by_request, ids)
      pending = if row.status == "pending", do: Map.put(pending, row.id, row), else: pending

      socket
      |> assign(:visible_rows, rows)
      |> assign(:pending_by_request, pending)
      |> assign(:log_shown_count, length(rows) - map_size(pending))
      |> stream_insert(:logs, row, at: index, limit: @limit)
    else
      socket
    end
  end

  @impl true
  def handle_event("select_router", %{"router_id" => id}, socket) do
    a = socket.assigns

    {:noreply,
     push_patch(socket,
       to:
         logs_path(a.app, id, a.range, a.status, a.favorites_only, Map.delete(a.search, "before"))
     )}
  end

  def handle_event("filter_logs", %{"filters" => params}, socket) do
    a = socket.assigns
    range = Map.get(params, "range", a.range)
    status = Map.get(params, "status", a.status)
    router = Map.get(params, "router_id", a.selected_router_id)
    favorites = Map.get(params, "favorites", to_string(a.favorites_only)) == "true"

    search =
      a.search
      |> Map.merge(params)
      |> Map.delete("before")
      |> Search.parse()
      |> review_filter(a.automated)

    search = if range == a.range, do: search, else: Map.drop(search, ~w(from to))
    {:noreply, push_patch(socket, to: logs_path(a.app, router, range, status, favorites, search))}
  end

  def handle_event("toggle_favorite", %{"id" => id}, socket) do
    case Logs.toggle_favorite(socket.assigns.current_user, id) do
      {:ok, _log} -> {:noreply, reload_logs(socket)}
      _error -> {:noreply, socket}
    end
  end

  defp page_path(a, cursor) do
    logs_path(
      a.app,
      a.selected_router_id,
      a.range,
      a.status,
      a.favorites_only,
      Map.put(a.search, "before", cursor)
    )
  end

  @impl true
  def render(assigns) do
    in_flight = map_size(assigns.pending_by_request)

    last =
      Enum.find(Enum.reverse(assigns.visible_rows), fn {id, _} ->
        !Map.has_key?(assigns.pending_by_request, id)
      end)

    older =
      cond do
        assigns.log_count <= assigns.log_shown_count -> nil
        last -> page_path(assigns, Search.cursor(last))
        true -> page_path(assigns, Search.cursor(List.last(assigns.visible_rows)))
      end

    assigns =
      assigns
      |> assign(:in_flight, in_flight)
      |> assign(:older, older)
      |> assign(:newest, page_path(assigns, nil))
      |> assign(:count_label, if(in_flight > 0, do: "completed request", else: "request"))
      |> assign(
        :filters_form,
        to_form(
          Map.merge(assigns.search, %{
            "router_id" => assigns.selected_router_id || "",
            "range" => assigns.range,
            "status" => assigns.status,
            "favorites" => assigns.favorites_only
          }),
          as: :filters
        )
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <section id="request-logs" class="min-w-0" aria-labelledby="logs-title">
        <header class="mb-5 flex flex-wrap items-baseline gap-x-3 gap-y-1">
          <.link
            :if={!@capture && !@automated}
            navigate={
              if @app, do: ~p"/applications/#{@app.id}/conversations", else: ~p"/conversations"
            }
            class="text-sm text-primary"
          >
            ← Conversations
          </.link>
          <.link
            :if={@capture && !@automated}
            navigate={
              if @app,
                do: ~p"/applications/#{@app.id}/collections?filter=captures",
                else: ~p"/recordings?router_id=#{@selected_router.id}"
            }
            class="text-sm text-primary"
          >
            ← Captures
          </.link>
          <.link
            :if={@automated}
            id="automated-review-back"
            navigate={DodoRouterWeb.EvalLive.Context.history(@app_params)}
            class="text-sm text-primary"
          >
            ← Experiments
          </.link>
          <h1 id="logs-title" class="text-2xl font-semibold tracking-tight">{@page_title}</h1>
          <span id="logs-count" class="text-sm tabular-nums text-base-content/65">
            <%= if @log_count > @log_shown_count do %>
              showing {@log_shown_count} of {pluralize(@log_count, @count_label)}
            <% else %>
              {pluralize(@log_count, @count_label)}
            <% end %>
            <span :if={@in_flight > 0} id="logs-in-flight">· {@in_flight} in flight</span>
          </span>
          <details class="ml-auto text-xs text-base-content/70" id="investigation-help">
            <summary class="cursor-pointer">Shortcuts <kbd class="kbd kbd-xs">?</kbd></summary>
            <p class="mt-1">J / K move · Enter open · T trace · C copy ID · F find · Esc back</p>
          </details>
          <span id="request-copy-result" class="text-xs"></span>
        </header>
        <div
          :if={@automated}
          class="mb-5 flex gap-3 rounded-xl border border-primary/15 bg-primary/5 p-4 text-sm"
        >
          <.icon name="hero-beaker" class="size-5 shrink-0 text-primary" />
          <div>
            <p class="font-semibold">Automated review</p>
            <p class="mt-1 text-base-content/70">
              Choose a saved text request. Next, pick the models to compare and tell a judge model how to score each answer. Selecting a request is free.
            </p>
          </div>
        </div>
        <div
          :if={@capture}
          id="capture-context"
          class="mb-4 flex flex-wrap items-center gap-3 rounded-xl bg-base-100 p-4"
        >
          <div class="grow min-w-0">
            <p class="font-semibold break-all">{@capture.name || @capture.id}</p>
            <p class="text-sm text-base-content/65">
              {@selected_router.name} · Started
              <.local_time id="capture-start" datetime={@capture.started_at} format="datetime" />
            </p>
          </div>
          <.link
            id="capture-comparison"
            navigate={
              ~p"/routers/#{@selected_router.id}/recordings/#{@capture.id}/evals/new?#{@app_params}"
            }
            class="btn btn-outline btn-sm"
          >
            Score responses
          </.link>
        </div>
        <div :if={@search["from"] || @search["to"]} class="mb-3 text-sm">
          Incident window · {@search["from"] || "Start"} – {@search["to"] || "Now"}
          <.link patch={clear_filters(@app, @capture, @automated)} class="link ml-2">
            Clear filters
          </.link>
        </div>

        <.form
          for={@filters_form}
          id="logs-filters"
          phx-change="filter_logs"
          phx-submit="filter_logs"
          class="logs-filters mb-5"
        >
          <.input
            disabled={!is_nil(@capture)}
            field={@filters_form[:router_id]}
            type="select"
            label="Route"
            options={[{"All routes", ""} | Enum.map(@routers, &{&1.name, &1.id})]}
            class="select select-sm w-full"
          />
          <.input
            field={@filters_form[:range]}
            type="select"
            label="Time range"
            options={[
              {if(@search["from"] || @search["to"], do: "Incident window", else: "All time"), ""},
              {"Last hour", "1h"},
              {"Last 24 hours", "24h"},
              {"Last 7 days", "7d"},
              {"Last 30 days", "30d"}
            ]}
            class="select select-sm w-full"
          />
          <.input
            field={@filters_form[:status]}
            type="select"
            label="Status"
            options={[
              {"All statuses", ""},
              {"Served directly", "success"},
              {"Recovered by fallback", "fallback"},
              {"Failed", "error"},
              {"Failed or recovered", "issues"}
            ]}
            class="select select-sm w-full"
          />
          <.input
            field={@filters_form[:favorites]}
            type="checkbox"
            label="Favorites only"
            class="checkbox checkbox-sm"
          />
          <.input
            :for={
              {key, label} <- [
                request_id: "Request ID",
                session_id: "Session ID",
                provider: "Provider",
                model: "Model"
              ]
            }
            type="search"
            field={@filters_form[key]}
            label={label}
            placeholder="Exact match"
            class="input input-sm w-full"
            phx-debounce="400"
          />
        </.form>

        <div
          :if={@status == "issues" and @failure_breakdown != []}
          id="failure-breakdown"
          class="mb-4 flex flex-wrap items-center gap-2 text-xs"
        >
          <span class="font-medium text-base-content/70">
            By provider · {breakdown_range(@range)}
          </span>
          <span
            :for={row <- @failure_breakdown}
            class="max-w-full break-words rounded-md border border-base-300 bg-base-100 px-2 py-1"
          >
            {pluralize(row.count, row.status)} on {row.provider}/{row.model}
          </span>
        </div>

        <div class="overflow-hidden rounded-xl border border-base-300 bg-base-100">
          <table
            id="request-table"
            role="table"
            class="w-full table-fixed border-collapse text-left text-sm"
          >
            <caption class="sr-only">Request logs, newest first</caption>
            <thead class="bg-base-200/75 text-xs font-medium text-base-content/65">
              <tr>
                <th scope="col" class="pl-4 pr-2 py-2.5">Request</th>
                <th scope="col" class="w-24 px-2">Status</th>
                <th scope="col" class="w-[23%] px-2">Provider / Model</th>
                <th scope="col" class="w-28 px-2">Time</th>
                <th scope="col" class="w-20 px-2" title={latency_baseline_title(@latency_percentiles)}>
                  Latency
                </th>
                <th scope="col" class="w-20 px-2">Tokens</th>
                <th scope="col" class="w-12"><span class="sr-only">Favorite</span></th>
              </tr>
            </thead>
            <tbody id="logs" role="rowgroup" phx-update="stream" class="divide-y divide-base-300">
              <.request_row
                :for={{dom_id, log} <- @streams.logs}
                id={dom_id}
                log={log}
                show_router={!@selected_router}
                logs_path={@logs_path}
                automated={@automated}
                app_params={@app_params}
                latency_percentiles={@latency_percentiles}
                replay_count={Map.get(@replay_counts, log.id)}
              />
            </tbody>
          </table>
          <div :if={@visible_rows == []} id="logs-empty" class="px-4 py-12 text-center">
            <.icon name="hero-queue-list" class="mb-2 size-7 text-base-content/45" />
            <%= if @logs_path == ~p"/logs" do %>
              <p class="font-semibold">No requests yet</p>
              <p class="mt-1 text-sm text-base-content/65">
                Send a request to see how your router handled it.
              </p>
              <.link navigate={~p"/routers"} class="btn btn-sm btn-ghost mt-3">View routers</.link>
            <% else %>
              <p class="font-semibold">No requests match these filters</p>
              <.link
                id="logs-clear-filters"
                patch={clear_filters(@app, @capture, @automated)}
                class="btn btn-sm btn-ghost mt-2"
              >
                Clear filters
              </.link>
            <% end %>
          </div>
        </div>
        <nav class="flex justify-center gap-3 mt-5">
          <.link :if={@search["before"]} id="logs-newest" patch={@newest} class="btn btn-sm">
            Newest requests
          </.link>
          <.link :if={@older} id="logs-older" patch={@older} class="btn btn-sm">Older requests</.link>
        </nav>
      </section>
    </Layouts.app>
    """
  end

  defp exclusion(nil), do: nil
  defp exclusion(:speech_synthesis), do: "Speech synthesis"
  defp exclusion(:realtime_session), do: "Live voice session"
  defp exclusion(:truncated), do: "Incomplete prompt"
  defp exclusion(_), do: "No replayable messages"

  defp request_row(assigns) do
    log = assigns.log
    preview = message_preview(log)
    pending = log.status == "pending"

    assigns =
      assign(assigns,
        title:
          preview || if(pending, do: "Request in progress", else: call_type_name(log.call_type)),
        call_type: preview && log.call_type && call_type_name(log.call_type),
        pending: pending,
        blocked: if(assigns.automated and !pending, do: exclusion(Replays.replay_blocker(log))),
        cause: Search.failure(log),
        router: if(assigns.show_router, do: Map.get(log, :router)),
        steps: Map.get(log, :attempted_steps) || [],
        latency: Map.get(log, :latency_ms),
        tokens: Map.get(log, :total_tokens),
        cached: if((Map.get(log, :cache_read_tokens) || 0) > 0, do: cache_pct(log))
      )

    ~H"""
    <tr
      id={@id}
      role="row"
      data-status={@log.status}
      data-request-id={@log.request_id}
      class="request-row transition-colors hover:bg-base-200/50 focus-within:bg-base-200/50"
    >
      <td class="request-identity min-w-0 py-3 pl-4 pr-2">
        <.link
          :if={!@pending}
          id={"#{@id}-open"}
          navigate={RequestComponents.detail_path(@log, @logs_path)}
          class="request-open flex w-fit max-w-full items-center gap-1 rounded-sm font-medium text-base-content hover:text-primary hover:underline focus-visible:outline-2 focus-visible:outline-primary"
          aria-label={"#{if @log.status in ["error", "fallback"], do: "Open trace for", else: "Open"} request #{@log.request_id}: #{@title}"}
        >
          <span class="request-title truncate">{@title}</span>
          <.icon name="hero-chevron-right" class="size-3 shrink-0 text-base-content/55" />
        </.link>
        <span :if={@pending} class="block truncate font-medium">{@title}</span>
        <p :if={@cause != ""} class="text-xs font-medium mt-1">{@cause}</p>
        <div class="mt-1 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-base-content/65">
          <code title={@log.request_id}>{String.slice(@log.request_id, 0, 8)}</code>
          <.link
            :if={is_struct(@router, DodoRouter.Routers.Router)}
            navigate={~p"/routers/#{@router}"}
            class="max-w-full truncate hover:text-primary hover:underline"
          >
            {@router.name}
          </.link>
          <span :if={@call_type}>{@call_type}</span>
          <span :if={@blocked}>{@blocked} · unavailable for review</span>
          <.link
            :if={@automated && !@blocked && !@pending}
            id={"score-#{@log.id}"}
            class="btn btn-xs btn-soft btn-primary"
            navigate={~p"/logs/#{@log.id}/evals/new?#{Map.put(@app_params, "return_to", @logs_path)}"}
          >
            Use request <.icon name="hero-arrow-right" class="size-3" />
          </.link>
        </div>
      </td>
      <td class="request-status px-2 py-3">
        <span class={[
          "inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-xs font-medium text-base-content",
          @log.status == "success" && "bg-success/10",
          @log.status == "fallback" && "bg-warning/15",
          @log.status == "error" && "bg-error/10",
          @pending && "bg-info/10"
        ]}>
          <span
            aria-hidden="true"
            class={[
              "size-1.5 shrink-0 rounded-full",
              @log.status == "success" && "bg-success",
              @log.status == "fallback" && "bg-warning",
              @log.status == "error" && "bg-error",
              @pending && "bg-info motion-safe:animate-pulse"
            ]}
          />
          {RequestComponents.status_label(@log.status)}
        </span>
        <span
          :if={Map.get(@log, :replayed_from_id)}
          class="badge badge-ghost badge-xs mt-1"
          title={replay_badge_title(@log)}
        >
          <.icon name="hero-arrow-path" class="size-3" />{replay_badge_label(@log)}
        </span>
        <span
          :if={@replay_count}
          class="badge badge-ghost badge-xs mt-1"
          title={"Has #{pluralize(@replay_count, "replay")}"}
        >
          <.icon name="hero-arrow-path" class="size-3" />{@replay_count}
        </span>
      </td>
      <td class="request-provider min-w-0 px-2 py-3">
        <div class="flex min-w-0 items-center gap-1.5">
          <.provider_logo
            :if={@log.final_provider}
            slug={normalize_slug(@log.final_provider)}
            class="size-3.5 shrink-0"
          />
          <span class="request-model truncate font-medium" title={@log.final_model}>
            {@log.final_model || "—"}
          </span>
        </div>
        <div class="mt-0.5 flex flex-wrap items-center gap-x-1 break-all text-xs text-base-content/65">
          <%= if length(@steps) > 1 do %>
            <span :for={{step, idx} <- Enum.with_index(@steps)} class="inline-flex gap-1">
              <span :if={idx > 0} aria-hidden="true">→</span>
              <span class={[step["status"] == "error" && "line-through"]}>{step["provider"]}</span>
            </span>
          <% else %>
            {@log.final_provider}
          <% end %>
        </div>
      </td>
      <td class="request-time px-2 py-3 text-xs tabular-nums text-base-content/70">
        <.local_time id={"#{@id}-time"} datetime={@log.inserted_at} format="datetime" />
      </td>
      <td
        class="request-latency px-2 py-3 text-xs tabular-nums"
        title={latency_baseline_title(@latency_percentiles)}
        data-latency-band={latency_band(@latency, @latency_percentiles)}
      >
        <span class={[latency_band_class(@latency, @latency_percentiles), "font-medium"]}>
          {if @latency, do: format_ms(@latency), else: "—"}
        </span>
        <span class="request-mobile-only"> latency</span>
        <span
          :if={latency_band(@latency, @latency_percentiles) == "slow"}
          class="block text-[11px] text-base-content/65"
        >
          over p95
        </span>
      </td>
      <td class="request-usage px-2 py-3 text-xs tabular-nums text-base-content/70">
        {if @tokens, do: @tokens, else: "—"}<span class="request-mobile-only"> tokens</span>
        <span :if={@cached && @cached != ""} class="block text-[11px]">{@cached} cached</span>
      </td>
      <td class="request-save pr-2 text-right">
        <button
          :if={!@pending}
          type="button"
          id={"#{@id}-favorite"}
          phx-click="toggle_favorite"
          phx-value-id={@log.id}
          aria-pressed={to_string(!!Map.get(@log, :favorite))}
          aria-label={"Favorite request #{@log.request_id}"}
          title={if Map.get(@log, :favorite), do: "Remove from favorites", else: "Add to favorites"}
          class={["btn btn-ghost btn-square size-10", Map.get(@log, :favorite) && "text-warning"]}
        >
          <.icon
            name={if Map.get(@log, :favorite), do: "hero-star-solid", else: "hero-star"}
            class="size-4"
          />
        </button>
      </td>
    </tr>
    """
  end

  defp breakdown_range(""), do: "all time"
  defp breakdown_range(range), do: "last #{range}"

  # Bare "340ms" doesn't say whether that's normal — banding it against the
  # router's own p50/p95 makes an outlier visible without leaving the page.
  defp latency_band(latency_ms, percentiles) do
    with true <- is_integer(latency_ms) or is_float(latency_ms),
         %{p50: p50, p95: p95} <- percentiles,
         true <- is_number(p50) and is_number(p95) do
      cond do
        latency_ms > p95 -> "slow"
        latency_ms > p50 -> "elevated"
        true -> "normal"
      end
    else
      _ -> nil
    end
  end

  defp latency_band_class(latency_ms, percentiles) do
    case latency_band(latency_ms, percentiles) do
      "slow" -> "text-error"
      "elevated" -> "text-warning"
      _ -> "text-base-content/75"
    end
  end

  defp latency_baseline_title(nil), do: "No latency baseline available for this view"

  defp latency_baseline_title(%{p50: p50, p95: p95}) when is_number(p50) and is_number(p95) do
    "Colored against this router's p50 #{round(p50)}ms / p95 #{round(p95)}ms (last 24h)"
  end

  defp latency_baseline_title(_), do: "Not enough data yet for a latency baseline"

  defp replay_badge_label(log) do
    case Map.get(log, :replay_from_index) do
      index when is_integer(index) -> "rerun · ##{index + 1}"
      _other -> "rerun"
    end
  end

  defp replay_badge_title(log) do
    case Map.get(log, :replay_from_index) do
      index when is_integer(index) -> "Replay of another log — from message #{index + 1}"
      _other -> "Replay of another log (full thread)"
    end
  end

  defp message_preview(log) do
    if is_nil(Map.get(log, :request_body)) do
      nil
    else
      {messages, _} = MessageNormalizer.parse_request_body(log.request_body)

      messages
      |> Enum.reverse()
      |> Enum.find(fn msg ->
        msg.role in ~w(user assistant)
      end)
      |> case do
        nil -> nil
        %{content: content} when is_binary(content) and content != "" -> truncate_preview(content)
        %{reasoning_content: rc} when is_binary(rc) and rc != "" -> truncate_preview(rc)
        _ -> nil
      end
    end
  end

  defp truncate_preview(nil), do: ""

  defp truncate_preview(content) do
    if String.length(content) > 80 do
      String.slice(content, 0, 80) <> "..."
    else
      content
    end
  end

  defp cache_pct(log) do
    case Usage.cache_hit_pct(log.prompt_tokens, log.cache_read_tokens, log.cache_write_tokens, 0) do
      nil -> ""
      pct -> "#{trunc(pct)}%"
    end
  end
end
