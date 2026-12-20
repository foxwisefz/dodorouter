defmodule DodoRouterWeb.RequestComponents do
  @moduledoc "Request outcomes, presentation and drill-down links shared by route performance and logs."
  use DodoRouterWeb, :html

  alias DodoRouterWeb.Components.Charts

  attr :stats, :map, required: true
  attr :router, :map, required: true
  attr :range, :string, required: true
  attr :range_label, :string, required: true
  attr :rate_delta, :map, default: nil
  attr :volume_delta, :map, default: nil

  def outcomes(assigns) do
    stats = assigns.stats

    assigns =
      assign(assigns, :outcomes, [
        {outcome("success"), stats.successful_requests - stats.fallback_requests},
        {outcome("fallback"), stats.fallback_requests},
        {outcome("error"), stats.error_requests}
      ])

    ~H"""
    <section
      id="request-outcomes"
      aria-labelledby="request-outcomes-heading"
      class="min-w-0 rounded-2xl border border-base-300 bg-base-100 p-4 sm:p-5"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <h2 id="request-outcomes-heading" class="text-base font-semibold">Request outcomes</h2>
        <span class="text-xs text-base-content/65">{@range_label}</span>
      </div>
      <div class="my-4 flex flex-wrap items-center gap-x-4 gap-y-2">
        <div id="kpi-success">
          <p id="delivery-rate" class="text-4xl font-semibold tracking-tight tabular-nums sm:text-5xl">
            <span class="sr-only">Delivery rate</span>
            {delivery_rate(@stats)}
          </p>
          <Charts.comparison :if={@rate_delta} delta={@rate_delta} />
        </div>
        <div id="kpi-requests" class="min-w-0 text-sm text-base-content/75">
          <p>
            {@stats.successful_requests} of {pluralize(@stats.total_requests, "request")} delivered
          </p>
          <Charts.comparison :if={@volume_delta} delta={@volume_delta} label="Volume" />
        </div>
      </div>
      <div aria-hidden="true" class="mb-2 flex h-2 overflow-hidden rounded-full bg-base-200">
        <span
          :for={{item, count} <- @outcomes}
          :if={count > 0}
          class={item.fill}
          style={"width: #{100 * count / @stats.total_requests}%"}
        />
      </div>
      <ul class="divide-y divide-base-300/70">
        <li :for={{item, count} <- @outcomes}>
          <.link
            id={"outcome-#{item.status}"}
            navigate={~p"/logs?#{[router_id: @router.id, range: @range, status: item.status]}"}
            class="group -mx-2 flex min-h-11 items-center gap-2.5 rounded-md px-2 text-sm transition-colors hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-primary"
          >
            <.icon name={item.icon} class={"size-4 shrink-0 #{item.ink}"} />
            <span class="flex-1">{item.label}</span>
            <span data-count class="font-semibold tabular-nums">{count}</span>
            <.icon
              name="hero-chevron-right-mini"
              class="size-4 text-base-content/45 group-hover:text-base-content"
            />
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  attr :app_id, :string, required: true
  attr :logs, :any, required: true
  attr :router, :map, required: true
  attr :range, :string, required: true
  attr :basis, :string, required: true

  def recent(assigns) do
    ~H"""
    <section
      id="dashboard-recent-requests"
      aria-labelledby="dashboard-recent-heading"
      class="min-w-0 rounded-2xl border border-base-300 bg-base-100"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-3 px-4 pt-2 sm:px-5 sm:pt-3">
        <h2 id="dashboard-recent-heading" class="text-base font-semibold">Latest requests</h2>
        <.link
          navigate={~p"/logs?#{[router_id: @router.id, range: @range]}"}
          class="inline-flex min-h-11 items-center gap-1 rounded-md text-sm font-medium text-base-content/75 hover:text-base-content hover:underline focus-visible:outline-2 focus-visible:outline-primary"
        >
          View all <span class="sr-only">requests</span>
          <.icon name="hero-arrow-right-mini" class="size-4" />
        </.link>
      </div>
      <ul
        id="dashboard-request-list"
        phx-update="stream"
        class="divide-y divide-base-300/70 px-2 pb-2 sm:px-3"
      >
        <li :for={{id, log} <- @logs} id={id}>
          <.recent_request app_id={@app_id} log={log} range={@range} router={@router} basis={@basis} />
        </li>
      </ul>
    </section>
    """
  end

  defp recent_request(assigns) do
    log = assigns.log
    attempt = List.last(log.attempted_steps || []) || %{}
    provider = log.final_provider || attempt["provider"]

    return_to =
      ~p"/applications/#{assigns.app_id}/costs/details?router_id=#{assigns.router.id}&range=#{assigns.range}"

    assigns =
      assign(assigns,
        outcome: outcome(log.status),
        model:
          log.final_model || attempt["model"] || "Request #{String.slice(log.request_id, 0, 8)}",
        provider: provider,
        cost: if(assigns.basis == "list", do: log.list_cost_usd, else: log.estimated_cost_usd),
        path: detail_path(log, return_to)
      )

    ~H"""
    <.link
      id={"recent-request-#{@log.id}"}
      navigate={@path}
      class="group flex min-w-0 items-center gap-2 rounded-lg px-2 py-2.5 hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-primary"
    >
      <div class="min-w-0 flex-1">
        <p class="break-all text-sm font-medium group-hover:underline sm:truncate" title={@model}>
          {@model}
        </p>
        <p class="mt-0.5 flex min-w-0 flex-wrap items-center gap-x-2 text-xs text-base-content/65">
          <span class="max-w-full truncate">{@provider || "Provider unrecorded"}</span>
          <span :if={@log.latency_ms}>{Charts.format_ms(@log.latency_ms)}</span>
          <span :if={@cost} title={if @basis == "list", do: "List price", else: "Actual spend"}>
            {Charts.format_usd(@cost)}
          </span>
        </p>
      </div>
      <div class="shrink-0 text-right">
        <p class="flex items-center justify-end gap-1 text-xs font-medium">
          <.icon name={@outcome.icon} class={"size-3.5 #{@outcome.ink}"} />
          {@outcome.short}
        </p>
        <p class="mt-0.5 text-xs tabular-nums text-base-content/65">
          <.local_time id={"log-time-#{@log.id}"} datetime={@log.inserted_at} />
        </p>
      </div>
      <.icon
        name="hero-chevron-right-mini"
        class="size-4 shrink-0 text-base-content/45 group-hover:text-base-content"
      />
    </.link>
    """
  end

  def detail_path(%{status: status} = log, return_to) when status in ["fallback", "error"],
    do: ~p"/logs/#{log}?#{[tab: "trace", return_to: return_to]}"

  def detail_path(log, return_to), do: ~p"/logs/#{log}?#{[return_to: return_to]}"

  def status_label("pending"), do: "In flight"
  def status_label(status), do: outcome(status).short

  def delivery_rate(%{successful_requests: 0}), do: "0%"
  def delivery_rate(%{total_requests: n, successful_requests: n}), do: "100%"

  def delivery_rate(%{total_requests: total, successful_requests: delivered}) do
    case round(delivered * 1000 / total) do
      0 -> "<0.1%"
      1000 -> ">99.9%"
      tenths when rem(tenths, 10) == 0 -> "#{div(tenths, 10)}%"
      tenths -> "#{tenths / 10}%"
    end
  end

  defp outcome("success"),
    do: %{
      status: "success",
      label: "Served directly",
      short: "Direct",
      icon: "hero-check-circle",
      fill: "bg-emerald-600 dark:bg-emerald-400",
      ink: "text-emerald-700 dark:text-emerald-400"
    }

  defp outcome("fallback"),
    do: %{
      status: "fallback",
      label: "Recovered by fallback",
      short: "Recovered",
      icon: "hero-arrows-right-left",
      fill: "bg-amber-500",
      ink: "text-amber-700 dark:text-amber-400"
    }

  defp outcome("error"),
    do: %{
      status: "error",
      label: "Failed",
      short: "Failed",
      icon: "hero-x-circle",
      fill: "bg-rose-600 dark:bg-rose-400",
      ink: "text-rose-700 dark:text-rose-400"
    }
end
