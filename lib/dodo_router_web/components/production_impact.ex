defmodule DodoRouterWeb.ProductionImpact do
  @moduledoc "Observed proxy traffic on either side of one routing decision."
  use DodoRouterWeb, :html
  alias DodoRouterWeb.Components.Charts

  attr :report, :map, required: true
  attr :app_id, :string, required: true

  def panel(assigns) do
    assigns =
      assign(assigns,
        windows: [
          {"before", "Before", assigns.report.before},
          {"after", "After", assigns.report.after}
        ]
      )

    ~H"""
    <section
      id="production-impact"
      aria-labelledby="impact-title"
      class="rounded-2xl border border-base-300 bg-base-100 p-5 space-y-4"
    >
      <header class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 id="impact-title" class="text-lg font-semibold tracking-tight">Production impact</h2>
          <p class="text-sm text-base-content/65">
            {duration(@report.window_ms)} on either side of the change · UTC
          </p>
        </div>
        <span class={[
          "badge badge-sm",
          if(@report.status == "live", do: "badge-success badge-soft", else: "badge-ghost")
        ]}>
          {status(@report.status)}
        </span>
      </header>
      <div
        :if={@report.status == "live" && @report.after.requests == 0}
        id="awaiting-traffic"
        class="flex items-center gap-3 rounded-xl bg-primary/5 p-4 text-sm"
      >
        <.icon name="hero-clock" class="size-5 shrink-0 text-primary" />
        <div>
          <strong>No production requests logged in the after window yet.</strong>
          <p :if={@report.window_ms < 86_400_000}>
            Refresh after requests finish. The comparison window may be limited by a nearby change.
          </p>
        </div>
      </div>
      <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <.link
          :for={{id, label, side} <- @windows}
          id={"impact-#{id}-logs"}
          navigate={
            ~p"/logs?#{[application_id: @app_id, router_id: @report.router_id, from: side.from, to: side.to]}"
          }
          class="group rounded-xl border border-base-300 p-3 transition hover:border-primary/40 hover:bg-primary/5"
        >
          <div class="flex items-center justify-between text-sm font-medium">
            <span>{label} · {count_label(side.requests)}</span>
            <span class="text-xs text-primary group-hover:underline">
              Logs <.icon name="hero-arrow-up-right" class="size-3" />
            </span>
          </div>
          <p class="mt-1 text-xs tabular-nums text-base-content/60">
            {stamp(side.from)} – {stamp(side.to)}
          </p>
          <p :if={side.crossing > 0} class="mt-1 text-xs text-base-content/65">
            {side.crossing} of {side.requests} may have started earlier
          </p>
          <p :if={side.missing_latency > 0} class="mt-1 text-xs text-base-content/65">
            Duration missing for {side.missing_latency} of {side.requests}
          </p>
        </.link>
      </div>
      <div :if={@report.before.requests + @report.after.requests > 0} class="overflow-x-auto">
        <table class="w-full text-sm tabular-nums">
          <thead>
            <tr class="text-xs text-base-content/60">
              <th scope="col" class="py-2 text-left font-medium">Measure</th>
              <th
                :for={{_, label, _} <- @windows}
                scope="col"
                class="w-[31%] py-2 text-right font-medium"
              >
                {label}
              </th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={
                {key, label} <- [
                  failed: "Failed",
                  recovered: "Recovered by fallback",
                  median_wait_ms: "Median first byte",
                  mean_list_cost_usd: "Mean list cost"
                ]
              }
              id={"impact-#{key}"}
              class="border-t border-base-300"
            >
              <th scope="row" class="py-3 text-left font-medium">{label}</th>
              <td :for={{_, _, side} <- @windows} class="py-3 pl-2 text-right">
                <p class="font-semibold">{metric(side, key)}</p>
                <p
                  :if={side == @report.after && @report.before.requests > 0 && side.requests > 0}
                  class="text-xs text-base-content/75"
                >
                  {delta(@report.before, side, key)}
                </p>
                <p class="text-xs text-base-content/60">{coverage(side, key)}</p>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="space-y-1 text-xs leading-relaxed text-base-content/65">
        <p :for={note <- @report.notes}>{note}</p>
      </div>
    </section>
    """
  end

  defp status("live"), do: "Still live"
  defp status("superseded"), do: "Superseded"
  defp status("unverified"), do: "Unverified"

  defp duration(ms) when ms >= 3_600_000 and rem(ms, 3_600_000) == 0, do: "#{div(ms, 3_600_000)}h"

  defp duration(ms) when ms >= 3_600_000,
    do: "#{div(ms, 3_600_000)}h #{rem(div(ms, 60_000), 60)}m"

  defp duration(ms) when ms >= 60_000, do: "#{div(ms, 60_000)}m #{rem(div(ms, 1000), 60)}s"
  defp duration(ms), do: Charts.format_ms(ms)

  defp stamp(value) do
    {:ok, at, _} = DateTime.from_iso8601(value)
    Calendar.strftime(at, "%b %d, %H:%M:%S")
  end

  defp count_label(0), do: "No requests"
  defp count_label(1), do: "1 request"
  defp count_label(n), do: "#{n} requests"

  defp metric(%{requests: 0}, _), do: "—"

  defp metric(side, key) when key in [:failed, :recovered] do
    case 100 * side[key] / side.requests do
      zero when zero == 0 -> "0%"
      tiny when tiny < 0.01 -> "<0.01%"
      pct -> "#{Float.round(pct, 2)}%"
    end
  end

  defp metric(%{timed: 0}, :median_wait_ms), do: "—"
  defp metric(side, :median_wait_ms), do: Charts.format_ms(side.median_wait_ms)
  defp metric(%{priced: 0}, :mean_list_cost_usd), do: "—"
  defp metric(side, :mean_list_cost_usd), do: Charts.format_usd(side.mean_list_cost_usd)

  defp delta(a, b, k) when k in [:failed, :recovered] do
    signed(100 * (b[k] / b.requests - a[k] / a.requests), " pp")
  end

  defp delta(a, b, k) do
    if is_number(a[k]) and is_number(b[k]) and a[k] > 0, do: signed(100 * (b[k] / a[k] - 1), "%")
  end

  defp signed(n, unit) do
    cond do
      n == 0 -> "Unchanged"
      abs(n) < 0.01 -> if(n < 0, do: "Down <0.01", else: "Up <0.01") <> unit
      true -> if(n > 0, do: "+", else: "") <> to_string(Float.round(n, 2)) <> unit
    end
  end

  defp coverage(%{requests: 0}, _), do: nil

  defp coverage(side, :median_wait_ms),
    do: "#{side.timed} of #{side.requests - side.failed} responses timed"

  defp coverage(side, :mean_list_cost_usd), do: "#{side.priced} of #{side.requests} priced"
  defp coverage(side, key), do: "#{side[key]} of #{side.requests}"
end
