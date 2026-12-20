defmodule DodoRouterWeb.InvestigationComponents do
  use DodoRouterWeb, :html
  alias DodoRouter.Applications.Investigation

  def summary(snapshot) do
    rows = snapshot.rows

    %{
      total: Enum.sum_by(rows, & &1.current.total_requests),
      succeeded: Enum.sum_by(rows, & &1.current.successful_requests),
      recovered: Enum.sum_by(rows, & &1.current.fallback_requests),
      failed: Enum.sum_by(rows, & &1.current.error_requests),
      priced: Enum.sum_by(rows, & &1.current.priced),
      cost:
        Enum.reduce(rows, Decimal.new(0), fn row, acc ->
          Decimal.add(acc, row.current.total_cost_usd || 0)
        end),
      previous: Enum.sum_by(rows, & &1.prior.total_requests),
      hours: snapshot.hours,
      peak: Enum.max_by(snapshot.hours, & &1.total).total,
      signals: Enum.filter(rows, &(&1.health in [:quiet, :slow])) |> Enum.take(3),
      incidents: length(snapshot.incidents)
    }
  end

  def overview(assigns) do
    ~H"""
    <section id="production-health" class="iv-panel">
      <div class="iv-line">
        <h2>Production · Last 24 hours</h2>
        <.link navigate={~p"/logs?#{[application_id: @app.id, range: "24h"]}"}>
          Search requests <.icon name="hero-arrow-up-right" class="size-4" />
        </.link>
      </div>
      <%= if @health.total == 0 do %>
        <h3 class="mt-5 text-2xl font-semibold">No production requests in the last 24 hours</h3>
        <p class="mt-2 text-sm">
          Send a request through a connected route to see its timing and outcome here.
        </p>
        <.link class="btn btn-sm mt-4" navigate={~p"/applications/#{@app.id}/routing"}>
          View connection details
        </.link>
      <% else %>
        <div class="iv-line mt-3">
          <div>
            <h3>{@health.succeeded} of {@health.total} succeeded</h3>
            <p class="text-slate-300 text-sm">
              {if @health.previous > 0,
                do: "#{requests(@health.previous)} in the previous 24 hours",
                else: "No requests in the previous 24 hours"}
            </p>
          </div>
          <div class="iv-key">
            <span>{@health.succeeded - @health.recovered} direct</span>
            <span>{@health.recovered} recovered</span>
            <span>{@health.failed} failed</span>
          </div>
        </div>
        <div id="traffic-hours">
          <%= for h <- @health.hours do %>
            <%= if h.total > 0 do %>
              <.link
                navigate={
                  ~p"/logs?#{[application_id: @app.id, from: DateTime.to_iso8601(h.from), to: DateTime.to_iso8601(h.to)]}"
                }
                aria-label={label(h)}
                title={label(h)}
              >
                <i
                  :for={
                    {kind, n} <- [
                      {"direct", h.total - h.failed - h.recovered},
                      {"recovered", h.recovered},
                      {"failed", h.failed}
                    ]
                  }
                  :if={n > 0}
                  class={kind}
                  style={"height: #{100*n/@health.peak}%"}
                />
              </.link>
            <% else %>
              <span title={label(h)}></span>
            <% end %>
          <% end %>
        </div>
        <div class="iv-axis">
          <span :for={tick <- ["24h ago", "18h", "12h", "6h", "Now"]}>{tick}</span>
        </div>
        <.link
          navigate={~p"/applications/#{@app.id}/costs"}
          class="text-xs inline-flex items-center gap-1 mt-4"
        >
          {if @health.priced > 0,
            do:
              "$#{Decimal.to_string(Decimal.round(@health.cost, 5), :normal)} estimated · #{@health.priced} of #{@health.total} priced",
            else: "Cost unavailable · No priced requests"}
          <.icon name="hero-arrow-right" class="size-3" />
        </.link>
      <% end %>
    </section>
    <div :for={row <- @health.signals} class="iv-line iv-card">
      <span><strong>{row.name}</strong> · {signal(row)}</span>
      <.link
        class="text-primary"
        navigate={~p"/applications/#{@app.id}/costs/details?router_id=#{row.id}"}
      >
        Route performance →
      </.link>
    </div>
    <section :if={@health.incidents > 0} class="iv-card">
      <div class="iv-line">
        <h2>Recent incidents</h2>
        <.link
          :if={@health.failed > 0}
          class="text-primary"
          navigate={~p"/logs?#{[application_id: @app.id, status: "error", range: "24h"]}"}
        >
          All failed requests →
        </.link>
      </div>
      <div id="recent-incidents" phx-update="stream">
        <.link
          :for={{dom, e} <- @episodes}
          id={dom}
          class="iv-row"
          patch={~p"/applications/#{@app.id}?#{Investigation.params(e)}" <> "#investigation"}
        >
          <span class="iv-dot" data-error={to_string(e.affected > e.recovered)}></span>
          <span class="flex-1 min-w-0">
            <strong>{e.name}</strong>
            <small>
              <.local_time id={dom <> "-time"} datetime={e.last} format="datetime" />
              · {if e.providers == 1, do: e.provider, else: "Multiple providers"}{if e.codes == 1 and
                                                                                       e.code not in [
                                                                                         nil,
                                                                                         ""
                                                                                       ],
                                                                                     do:
                                                                                       " · HTTP #{e.code}"}
            </small>
          </span>
          <span>
            {e.affected - e.recovered} failed · {e.recovered} recovered<small>{e.affected} of {e.impact.requests} requests in window</small>
          </span>
          <span class="text-primary font-medium">
            Investigate <.icon name="hero-chevron-right" class="size-4" />
          </span>
        </.link>
      </div>
    </section>
    """
  end

  defp requests(1), do: "1 request"
  defp requests(n), do: "#{n} requests"

  defp label(h),
    do:
      "#{Calendar.strftime(h.from, "%b %d %H:%M")}–#{Calendar.strftime(h.to, "%H:%M")} UTC · #{requests(h.total)} · #{h.failed} failed · #{h.recovered} recovered"

  defp signal(%{health: :quiet, typical: {low, high}}),
    do: "No requests in 15 minutes. Usually #{low}–#{high} at this time."

  defp signal(row),
    do:
      "P95 latency rose from #{round(row.prior.p95)} to #{round(row.current.p95)} ms over #{row.current.measured} measured requests."

  def incident(assigns) do
    assigns =
      assign(
        assigns,
        :params,
        Map.put(Investigation.params(assigns.incident), :page, assigns.incident.page)
      )

    ~H"""
    <section id="investigation" class="iv-card">
      <div class="iv-line">
        <.link patch={~p"/applications/#{@app.id}"} id="close-investigation" class="text-primary">
          ← Back to overview
        </.link>
        <.link
          class="text-primary"
          navigate={
            ~p"/logs?#{[application_id: @app.id, router_id: @incident.router_id, from: @params.first, to: DateTime.to_iso8601(DateTime.add(@incident.last, 1, :microsecond))]}"
          }
        >
          {requests(@incident.total)} in window →
        </.link>
      </div>
      <h2 class="mt-6">{@incident.route}</h2>
      <p class="text-sm opacity-70">
        <.local_time id="incident-start" datetime={@incident.first} format="datetime" />
        <span :if={
          DateTime.truncate(@incident.first, :second) != DateTime.truncate(@incident.last, :second)
        }>
          – <.local_time id="incident-end" datetime={@incident.last} format="datetime" />
        </span>
      </p>
      <h3 class="mt-3">{@incident.failed} failed · {@incident.recovered} recovered</h3>
      <p class="text-sm">
        {@incident.failed + @incident.recovered} of {@incident.total} requests affected · {@incident.sessions} linked {if @incident.sessions ==
                                                                                                                            1,
                                                                                                                          do:
                                                                                                                            "conversation",
                                                                                                                          else:
                                                                                                                            "conversations"}
      </p>
      <div class="flex flex-wrap gap-2 mt-4">
        <span :for={r <- @incident.reasons} class="badge badge-soft">{r.label} · {r.count}</span>
      </div>
      <p class="text-xs opacity-70 mt-2">
        Reasons reflect the first attempt when recorded. Recovered requests succeeded on a fallback.
      </p>
      <h2 class="mt-8">Affected requests</h2>
      <div id="affected-requests" phx-update="stream">
        <div :for={{dom, r} <- @requests} id={dom} class="iv-row">
          <span class="iv-dot" data-error={to_string(r.status == "error")}></span>
          <div class="flex-1 min-w-0">
            <strong>{r.title}</strong>
            <small>
              <.local_time id={dom <> "-time"} datetime={r.at} format="time_ms" />
              · {if r.latency_ms, do: "#{r.latency_ms} ms", else: "Timing unavailable"}
            </small>
          </div>
          <div class="flex-1 min-w-0">
            {if r.status == "error", do: "Failed", else: "Recovered"} · {r.reason}
            <small>
              {r.provider || "Unknown provider"} {r.model}<span :if={r.status == "fallback"}> → {r.served_provider} {r.served_model}</span>
            </small>
          </div>
          <div class="flex flex-wrap gap-3 items-center">
            <.link
              :if={r.session_id}
              class="text-primary font-semibold"
              navigate={
                ~p"/sessions/#{r.session_id}/timeline?#{Map.merge(@params, %{application_id: @app.id, request_id: r.id})}"
              }
            >
              Conversation →
            </.link>
            <.link
              :if={r.session_id}
              class="btn btn-sm"
              navigate={~p"/sessions/#{r.session_id}/timeline?#{Map.merge(@params, %{application_id: @app.id, request_id: r.id})}" <> "#try-change"}
            >
              Try a change
            </.link>
            <.link
              class="btn btn-sm"
              navigate={
                ~p"/logs/#{r.id}?#{[application_id: @app.id, tab: "trace", return_to: incident_path(@app, @params)]}"
              }
            >
              Request
            </.link>
          </div>
        </div>
      </div>
      <div :if={@incident.more or @incident.page > 1} class="iv-line mt-3">
        <.link
          :if={@incident.page > 1}
          patch={incident_path(@app, %{@params | page: @incident.page - 1})}
        >
          ← Newer
        </.link>
        <span>Page {@incident.page}</span>
        <.link :if={@incident.more} patch={incident_path(@app, %{@params | page: @incident.page + 1})}>
          Older →
        </.link>
      </div>
    </section>
    """
  end

  defp incident_path(app, params), do: ~p"/applications/#{app.id}?#{params}" <> "#investigation"
end
