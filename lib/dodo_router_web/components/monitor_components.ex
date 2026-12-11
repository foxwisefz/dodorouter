defmodule DodoRouterWeb.MonitorComponents do
  use DodoRouterWeb, :html
  alias DodoRouterWeb.Components.Charts
  alias DodoRouterWeb.RequestComponents

  def fleet(assigns) do
    ~H"""
    <section id="fleet-overview" class="mb-5 rounded-2xl border border-base-300 bg-base-100 p-5">
      <h2 class="font-semibold">
        {if @total == 1, do: "1 router", else: "#{@total} routers"} · {if @affected == 1,
          do: "1 needs attention",
          else: "#{@affected} need attention"}
      </h2>
      <p class="mt-1 text-sm text-base-content/65">
        Failures, unusual silence and slower responses appear first.
      </p>
      <table class="mt-4 w-full text-left text-sm tabular-nums">
        <thead class="text-xs text-base-content/60">
          <tr>
            <th
              :for={title <- ["Router", "Health", "Delivered", "p95 latency", "Metered spend"]}
              class="pb-2 font-medium"
            >
              {title}
            </th>
          </tr>
        </thead>
        <tbody id="fleet" phx-update="stream">
          <tr
            :for={{id, row} <- @rows}
            id={id}
            class="group border-t border-base-300/60 transition-colors hover:bg-base-200/50"
          >
            <td class="py-3 pr-4 font-medium">
              <.link
                patch={~p"/dashboard?#{[router_id: row.id, range: @range]}"}
                class="group-hover:text-primary hover:underline"
              >
                {row.name} <.icon name="hero-chevron-right-mini" class="size-4" />
              </.link>
            </td>
            <td class="pr-4"><.signal kind={row.health} /></td>
            <td>
              <%= if row.current.total_requests > 0 do %>
                <span class="font-medium">{RequestComponents.delivery_rate(row.current)}</span>
                <span class="ml-1 text-xs text-base-content/65">
                  {row.current.successful_requests} of {row.current.total_requests}
                </span>
              <% else %>
                —
              <% end %>
            </td>
            <td>{Charts.format_ms(row.current.p95)}</td>
            <td>
              {cond do
                row.current.total_requests == 0 -> "—"
                row.current.priced < row.current.total_requests -> "Unknown"
                true -> Charts.format_usd(row.current.total_cost_usd)
              end}
            </td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end

  defp signal(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-2 font-medium">
      <span class={[
        "size-2 rounded-full",
        case @kind do
          :failed -> "bg-error"
          :delivered -> "bg-success"
          :idle -> "bg-base-content/30"
          _ -> "bg-warning"
        end
      ]}>
      </span>
      {case @kind do
        :failed -> "Delivery failures"
        :delivered -> "All delivered"
        :slow -> "Slower responses"
        :recovered -> "Fallbacks recovered"
        :idle -> "No traffic"
        :quiet -> "Unusually quiet"
      end}
    </span>
    """
  end

  def health(assigns) do
    assigns = assign(assigns, :stats, assigns.row.current)

    ~H"""
    <div
      :if={@row.health != :idle}
      id="health-summary"
      class="mb-4 flex flex-wrap items-baseline gap-x-4 gap-y-1 text-sm"
    >
      <.signal kind={@row.health} />
      <span class="text-base-content/70">
        <%= if @row.typical do %>
          No requests in 15 minutes. The same interval saw {typical(@row.typical)} requests on each of the last seven days.
        <% else %>
          {@stats.error_requests} failed · {@stats.fallback_requests} recovered across {@stats.total_requests} {if @stats.total_requests ==
                                                                                                                     1,
                                                                                                                   do:
                                                                                                                     "request",
                                                                                                                   else:
                                                                                                                     "requests"}
        <% end %>
      </span>
      <span :if={@row.prior.measured > 0 && @stats.measured > 0} class="text-base-content/70">
        p95 {Charts.format_ms(@stats.p95)} vs {Charts.format_ms(@row.prior.p95)} in the previous {@range}
      </span>
      <a :if={@incidents} href="#incidents" class="ml-auto font-medium text-primary hover:underline">
        Investigate ↓
      </a>
      <.link
        :if={@row.typical}
        navigate={~p"/logs?router_id=#{@row.id}"}
        class="font-medium text-primary hover:underline"
      >
        Inspect history →
      </.link>
    </div>
    """
  end

  defp typical({n, n}), do: n
  defp typical({lo, hi}), do: "#{lo}–#{hi}"

  def incidents(assigns) do
    ~H"""
    <section
      id="incidents"
      class="mb-5 scroll-mt-20 rounded-2xl border border-base-300 bg-base-100 px-5 py-4"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h2 class="font-semibold">Incidents</h2>
        <span class="text-xs text-base-content/65">
          Up to 8 recent groups · Over 10 minutes between issues starts a new group
        </span>
      </div>
      <p :if={@empty} class="mt-2 text-sm text-base-content/70">
        No failures or recoveries recorded in this window.
      </p>
      <div id="incident-list" phx-update="stream" class="divide-y divide-base-300/70">
        <details :for={{id, item} <- @rows} id={id} class="group py-2 text-sm">
          <summary class="flex cursor-pointer flex-wrap items-baseline gap-x-3 gap-y-1 py-1">
            <.icon
              name="hero-chevron-right-mini"
              class="size-4 self-center text-base-content/60 transition-transform group-open:rotate-90"
            />
            <span :if={@fleet} class="font-medium">{item.name}</span>
            <span class="font-medium">
              {if item.providers == 1, do: item.provider, else: "Multiple providers"}
              {if item.codes == 1 && item.code != "", do: " · HTTP #{item.code}"}
            </span>
            <span class="text-base-content/65">
              {stamp(item.first)}{if item.last != item.first, do: " – #{stamp(item.last)}"} UTC
            </span>
            <span class="ml-auto tabular-nums">
              {item.affected} affected · {item.recovered} recovered · {item.affected - item.recovered} failed
            </span>
          </summary>
          <div class="ml-7 mt-1 flex flex-wrap items-center justify-between gap-2 text-xs text-base-content/70">
            <p class="w-full font-medium text-base-content">
              {item.impact.requests} {if item.impact.requests == 1, do: "request", else: "requests"} in this interval · p95 {Charts.format_ms(
                item.impact.p95
              )} · {if item.impact.priced == item.impact.requests,
                do: Charts.format_usd(item.impact.cost),
                else: "Unknown"} metered spend
            </p>
            <span>
              {if item.recent,
                do: "Issue observed in the past 10 minutes.",
                else: "No further issues within 10 minutes."} Grouped by router and time. Provider and HTTP status refer to the first attempt when recorded.
            </span>
            <.link
              navigate={
                ~p"/logs?#{[router_id: item.router_id, failures: true, from: DateTime.to_iso8601(item.first), to: DateTime.to_iso8601(DateTime.add(item.last, 1, :microsecond))]}"
              }
              class="font-medium text-primary hover:underline"
            >
              Inspect affected requests →
            </.link>
          </div>
        </details>
      </div>
    </section>
    """
  end

  defp stamp(dt), do: Calendar.strftime(dt, "%b %-d, %H:%M:%S")

  def drivers(assigns) do
    ~H"""
    <section
      :if={@rows not in [:no_history, []]}
      id="spend-drivers"
      class="mb-4 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
    >
      <h3 class="font-semibold">
        What changed in {if @basis == "list", do: "list cost", else: "spend"}?
      </h3>
      <%= if @rows == :incomplete do %>
        <p class="mt-1 text-base-content/70">
          Pricing is incomplete. Some requests in these two periods have no recorded price.
        </p>
      <% else %>
        <p class="mt-1 text-xs text-base-content/65">
          Largest changes by served model compared with the previous {@range}. Open a model to compare its requests across both periods.
        </p>
        <.link
          :for={row <- @rows}
          navigate={driver_path(@router, row, @since, @until)}
          class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1 py-1 hover:text-primary"
        >
          <span class="font-medium">{row.model || "Unknown model"}</span>
          <span class="text-xs text-base-content/65">{row.provider}</span>
          <span class="ml-auto text-xs tabular-nums text-base-content/70">
            <span :if={row.previous_tokens && row.tokens} class="mr-3">
              {Charts.format_compact(row.previous_tokens)} → {Charts.format_compact(row.tokens)} tokens
            </span>
            {row.previous} → {row.count} requests
          </span>
          <strong class="tabular-nums">
            {if Decimal.positive?(row.delta), do: "+", else: "−"}{Charts.format_usd(
              Decimal.abs(row.delta)
            )}
          </strong>
          <.icon name="hero-chevron-right-mini" class="size-4" />
        </.link>
      <% end %>
    </section>
    """
  end

  defp driver_path(router, row, since, until) do
    prior = DateTime.add(since, DateTime.diff(since, until), :second)

    params =
      [
        router_id: router.id,
        provider: row.provider,
        model: row.model,
        from: DateTime.to_iso8601(prior),
        to: DateTime.to_iso8601(until)
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    ~p"/logs?#{params}"
  end
end
