defmodule DodoRouterWeb.DashboardLive do
  use DodoRouterWeb, :live_view

  alias DodoRouter.{Routers, Logs, Monitoring}
  alias DodoRouterWeb.MonitorComponents
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouterWeb.Components.Charts
  alias DodoRouterWeb.{RequestComponents, RequestStream}

  @refresh_interval_ms 5_000
  # Time-range presets: window in hours + bucket size for the time series
  @ranges %{
    "1h" => %{hours: 1, bucket: :minute, label: "1h"},
    "24h" => %{hours: 24, bucket: :hour, label: "24h"},
    "7d" => %{hours: 7 * 24, bucket: :day, label: "7d"},
    "30d" => %{hours: 30 * 24, bucket: :day, label: "30d"}
  }
  @range_order ~w(1h 24h 7d 30d)
  @default_range "24h"

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Dashboard")
      |> assign(:routers, Routers.list_routers(socket.assigns.current_scope.user))
      |> assign(:spend_view, "chart")
      |> assign(:cost_basis, "actual")
      |> assign(:outliers, nil)
      |> assign(:recent_request_ids, [])
      |> stream(:recent_requests, [])
      |> assign(:end_user_lookup, to_form(%{"end_user_id" => ""}, as: :lookup))
      |> stream_configure(:end_user_spend,
        dom_id: fn row ->
          case row.end_user_id do
            nil -> "end-user-unattributed"
            id -> "end-user-id-" <> Base.url_encode64(id, padding: false)
          end
        end
      )
      |> assign(:stats, nil)

    if connected?(socket) do
      schedule_refresh()
    end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    fleet = params["router_id"] == "all" and socket.assigns.routers != []
    router = unless fleet, do: find_selected_router(socket.assigns.routers, params["router_id"])

    socket =
      socket
      |> assign(:fleet, fleet)
      |> assign(:outliers, nil)
      |> assign(:selected_router, router)
      |> assign(:range, valid_range(params["range"]))
      |> assign(
        :router_form,
        to_form(%{"router_id" => if(fleet, do: "all", else: router && router.id)})
      )

    {:noreply, load_stats(socket)}
  end

  @impl true
  def handle_event("select_router", %{"router_id" => router_id}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/dashboard?router_id=#{router_id}&range=#{socket.assigns.range}")}
  end

  def handle_event("select_range", %{"range" => range}, socket) do
    params = %{range: valid_range(range)}

    params = Map.put(params, :router_id, socket.assigns.router_form[:router_id].value)

    {:noreply, push_patch(socket, to: ~p"/dashboard?#{params}")}
  end

  def handle_event("inspect_costs", _, socket) do
    a = socket.assigns

    if a.selected_router && a.stats.total_requests > 0 do
      result =
        Monitoring.Outliers.inspect_window(
          a.current_scope,
          a.selected_router,
          a.since,
          a.until,
          a.cost_basis
        )

      {:noreply, assign(socket, :outliers, result)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_costs", _, socket), do: {:noreply, assign(socket, :outliers, nil)}

  def handle_event("spend_view", %{"view" => view}, socket) when view in ~w(chart table) do
    {:noreply, assign(socket, :spend_view, view)}
  end

  def handle_event("cost_basis", %{"basis" => basis}, socket) when basis in ~w(actual list) do
    socket = assign(socket, cost_basis: basis, outliers: nil)

    socket =
      if socket.assigns.selected_router, do: load_stats(socket), else: socket

    {:noreply, socket}
  end

  def handle_event("find_end_user", _, %{assigns: %{selected_router: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("find_end_user", %{"lookup" => %{"end_user_id" => id}}, socket)
      when is_binary(id) do
    socket =
      socket
      |> assign(:end_user_lookup, to_form(%{"end_user_id" => String.trim(id)}, as: :lookup))
      |> load_end_user_spend()

    {:noreply, socket}
  end

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()

    {:noreply, load_stats(socket)}
  end

  defp schedule_refresh do
    Process.send_after(self(), :refresh, @refresh_interval_ms)
  end

  defp valid_range(range) when is_map_key(@ranges, range), do: range
  defp valid_range(_), do: @default_range

  defp find_selected_router(routers, router_id) when is_binary(router_id) do
    Enum.find(routers, &(&1.id == router_id)) || List.first(routers)
  end

  defp find_selected_router(routers, _router_id) do
    List.first(routers)
  end

  defp load_stats(%{assigns: %{routers: []}} = socket), do: socket

  defp load_stats(socket) do
    router = socket.assigns.selected_router
    %{hours: hours, bucket: bucket} = @ranges[socket.assigns.range]
    routers = if socket.assigns.fleet, do: socket.assigns.routers, else: [router]

    snapshot =
      Monitoring.snapshot(socket.assigns.current_scope, routers, hours,
        include_models: !socket.assigns.fleet
      )

    socket =
      socket
      |> assign(:incidents?, snapshot.incidents != [])
      |> stream(:incidents, snapshot.incidents,
        reset: true,
        dom_id: &"episode-#{&1.router_id}-#{DateTime.to_unix(&1.first, :microsecond)}"
      )

    if socket.assigns.fleet do
      socket
      |> assign(:affected, Enum.count(snapshot.rows, &(&1.health in [:failed, :slow, :quiet])))
      |> assign(:total, length(snapshot.rows))
      |> stream(:fleet, snapshot.rows, reset: true)
    else
      [row] = snapshot.rows

      socket =
        if has_list_pricing?(row.current) || socket.assigns.cost_basis == "actual",
          do: socket,
          else: assign(socket, cost_basis: "actual", outliers: nil)

      socket =
        socket
        |> assign(:health, row)
        |> assign(:analysis, Monitoring.Spend.explain(snapshot, socket.assigns.cost_basis))
        |> assign(:cache_rate, cache_rate(row.current, snapshot.models, true))
        |> assign(:previous_cache_rate, cache_rate(row.prior, snapshot.models, false))
        |> assign(:stats, row.current)
        |> assign(:prev_stats, row.prior)
        |> assign(:latency_percentiles, row.current)
        |> assign(:prev_latency_percentiles, row.prior)
        |> assign(
          :spend_by_model,
          Enum.filter(snapshot.models, &(&1.current and not is_nil(&1.model)))
        )
        |> assign(:drivers, Monitoring.drivers(snapshot.models, socket.assigns.cost_basis))
        |> assign(:since, snapshot.since)
        |> assign(:until, snapshot.until)

      if row.current.total_requests > 0,
        do: load_activity(socket, router, hours, bucket),
        else: socket
    end
  end

  defp load_activity(socket, router, hours, bucket) do
    basis = socket.assigns.cost_basis
    timeseries = Logs.timeseries(router, hours: hours, bucket: bucket)
    spend_ts = Logs.spend_timeseries(router, hours: hours, bucket: bucket)
    latency_ts = Logs.latency_timeseries(router, hours: hours, bucket: bucket)
    by_provider = Logs.stats_by_provider(router, hours: hours)

    provider_colors = provider_color_map(spend_ts.series, by_provider)

    recent =
      Logs.list_logs(router, from: DateTime.add(DateTime.utc_now(), -hours, :hour), limit: 4)

    socket
    |> assign(
      :stats_by_provider,
      Enum.sort_by(by_provider, &decimal_float(total_cost(&1, basis)), :desc)
    )
    |> assign_recent_sessions(router, hours)
    |> load_end_user_spend()
    |> assign(:bucket_labels, Enum.map(timeseries, &bucket_label(&1.bucket, bucket)))
    |> assign(:timeseries, timeseries)
    |> assign(:spend_series, spend_chart_series(spend_ts, provider_colors, basis))
    |> assign(:spend_buckets, spend_ts.buckets)
    |> assign(:latency_series, latency_chart_series(latency_ts))
    |> assign(:provider_colors, provider_colors)
    |> assign(:selected_router_steps, Routers.list_routing_steps(router))
    |> RequestStream.refresh(:recent_requests, socket.assigns.recent_request_ids, recent)
    |> assign(:recent_request_ids, Enum.map(recent, & &1.id))
  end

  defp load_end_user_spend(socket) do
    id = socket.assigns.end_user_lookup[:end_user_id].value

    rows =
      Logs.spend_by_end_user(socket.assigns.selected_router,
        hours: @ranges[socket.assigns.range].hours,
        basis: socket.assigns.cost_basis,
        limit: 10,
        end_user_id: if(id != "", do: id)
      )

    socket
    |> assign(:end_user_spend_empty?, rows == [])
    |> stream(:end_user_spend, rows, reset: true)
  end

  defp assign_recent_sessions(socket, router, hours) do
    sessions = Logs.list_sessions(router, hours: hours, limit: 6)

    # The config hint only makes sense when the router has never seen a
    # session, not merely when the selected range is quiet.
    has_ever = sessions != [] or Logs.list_sessions(router, limit: 1) != []

    socket
    |> assign(:recent_sessions, sessions)
    |> assign(:sessions_configured, has_ever)
  end

  # Colors follow the provider (alphabetical slot assignment), so a provider
  # keeps its hue across refreshes, range changes, and both spend charts.
  defp provider_color_map(spend_series, by_provider) do
    (Enum.map(spend_series, & &1.provider) ++ Enum.map(by_provider, & &1.provider))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.with_index()
    |> Map.new(fn {provider, idx} -> {provider, Charts.series_color(idx)} end)
  end

  defp spend_chart_series(%{series: series}, provider_colors, basis) do
    series
    |> Enum.map(fn s ->
      values = if basis == "list", do: s.list_values, else: s.values

      %{
        name: s.provider,
        color: provider_colors[s.provider],
        values: Enum.map(values, &decimal_float/1)
      }
    end)
    |> fold_series_overflow()
  end

  # Cost of an aggregate row (provider, session) under the selected basis:
  # actual marginal spend, or what the same tokens would cost at
  # pay-as-you-go list prices (plan traffic differs).
  defp total_cost(row, "list"), do: row.total_list_cost_usd
  defp total_cost(row, _), do: row.total_cost_usd

  defp row_cost(row, "list"), do: row.list_cost_usd
  defp row_cost(row, _), do: row.cost_usd

  defp bucket_cost(bucket_row, "list"), do: bucket_row.list_cost_usd
  defp bucket_cost(bucket_row, _), do: bucket_row.cost_usd

  defp stats_cost(stats, "list"), do: stats.total_list_cost_usd
  defp stats_cost(stats, _), do: stats.total_cost_usd

  # Offer the Actual/List toggle only when list pricing is recorded at all.
  defp has_list_pricing?(stats), do: decimal_float(stats.total_list_cost_usd) > 0

  defp plan_savings(stats) do
    decimal_float(stats.total_list_cost_usd) - decimal_float(stats.total_cost_usd)
  end

  # Never more than 8 hues: past that, the smallest series fold into "Other".
  defp fold_series_overflow(series) when length(series) <= 8, do: series

  defp fold_series_overflow(series) do
    {kept, folded} =
      series
      |> Enum.sort_by(fn s -> -Enum.sum(s.values) end)
      |> Enum.split(7)

    other_values =
      folded
      |> Enum.map(& &1.values)
      |> Enum.zip_with(&Enum.sum/1)

    kept = Enum.sort_by(kept, & &1.name)
    kept ++ [%{name: "Other", color: "var(--viz-other)", values: other_values}]
  end

  defp latency_chart_series(latency_ts) do
    [
      %{name: "p50", color: "var(--viz-ord-lo)", values: Enum.map(latency_ts, & &1.p50)},
      %{name: "p95", color: "var(--viz-ord-hi)", values: Enum.map(latency_ts, & &1.p95)}
    ]
  end

  defp status_series(timeseries) do
    [
      %{
        name: "Success",
        color: "var(--color-success)",
        values: Enum.map(timeseries, & &1.success)
      },
      %{
        name: "Fallback",
        color: "var(--color-warning)",
        values: Enum.map(timeseries, & &1.fallback)
      },
      %{name: "Error", color: "var(--color-error)", values: Enum.map(timeseries, & &1.error)}
    ]
  end

  defp bucket_label(dt, :day), do: Calendar.strftime(dt, "%b %d")
  defp bucket_label(dt, _), do: Calendar.strftime(dt, "%H:%M")

  defp decimal_float(nil), do: 0.0
  defp decimal_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_float(v) when is_number(v), do: v / 1

  defp range_subtitle("1h"), do: "Last 60 minutes"
  defp range_subtitle("24h"), do: "Last 24 hours"
  defp range_subtitle("7d"), do: "Last 7 days"
  defp range_subtitle("30d"), do: "Last 30 days"

  defp window_phrase("1h"), do: "the last hour"
  defp window_phrase(range), do: "the " <> String.downcase(range_subtitle(range))

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :range_order, @range_order)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="router-overview" class="min-w-0">
        <header class="mb-5 flex flex-wrap items-end justify-between gap-x-6 gap-y-3">
          <div class="min-w-0">
            <h1 class="text-2xl font-semibold tracking-tight text-base-content sm:text-3xl">
              {if @fleet, do: "All routers", else: "Router overview"}
            </h1>
            <p
              :if={@routers != []}
              class="mt-1 flex items-center gap-1.5 text-xs text-base-content/65"
            >
              <.icon name="hero-arrow-path" class="size-3.5" /> Updates every 5 seconds
            </p>
          </div>
          <div
            :if={@routers != []}
            class="flex w-full min-w-0 flex-wrap items-end gap-x-4 gap-y-2 sm:w-auto"
          >
            <.form
              for={@router_form}
              id="dashboard-router-form"
              phx-change="select_router"
              class="min-w-0 w-full sm:w-56 [&_.fieldset]:mb-0 [&_.fieldset]:min-w-0 [&_.label]:text-xs [&_.label]:font-medium [&_.label]:text-base-content/70"
            >
              <.input
                type="select"
                field={@router_form[:router_id]}
                id="dashboard-router"
                label="Router"
                options={[{"All routers", "all"} | Enum.map(@routers, &{&1.name, &1.id})]}
                class="select min-h-11 w-full min-w-0 rounded-lg border-base-300 bg-base-100 text-sm font-medium focus-visible:outline-2 focus-visible:outline-primary"
              />
            </.form>
            <div class="min-w-0">
              <span
                id="dashboard-window-label"
                class="mb-1 block text-xs font-medium text-base-content/70"
              >
                Time window
              </span>
              <div
                id="range-picker"
                role="group"
                aria-labelledby="dashboard-window-label"
                class="inline-flex rounded-lg border border-base-300 bg-base-100 p-0.5"
              >
                <button
                  :for={range <- @range_order}
                  type="button"
                  phx-click="select_range"
                  phx-value-range={range}
                  aria-label={range_subtitle(range)}
                  aria-pressed={to_string(@range == range)}
                  class={[
                    "min-h-10 min-w-11 rounded-md px-2 text-sm font-medium transition-colors focus-visible:z-10 focus-visible:outline-2 focus-visible:outline-primary",
                    @range == range && "bg-neutral text-neutral-content",
                    @range != range &&
                      "text-base-content/65 hover:bg-base-200 hover:text-base-content"
                  ]}
                >
                  {range}
                </button>
              </div>
            </div>
          </div>
        </header>

        <%= cond do %>
          <% @fleet -> %>
            <MonitorComponents.fleet
              rows={@streams.fleet}
              total={@total}
              affected={@affected}
              range={@range}
            />
            <MonitorComponents.incidents rows={@streams.incidents} empty={!@incidents?} fleet={true} />
          <% @selected_router -> %>
            <MonitorComponents.health row={@health} range={@range} incidents={@incidents?} />
            <%= if @stats.total_requests > 0 do %>
              <div class="mb-5 grid min-w-0 gap-3 lg:grid-cols-[minmax(0,0.88fr)_minmax(0,1.12fr)]">
                <RequestComponents.outcomes
                  stats={@stats}
                  router={@selected_router}
                  range={@range}
                  range_label={range_subtitle(@range)}
                  rate_delta={
                    if @prev_stats.total_requests > 0,
                      do: success_rate_delta(@stats, @prev_stats, @range)
                  }
                  volume_delta={
                    if @prev_stats.total_requests > 0, do: requests_delta(@stats, @prev_stats, @range)
                  }
                />
                <RequestComponents.recent
                  logs={@streams.recent_requests}
                  router={@selected_router}
                  range={@range}
                  basis={@cost_basis}
                />
              </div>
              <MonitorComponents.incidents
                :if={@incidents?}
                rows={@streams.incidents}
                empty={false}
                fleet={false}
              />
              <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
                <h2 class="text-base font-semibold">Cost and performance</h2>
                <div
                  :if={has_list_pricing?(@stats)}
                  id="cost-basis-picker"
                  role="group"
                  aria-label="Cost basis"
                  class="inline-flex rounded-lg border border-base-300 bg-base-100 p-0.5"
                >
                  <button
                    :for={{basis, label} <- [{"actual", "Actual"}, {"list", "List price"}]}
                    type="button"
                    phx-click="cost_basis"
                    phx-value-basis={basis}
                    aria-pressed={to_string(@cost_basis == basis)}
                    title={
                      if basis == "actual", do: "Metered spend", else: "Value at pay-as-you-go rates"
                    }
                    class={[
                      "min-h-10 rounded-md px-3 text-xs font-medium transition-colors focus-visible:outline-2 focus-visible:outline-primary",
                      @cost_basis == basis && "bg-neutral text-neutral-content",
                      @cost_basis != basis && "text-base-content/70 hover:bg-base-200"
                    ]}
                  >
                    {label}
                  </button>
                </div>
              </div>
              <div class="mb-4 grid grid-cols-2 gap-2 sm:gap-3 lg:grid-cols-4">
                <Charts.stat_tile
                  id="kpi-spend"
                  label={if @cost_basis == "list", do: "List Value", else: "Total Spend"}
                  value={
                    if complete_price?(@stats, @cost_basis),
                      do: Charts.format_usd(stats_cost(@stats, @cost_basis)),
                      else: "Unknown"
                  }
                  subtext={spend_subtext(@stats, @cost_basis)}
                  spark={Enum.map(@timeseries, &decimal_float(bucket_cost(&1, @cost_basis)))}
                  delta={spend_delta(@stats, @prev_stats, @cost_basis, @range)}
                />
                <Charts.stat_tile
                  id="kpi-latency"
                  label="p95 Latency"
                  value={Charts.format_ms(@latency_percentiles.p95)}
                  subtext={"p50 #{Charts.format_ms(@latency_percentiles.p50)}"}
                  delta={latency_delta(@latency_percentiles, @prev_latency_percentiles, @range)}
                />
                <Charts.stat_tile
                  id="kpi-tokens"
                  label="Total Tokens"
                  value={Charts.format_compact(@stats.total_tokens)}
                  subtext={"#{Charts.format_compact(@stats.prompt_tokens)} in / #{Charts.format_compact(@stats.completion_tokens)} out"}
                />
                <Charts.stat_tile
                  id="kpi-cache"
                  label="Cache Hit Rate"
                  value={if @cache_rate, do: "#{@cache_rate}%", else: "—"}
                  subtext={
                    if @cache_rate,
                      do: "#{Charts.format_compact(@stats.cache_read_tokens || 0)} tokens from cache",
                      else: "No cache data"
                  }
                  delta={
                    if @previous_cache_rate && @cache_rate,
                      do: %{
                        text: "#{@previous_cache_rate}% in prior #{@range}",
                        direction: :flat,
                        polarity: :neutral
                      }
                  }
                />
              </div>

              <MonitorComponents.explanation
                analysis={@analysis}
                outliers={@outliers}
                router={@selected_router}
                basis={@cost_basis}
                range={@range}
                since={@since}
                until={@until}
              />
              <MonitorComponents.drivers
                rows={@drivers}
                router={@selected_router}
                range={@range}
                basis={@cost_basis}
                since={@since}
                until={@until}
              />
              <div class="rounded-lg border border-base-300/50 bg-base-100 p-4 mb-4">
                <div class="flex flex-wrap items-center justify-between gap-2 mb-3">
                  <div>
                    <p class="text-sm font-semibold text-base-content">Spend</p>
                    <p class="text-xs text-base-content/40">
                      {if @cost_basis == "list", do: "List price", else: "Actual spend"} by provider, {String.downcase(
                        range_subtitle(@range)
                      )}
                    </p>
                  </div>
                  <div class="flex items-center gap-3">
                    <Charts.legend :if={length(@spend_series) > 1} series={@spend_series} />
                    <div class="inline-flex items-center rounded-lg border border-base-300/50 p-0.5">
                      <button
                        :for={{view, label} <- [{"chart", "Chart"}, {"table", "Table"}]}
                        phx-click="spend_view"
                        phx-value-view={view}
                        class={[
                          "rounded-md px-2 py-0.5 text-xs font-medium transition-colors",
                          @spend_view == view && "bg-secondary text-base-content",
                          @spend_view != view && "text-base-content/50 hover:text-base-content"
                        ]}
                      >
                        {label}
                      </button>
                    </div>
                  </div>
                </div>
                <%= if @spend_view == "chart" do %>
                  <Charts.column_chart
                    id="spend-chart"
                    labels={@bucket_labels}
                    series={@spend_series}
                    unit={:usd}
                    height={210}
                    empty_label="No spend recorded in this range"
                  />
                <% else %>
                  <div class="max-h-64 overflow-y-auto">
                    <table class="w-full text-left text-sm">
                      <thead class="sticky top-0 bg-base-100">
                        <tr class="border-b border-base-300/50">
                          <th class="py-1.5 pr-4 text-xs font-medium text-base-content/50">Time</th>
                          <th
                            :for={s <- @spend_series}
                            class="py-1.5 pr-4 text-xs font-medium text-base-content/50"
                          >
                            {s.name}
                          </th>
                          <th class="py-1.5 text-xs font-medium text-base-content/50">Total</th>
                        </tr>
                      </thead>
                      <tbody class="divide-y divide-base-300/30">
                        <tr :for={{label, idx} <- Enum.with_index(@bucket_labels)}>
                          <td class="py-1.5 pr-4 font-mono text-xs text-base-content/50">{label}</td>
                          <td :for={s <- @spend_series} class="py-1.5 pr-4 tabular-nums text-xs">
                            {Charts.format_usd(Enum.at(s.values, idx))}
                          </td>
                          <td class="py-1.5 tabular-nums text-xs font-semibold">
                            {Charts.format_usd(
                              Enum.sum(Enum.map(@spend_series, &(Enum.at(&1.values, idx) || 0)))
                            )}
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>

              <div class="grid grid-cols-1 lg:grid-cols-2 gap-3 mb-4">
                <div class="rounded-lg border border-base-300/50 bg-base-100 p-4">
                  <div class="flex items-center justify-between mb-3">
                    <div>
                      <p class="text-sm font-semibold text-base-content">Requests</p>
                      <p class="text-xs text-base-content/40">By outcome</p>
                    </div>
                    <Charts.legend series={status_series(@timeseries)} />
                  </div>
                  <Charts.column_chart
                    id="requests-chart"
                    labels={@bucket_labels}
                    series={status_series(@timeseries)}
                    unit={:count}
                    height={170}
                  />
                </div>

                <div class="rounded-lg border border-base-300/50 bg-base-100 p-4">
                  <div class="flex items-center justify-between mb-3">
                    <div>
                      <p class="text-sm font-semibold text-base-content">Latency</p>
                      <p class="text-xs text-base-content/40">Percentiles per bucket</p>
                    </div>
                    <Charts.legend series={@latency_series} kind={:line} />
                  </div>
                  <Charts.line_chart
                    id="latency-chart"
                    labels={@bucket_labels}
                    series={@latency_series}
                    unit={:ms}
                    height={170}
                  />
                </div>
              </div>

              <div class="grid grid-cols-1 lg:grid-cols-5 gap-3 mb-4">
                <div class="rounded-lg border border-base-300/50 bg-base-100 p-4 lg:col-span-2">
                  <div class="mb-3">
                    <p class="text-sm font-semibold text-base-content">Spend by Model</p>
                    <p class="text-xs text-base-content/40">Top models by cost</p>
                  </div>
                  <Charts.hbar_list
                    id="model-spend"
                    rows={model_rows(@spend_by_model, @cost_basis)}
                    empty_label="No model spend in this range"
                  />
                </div>

                <div class="rounded-lg border border-base-300/50 bg-base-100 p-4 lg:col-span-3">
                  <div class="mb-3">
                    <p class="text-sm font-semibold text-base-content">Providers</p>
                    <p class="text-xs text-base-content/40">Share of spend and reliability</p>
                  </div>
                  <Charts.share_bar id="provider-share" segments={provider_segments(assigns)} />
                  <table
                    id="provider-stats"
                    class="mt-3 w-full table-fixed text-left text-xs sm:table-auto sm:text-sm"
                  >
                    <thead>
                      <tr class="border-b border-base-300/50">
                        <th class="w-[34%] py-1.5 pr-1.5 font-medium text-base-content/65 sm:w-auto sm:pr-3">
                          Provider
                        </th>
                        <th class="w-[24%] py-1.5 pr-1.5 font-medium text-base-content/65 sm:w-auto sm:pr-3">
                          Spend
                        </th>
                        <th class="w-[26%] py-1.5 pr-1.5 font-medium text-base-content/65 sm:w-auto sm:pr-3">
                          Requests
                        </th>
                        <th class="py-1.5 font-medium text-base-content/65">Errors</th>
                        <th class="py-1.5 pr-3 text-xs font-medium text-base-content/50 hidden sm:table-cell">
                          Tokens
                        </th>
                        <th class="py-1.5 text-xs font-medium text-base-content/50 hidden md:table-cell">
                          Avg Latency
                        </th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-base-300/30">
                      <tr :for={p <- @stats_by_provider}>
                        <td class="py-2 pr-1.5 sm:pr-3">
                          <div class="flex min-w-0 items-center gap-1.5">
                            <span
                              class="h-2.5 w-2.5 shrink-0 rounded-sm"
                              style={"background: #{@provider_colors[p.provider]}"}
                            >
                            </span>
                            <div class="hidden h-4 w-4 shrink-0 items-center justify-center rounded bg-base-200 sm:flex">
                              <.provider_logo slug={normalize_slug(p.provider)} class="h-3 w-3" />
                            </div>
                            <span class="min-w-0 break-all font-medium text-base-content">
                              {p.provider}
                            </span>
                          </div>
                        </td>
                        <td class="break-words py-2 pr-1.5 tabular-nums font-semibold sm:pr-3">
                          {Charts.format_usd(total_cost(p, @cost_basis))}
                        </td>
                        <td class="py-2 pr-3 tabular-nums text-base-content/70">
                          {Charts.format_compact(p.total_requests)}
                        </td>
                        <td class={[
                          "py-2 pr-3 tabular-nums",
                          p.error_requests > 0 && "text-error font-medium",
                          p.error_requests == 0 && "text-base-content/40"
                        ]}>
                          {p.error_requests}
                        </td>
                        <td class="py-2 pr-3 tabular-nums text-base-content/70 hidden sm:table-cell">
                          {Charts.format_compact(p.total_tokens)}
                        </td>
                        <td class="py-2 tabular-nums text-base-content/70 hidden md:table-cell">
                          {Charts.format_ms(p.avg_latency_ms)}
                        </td>
                      </tr>
                      <tr :if={@stats_by_provider == []}>
                        <td colspan="6" class="py-6 text-center text-xs text-base-content/40">
                          No provider traffic in this range
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>

              <section
                id="end-user-spend"
                class="mb-4 rounded-lg border border-base-300/50 bg-base-100 p-4"
              >
                <div class="flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <h2 class="text-sm font-semibold">Spend by End User</h2>
                    <p class="text-xs text-base-content/60">
                      {if @end_user_lookup[:end_user_id].value == "",
                        do: "Top 10 by spend",
                        else: "Exact end-user ID match"}
                    </p>
                  </div>
                  <.form
                    for={@end_user_lookup}
                    id="end-user-spend-filter"
                    phx-submit="find_end_user"
                    phx-change="find_end_user"
                  >
                    <.input
                      type="search"
                      field={@end_user_lookup[:end_user_id]}
                      aria-label="Find an exact end-user ID"
                      placeholder="Find an exact end-user ID"
                      phx-debounce="350"
                    />
                  </.form>
                </div>
                <div class="overflow-x-auto">
                  <table class="table table-sm w-full">
                    <thead>
                      <tr>
                        <th scope="col">End-user ID</th>
                        <th scope="col" class="text-right">Requests</th>
                        <th scope="col" class="text-right">Tokens</th>
                        <th scope="col" class="text-right">
                          {if @cost_basis == "list", do: "List price", else: "Actual spend"}
                        </th>
                      </tr>
                    </thead>
                    <tbody id="end-user-spend-rows" phx-update="stream">
                      <tr :for={{dom_id, row} <- @streams.end_user_spend} id={dom_id}>
                        <td class="break-all">{row.end_user_id || "Unattributed"}</td>
                        <td class="text-right tabular-nums">
                          {Charts.format_compact(row.total_requests)}
                        </td>
                        <td class="text-right tabular-nums">
                          {if row.total_tokens,
                            do: Charts.format_compact(row.total_tokens),
                            else: "Unknown"}
                        </td>
                        <td class="text-right tabular-nums font-semibold">
                          {if cost = row_cost(row, @cost_basis),
                            do: Charts.format_usd(cost),
                            else: "Unknown"}
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
                <p :if={@end_user_spend_empty?} class="py-5 text-center text-xs text-base-content/60">
                  {if @end_user_lookup[:end_user_id].value == "",
                    do: "No requests in this range.",
                    else: "No requests for this end-user ID in this range."}
                </p>
              </section>

              <div class="mt-4 grid min-w-0 gap-3 xl:grid-cols-[minmax(0,0.8fr)_minmax(0,1.2fr)]">
                <div class="rounded-lg border border-base-300/50 bg-base-100 p-4">
                  <div class="flex items-center justify-between mb-2">
                    <p class="text-sm font-semibold text-base-content">Primary model and fallbacks</p>
                    <p class="text-xs text-base-content/40">
                      {pluralize(length(@selected_router_steps), "step")}
                    </p>
                  </div>
                  <div class="space-y-1.5">
                    <%= for {step, idx} <- Enum.with_index(@selected_router_steps) do %>
                      <div class={[
                        "flex items-center justify-between rounded-lg px-2.5 py-2",
                        idx == 0 && "bg-accent/5 border-l-2 border-accent",
                        idx > 0 && "bg-secondary/50"
                      ]}>
                        <div class="flex items-center gap-2 min-w-0">
                          <div class="w-5 h-5 rounded flex items-center justify-center shrink-0 bg-base-200">
                            <.provider_logo
                              slug={Registry.to_key_slug(step.provider, step.plan_type || "standard")}
                              class="w-3.5 h-3.5"
                            />
                          </div>
                          <span class="text-sm font-medium text-base-content truncate">
                            {step.provider} / {step.model}
                          </span>
                        </div>
                        <span class={[
                          "rounded-full px-2 py-0.5 text-xs font-semibold shrink-0",
                          idx == 0 && "bg-green-50 text-success",
                          idx == 1 && "bg-amber-50 text-warning",
                          idx >= 2 && "bg-red-50 text-error"
                        ]}>
                          <%= cond do %>
                            <% idx == 0 -> %>
                              Primary
                            <% idx == 1 -> %>
                              Fallback
                            <% true -> %>
                              Last Resort
                          <% end %>
                        </span>
                      </div>
                    <% end %>
                    <p
                      :if={Enum.empty?(@selected_router_steps)}
                      class="text-sm text-base-content/40 py-2"
                    >
                      No routing steps configured
                    </p>
                  </div>
                </div>
                <div
                  id="recent-sessions"
                  class="min-w-0 rounded-lg border border-base-300/50 bg-base-100 overflow-hidden"
                >
                  <div class="flex items-center justify-between border-b border-base-300/50 px-4 py-2.5">
                    <p class="text-sm font-semibold text-base-content">Recent Sessions</p>
                    <.link
                      navigate={~p"/routers/#{@selected_router.id}/sessions"}
                      class="text-xs text-primary hover:underline"
                    >
                      View all
                    </.link>
                  </div>
                  <%= if @recent_sessions != [] do %>
                    <table class="w-full table-fixed text-left sm:table-auto">
                      <thead>
                        <tr class="border-b border-base-300/50 bg-secondary/30">
                          <th class="w-1/2 pl-3 pr-1 py-2 text-xs font-medium text-base-content/65 sm:w-auto sm:px-4">
                            Session
                          </th>
                          <th class="px-1.5 py-2 text-xs font-medium text-base-content/65 sm:px-4">
                            Requests
                          </th>
                          <th class="px-4 py-2 text-xs font-medium text-base-content/50 hidden sm:table-cell">
                            Tokens
                          </th>
                          <th class="px-1.5 py-2 text-xs font-medium text-base-content/65 sm:px-4">
                            Spend
                          </th>
                          <th class="px-4 py-2 text-xs font-medium text-base-content/50 hidden md:table-cell">
                            Avg Latency
                          </th>
                          <th class="hidden px-4 py-2 text-xs font-medium text-base-content/65 sm:table-cell">
                            Last Active
                          </th>
                        </tr>
                      </thead>
                      <tbody class="divide-y divide-base-300/30">
                        <tr
                          :for={s <- @recent_sessions}
                          class="hover:bg-secondary/20 transition-colors"
                        >
                          <td class="pl-3 pr-1 py-2 text-sm sm:px-4">
                            <.link
                              navigate={~p"/routers/#{@selected_router.id}/sessions/#{s.session_id}"}
                              class="break-all font-medium text-base-content hover:text-primary"
                            >
                              {session_label(s)}
                            </.link>
                            <p class="mt-1 text-xs text-base-content/65 sm:hidden">
                              <span class="sr-only">Last active</span> {format_session_time(
                                s.last_activity
                              )}
                            </p>
                          </td>
                          <td class="px-1.5 py-2 text-sm tabular-nums text-base-content/70 sm:px-4">
                            {s.request_count}
                          </td>
                          <td class="px-4 py-2 text-sm tabular-nums text-base-content/70 hidden sm:table-cell">
                            {Charts.format_compact(s.total_tokens)}
                          </td>
                          <td class="break-words px-1.5 py-2 text-sm tabular-nums font-semibold sm:px-4">
                            {Charts.format_usd(total_cost(s, @cost_basis))}
                          </td>
                          <td class="px-4 py-2 text-sm tabular-nums text-base-content/70 hidden md:table-cell">
                            {Charts.format_ms(s.avg_latency_ms)}
                          </td>
                          <td class="hidden px-4 py-2 text-sm font-mono text-base-content/65 sm:table-cell">
                            {format_session_time(s.last_activity)}
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  <% else %>
                    <p class="px-4 py-6 text-center text-sm text-base-content/40">
                      {if @sessions_configured,
                        do: "No session activity in this range",
                        else: "No sessions yet"}
                    </p>
                  <% end %>
                  <div
                    :if={!@sessions_configured}
                    id="sessions-config-hint"
                    class="border-t border-base-300/50 bg-secondary/20 px-4 py-3"
                  >
                    <p class="text-xs text-base-content/50">
                      <span class="font-medium text-base-content/70">Tip:</span>
                      group related requests into sessions by sending a
                      <code class="rounded bg-base-200 px-1 py-0.5 font-mono text-[11px]">
                        {@selected_router.session_header || "x-session-id"}
                      </code>
                      header with each proxy request — add
                      <code class="rounded bg-base-200 px-1 py-0.5 font-mono text-[11px]">
                        {session_name_header(@selected_router.session_header || "x-session-id")}
                      </code>
                      to give it a readable name. The header name is configurable in the router's settings.
                    </p>
                  </div>
                </div>
              </div>
            <% else %>
              <section
                id="request-outcomes-empty"
                aria-labelledby="quiet-heading"
                class="rounded-2xl border border-base-300 bg-base-100 px-5 py-8 sm:p-8"
              >
                <.icon name="hero-clock" class="mb-3 size-6 text-base-content/60" />
                <h2 id="quiet-heading" class="text-xl font-semibold tracking-tight">
                  No requests in {window_phrase(@range)}
                </h2>
                <p class="mt-2 text-sm text-base-content/70">
                  Requests sent through this router appear here as they finish.
                </p>
                <div class="mt-4 flex flex-wrap gap-2">
                  <.link
                    navigate={~p"/logs?router_id=#{@selected_router.id}"}
                    class="btn min-h-11 rounded-lg"
                  >
                    View request history
                  </.link>
                  <.link
                    navigate={~p"/routers/#{@selected_router.id}"}
                    class="btn btn-ghost min-h-11 rounded-lg"
                  >
                    Open router
                  </.link>
                </div>
              </section>
            <% end %>
          <% true -> %>
            <div class="rounded-lg border border-base-300/50 bg-base-100 p-8 text-center">
              <div class="max-w-md mx-auto">
                <div class="w-16 h-16 mx-auto mb-6 rounded-lg bg-secondary flex items-center justify-center">
                  <.icon name="hero-bolt" class="size-8 text-accent" />
                </div>
                <h2 class="text-xl font-semibold mb-2 font-display">Welcome to DodoRouter</h2>
                <p class="text-base-content/75 mb-5">
                  Set up one model and follow its first response into Trace.
                </p>
                <ol id="first-request-steps" class="mx-auto mb-6 w-fit space-y-3 text-left text-sm">
                  <li
                    :for={
                      {step, index} <-
                        Enum.with_index(
                          [
                            "Connect a provider",
                            "Choose a model",
                            "Create a router",
                            "Send a test request"
                          ],
                          1
                        )
                    }
                    class="flex items-center gap-3"
                  >
                    <span class={[
                      "grid size-6 place-items-center rounded-full text-xs font-semibold",
                      if(index == 1, do: "bg-primary text-primary-content", else: "bg-base-200")
                    ]}>
                      {index}
                    </span>
                    {step}
                  </li>
                </ol>
                <div class="flex justify-center gap-3">
                  <.link navigate={~p"/setup"} class="btn btn-primary">Send your first request</.link>
                  <a href={~p"/routers/new"} class="btn btn-ghost">Create Router</a>
                </div>
              </div>
            </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp cache_rate(stats, models, current?) do
    if !is_nil(stats.cache_read_tokens) or !is_nil(stats.cache_write_tokens) do
      input = Enum.sum(for row <- models, row.current == current?, do: row.input || 0)

      DodoRouter.Usage.cache_hit_pct(
        input,
        stats.cache_read_tokens,
        stats.cache_write_tokens
      )
    end
  end

  defp complete_price?(stats, "list"), do: stats.listed == stats.total_requests
  defp complete_price?(stats, _), do: stats.priced == stats.total_requests

  defp spend_subtext(%{total_requests: 0}, _basis), do: "No requests yet"

  defp spend_subtext(%{total_requests: total, priced: n}, "actual") when n < total,
    do: "#{n} of #{total} priced"

  defp spend_subtext(%{total_requests: total, listed: n}, "list") when n < total,
    do: "#{n} of #{total} priced"

  defp spend_subtext(stats, "actual" = basis) do
    savings = plan_savings(stats)

    if savings > 0 and complete_price?(stats, "list") do
      "#{Charts.format_usd(savings)} saved by plans"
    else
      avg_cost_subtext(stats, basis)
    end
  end

  defp spend_subtext(stats, basis), do: avg_cost_subtext(stats, basis)

  defp avg_cost_subtext(%{successful_requests: count} = stats, basis) when count > 0 do
    "#{Charts.format_usd(decimal_float(stats_cost(stats, basis)) / count)} per delivery"
  end

  defp avg_cost_subtext(%{total_requests: total} = stats, basis) do
    "#{Charts.format_usd(decimal_float(stats_cost(stats, basis)) / total)} avg/request"
  end

  # Top 8 models by spend; nominal categories share slot-1 hue.
  defp model_rows(spend_by_model, basis) do
    spend_by_model
    |> Enum.filter(&(decimal_float(row_cost(&1, basis)) > 0))
    |> Enum.sort_by(&decimal_float(row_cost(&1, basis)), :desc)
    |> Enum.take(8)
    |> Enum.map(fn m ->
      %{
        name: m.model,
        value: decimal_float(row_cost(m, basis)),
        display: Charts.format_usd(row_cost(m, basis)),
        subtext: "#{m.provider} · #{Charts.format_compact(m.total_requests)} requests"
      }
    end)
  end

  defp provider_segments(assigns) do
    basis = assigns.cost_basis

    for p <- assigns.stats_by_provider, decimal_float(total_cost(p, basis)) > 0 do
      %{
        name: p.provider,
        value: decimal_float(total_cost(p, basis)),
        display: Charts.format_usd(total_cost(p, basis)),
        color: assigns.provider_colors[p.provider]
      }
    end
  end

  defp session_label(%{session_name: name}) when is_binary(name) and name != "", do: name

  defp session_label(%{session_id: id}) do
    if String.length(id) > 18, do: String.slice(id, 0, 18) <> "…", else: id
  end

  # Mirrors ProxyController.derive_session_name_header/1
  defp session_name_header("x-session-id"), do: "x-session-name"
  defp session_name_header(header), do: header <> "-name"

  defp format_session_time(dt) do
    if Date.compare(DateTime.to_date(dt), Date.utc_today()) == :eq do
      Calendar.strftime(dt, "%H:%M")
    else
      Calendar.strftime(dt, "%b %d, %H:%M")
    end
  end

  # ---- period-over-period KPI deltas ----
  #
  # Each tile compares against the immediately preceding window of the same
  # length. "Up" isn't inherently good or bad — spend up is a caution
  # (:bad polarity), success rate up is positive (:good) — so polarity is
  # picked per metric rather than assumed from direction alone. A zero-sample
  # previous window never gets a fabricated percentage; it renders
  # "no prior data" instead.

  defp range_label(range), do: (@ranges[range] || %{})[:label] || range

  defp no_prior_delta, do: %{text: "no prior data", direction: :flat, polarity: :neutral}

  defp spend_delta(_stats, %{total_requests: 0}, _basis, _range), do: no_prior_delta()

  defp spend_delta(stats, prev_stats, basis, range) do
    if complete_price?(stats, basis) and complete_price?(prev_stats, basis) do
      pct_delta(
        decimal_float(stats_cost(stats, basis)),
        decimal_float(stats_cost(prev_stats, basis)),
        range,
        :spend
      )
    end
  end

  defp requests_delta(_stats, %{total_requests: 0}, _range), do: no_prior_delta()

  defp requests_delta(stats, prev_stats, range) do
    pct_delta(stats.total_requests, prev_stats.total_requests, range, :neutral)
  end

  # Percentage-*point* delta, not percentage — "success rate up 5%" from an
  # 90% base reads as either +5pp or +5.6% depending on which is meant; pp
  # is unambiguous and is what the label states.
  defp success_rate_delta(%{total_requests: 0}, _prev_stats, _range), do: no_prior_delta()
  defp success_rate_delta(_stats, %{total_requests: 0}, _range), do: no_prior_delta()

  defp success_rate_delta(stats, prev_stats, range) do
    cur = stats.successful_requests / stats.total_requests * 100
    prev = prev_stats.successful_requests / prev_stats.total_requests * 100
    diff = cur - prev
    direction = trend_direction(diff, 0.05)
    polarity = resolve_polarity(:success_rate, direction)
    text = "#{signed(diff, 1)}pp vs prev #{range_label(range)}"
    %{text: text, direction: direction, polarity: polarity}
  end

  # ms delta, not percent — a p95 that moves from 40ms to 80ms is "+100%"
  # and "+40ms"; the latter is the number an operator can act on directly.
  defp latency_delta(%{p95: nil}, _prev, _range), do: no_prior_delta()
  defp latency_delta(_latency, %{p95: nil}, _range), do: no_prior_delta()

  defp latency_delta(%{p95: cur}, %{p95: prev}, range) do
    diff_ms = round(cur - prev)
    direction = trend_direction(diff_ms, 0)
    polarity = resolve_polarity(:latency, direction)
    text = "#{signed(diff_ms, 0)}ms vs prev #{range_label(range)}"
    %{text: text, direction: direction, polarity: polarity}
  end

  defp pct_delta(cur, prev, range, polarity_kind) when is_number(prev) and prev > 0 do
    pct = (cur - prev) / prev * 100
    direction = trend_direction(pct, 0.5)
    polarity = resolve_polarity(polarity_kind, direction)
    text = "#{signed(pct, 1)}% vs prev #{range_label(range)}"
    %{text: text, direction: direction, polarity: polarity}
  end

  defp pct_delta(_cur, _prev, _range, _polarity_kind), do: no_prior_delta()

  defp trend_direction(diff, epsilon) do
    cond do
      diff > epsilon -> :up
      diff < -epsilon -> :down
      true -> :flat
    end
  end

  defp resolve_polarity(:spend, :up), do: :bad
  defp resolve_polarity(:spend, :down), do: :good
  defp resolve_polarity(:success_rate, :up), do: :good
  defp resolve_polarity(:success_rate, :down), do: :bad
  defp resolve_polarity(:latency, :up), do: :bad
  defp resolve_polarity(:latency, :down), do: :good
  defp resolve_polarity(_kind, _direction), do: :neutral

  defp signed(n, decimals) do
    rounded = Float.round(n * 1.0, decimals)
    sign = if rounded >= 0, do: "+", else: ""
    if decimals == 0, do: "#{sign}#{trunc(rounded)}", else: "#{sign}#{rounded}"
  end
end
