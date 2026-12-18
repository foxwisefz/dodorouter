defmodule DodoRouterWeb.SessionLive.Show do
  use DodoRouterWeb, :live_view

  alias DodoRouter.{Activity, Logs}
  alias DodoRouter.Logs.CacheRegression
  alias DodoRouter.Logs.SessionInsights
  alias DodoRouter.Logs.MessageNormalizer
  alias DodoRouter.Routers
  alias DodoRouter.TextDiff
  alias DodoRouterWeb.Components.Charts
  alias DodoRouterWeb.SessionLive.{GeminiTurn, VoiceDetails}

  @per_page 100

  @impl true
  def mount(%{"router_id" => router_id, "session_id" => session_id}, _session, socket) do
    router = Routers.get_router!(socket.assigns.current_user, router_id)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(DodoRouter.PubSub, "router:#{router.id}:logs")
    end

    socket =
      socket
      |> assign(:router, router)
      |> assign(:session_id, session_id)
      |> assign(:page_title, "Session #{session_id}")
      |> assign(:editing_name, false)
      |> assign(:details_open, false)
      |> assign(paused: false, unread: 0, oldest: false)
      |> assign(:pending_ids, MapSet.new())
      |> stream_configure(:pending_turns, dom_id: &"in-flight-#{&1.request_id}")
      |> stream(:pending_turns, [])
      |> stream_configure(:session_rows, dom_id: &"turn-#{&1.log.id}")

    pending = Activity.list_pending([router.id]) |> Enum.reverse()
    {:ok, Enum.reduce(pending, socket, &add_pending/2)}
  end

  def mount(_params, _socket_session, socket) do
    {:ok, redirect(socket, to: ~p"/routers")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    view = if params["view"] == "events", do: "events", else: "conversation"
    page = page_number(params["page"])
    oldest = params["order"] == "oldest"
    # The voice reader already has the event order and both log destinations.
    # Switching views should keep the reader's place and open disclosures.
    if socket.assigns[:voice_only] && page == socket.assigns.page &&
         oldest == socket.assigns.oldest && socket.assigns.unread == 0 do
      {:noreply, assign(socket, :view, view)}
    else
      {:noreply,
       socket |> assign(page: page, view: view, oldest: oldest, unread: 0) |> load_data()}
    end
  end

  @impl true
  def handle_info({:log_pending, log}, socket) do
    {:noreply, log |> add_pending(socket) |> sync_voice_mode()}
  end

  def handle_info({:log_pending_removed, %{router_id: router_id, request_id: id}}, socket) do
    if router_id == socket.assigns.router.id do
      {:noreply, socket |> remove_pending(id) |> sync_voice_mode()}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:log_created, log}, socket) do
    if log.router_id == socket.assigns.router.id && log.session_id == socket.assigns.session_id do
      socket = remove_pending(socket, log.request_id)

      if socket.assigns.paused || socket.assigns.unread > 0 || socket.assigns.page > 1 ||
           (socket.assigns.oldest && socket.assigns.stats.request_count >= @per_page) do
        {:noreply, update(socket, :unread, &(&1 + 1))}
      else
        {:noreply, load_data(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("reading", %{"paused" => paused}, socket) when is_boolean(paused) do
    {:noreply, assign(socket, :paused, paused)}
  end

  def handle_event("latest", _, socket) do
    a = socket.assigns

    {:noreply,
     socket
     |> assign(paused: false)
     |> push_patch(to: session_path(a.router, a.session_id, 1, a.view, false))}
  end

  def handle_event("toggle_details", _params, socket) do
    {:noreply, assign(socket, :details_open, !socket.assigns.details_open)}
  end

  def handle_event("edit_name", _params, socket) do
    {:noreply, assign(socket, :editing_name, true)}
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, :editing_name, false)}
  end

  def handle_event("save_name", %{"session_name" => session_name}, socket) do
    router = socket.assigns.router
    session_id = socket.assigns.session_id

    Logs.update_session_name(router, session_id, session_name)

    {:noreply,
     socket
     |> assign(:editing_name, false)
     |> assign(:session_name, session_name)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div
        id={if @has_voice_turns, do: "voice-session", else: "session-detail"}
        data-view={@view}
        phx-hook="SessionReader"
        data-order={if @oldest, do: "oldest", else: "newest"}
      >
        <header class="session-masthead">
          <nav aria-label="Breadcrumb" class="session-crumbs">
            <.link navigate={~p"/routers/#{@router.id}"}>{@router.name}</.link>
            <.icon name="hero-chevron-right" class="size-3" />
            <.link navigate={~p"/routers/#{@router.id}/sessions"}>Sessions</.link>
            <.link
              id="open-timeline"
              navigate={~p"/sessions/#{@session_id}/timeline"}
              class="btn btn-sm btn-primary ml-auto"
            >
              <.icon name="hero-queue-list" class="size-4" /> Cross-router timeline
            </.link>
          </nav>
          <div class="session-identity">
            <div :if={@has_voice_turns} class="session-mark" aria-hidden="true">
              <.icon name="hero-microphone" class="size-6" />
            </div>
            <div class="session-identity-text">
              <%= if @editing_name do %>
                <.form
                  for={%{}}
                  id="session-name-form"
                  phx-submit="save_name"
                  class="session-name-form"
                >
                  <.input
                    type="text"
                    name="session_name"
                    value={@session_name || ""}
                    id="session-name-input"
                    aria-label="Session name"
                    placeholder="Session name"
                    phx-mounted={JS.focus()}
                  />
                  <button type="submit" class="btn btn-sm btn-primary">Save</button>
                  <button type="button" phx-click="cancel_edit" class="btn btn-sm btn-ghost">
                    Cancel
                  </button>
                </.form>
              <% else %>
                <div class="session-title-line">
                  <h1>
                    {if @session_name not in [nil, ""],
                      do: @session_name,
                      else:
                        @suggested_title ||
                          session_title(@voice_only, @stats)}
                  </h1>
                  <button
                    :if={@stats.request_count > 0}
                    type="button"
                    phx-click="edit_name"
                    class="session-icon-button"
                    aria-label="Edit session name"
                    title="Edit session name"
                  >
                    <.icon name="hero-pencil" class="size-3.5" />
                  </button>
                </div>
              <% end %>
              <div class="session-metadata">
                <button
                  id="copy-session-id"
                  type="button"
                  phx-hook="CopyButton"
                  phx-update="ignore"
                  data-copy={@session_id}
                  aria-label={"Copy session ID #{@session_id}"}
                  title="Copy session ID"
                  class="session-id"
                >
                  <span>{@session_id}</span>
                  <.icon name="hero-square-2-stack" class="size-3.5 shrink-0" />
                </button>
                <span :if={@stats.first_request} class="session-meta-separator" aria-hidden="true">
                  ·
                </span>
                <.local_time
                  id="session-first-record"
                  datetime={@stats.first_request}
                  format="datetime"
                />
              </div>
            </div>
          </div>
        </header>
        <div :if={!@has_voice_turns} class="session-totals grid grid-cols-2 md:grid-cols-5 gap-3 mb-6">
          <Charts.stat_tile
            id="session-requests"
            label="Requests"
            value={to_string(@stats.request_count)}
          />
          <Charts.stat_tile
            id="session-cost"
            label="Cost"
            value={format_usd(@stats.total_cost_usd)}
            subtext={
              if would_be_cost(@stats), do: "~#{format_usd(would_be_cost(@stats))} at API rates"
            }
          />
          <Charts.stat_tile
            id="session-tokens"
            label="Total Tokens"
            value={Charts.format_compact(@stats.total_tokens || 0)}
          />
          <Charts.stat_tile
            id="session-latency"
            label="p95 Latency"
            value={format_latency(@latency_percentiles.p95)}
            subtext={
              if @latency_percentiles.p50, do: "p50 #{format_latency(@latency_percentiles.p50)}"
            }
          />
          <Charts.stat_tile
            id="session-success"
            label="Success Rate"
            value={
              if @stats.request_count > 0,
                do:
                  DodoRouterWeb.RequestComponents.delivery_rate(%{
                    total_requests: @stats.request_count,
                    successful_requests: @stats.successful_requests || 0
                  }),
                else: "—"
            }
          />
        </div>

        <div class="mb-4 flex items-center justify-between gap-3">
          <span class="text-sm text-base-content/65">
            {ngettext("%{count} failure", "%{count} failures", @stats.error_requests)} in {ngettext(
              "%{count} request",
              "%{count} requests",
              @stats.request_count
            )}
          </span>
          <span id="request-copy-result" class="text-xs text-primary"></span>
          <details id="investigation-help" class="text-xs text-base-content/70">
            <summary class="cursor-pointer">Keyboard shortcuts (?)</summary>
            J/K select · Enter opens · T traces · C copies request ID
          </details>
          <div class="join">
            <.link
              :for={oldest <- [false, true]}
              id={if oldest, do: "order-oldest", else: "order-newest"}
              data-session-order={if oldest, do: "oldest", else: "newest"}
              patch={session_path(@router, @session_id, 1, @view, oldest)}
              class={["join-item btn btn-sm", @oldest == oldest && "btn-neutral"]}
            >
              {if oldest, do: "Oldest first", else: "Newest first"}
            </.link>
          </div>
        </div>
        <button
          :if={@unread > 0}
          type="button"
          id="show-latest"
          phx-click="latest"
          class="btn btn-primary fixed top-20 left-1/2 z-30 rounded-full shadow-lg"
        >
          {ngettext("%{count} new exchange", "%{count} new exchanges", @unread)} ↑
        </button>
        <.activity
          :if={@stats.request_count > 1}
          points={@activity}
          overview={@overview}
          count={@stats.request_count}
          router={@router}
          session={@session_id}
          oldest={@oldest}
          page={@page}
          view={@view}
        />
        <div
          :if={@waits != []}
          id="tool-waits"
          class="mb-4 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
        >
          <h2 class="font-semibold">Longest tool waits on this page</h2>
          <p class="text-xs text-base-content/60">
            Observed call to matching result, including network and client time. Parallel waits may overlap.
          </p>
          <a :for={w <- @waits} href={"#turn-#{w.id}"} class="mt-2 block text-primary hover:underline">
            {w.name} · {format_ms(w.ms)} · Turn {w.index}
          </a>
        </div>
        <div
          class={@has_voice_turns && "voice-workspace"}
          data-details-open={to_string(@details_open)}
        >
          <button
            :if={@has_voice_turns}
            id="session-details-toggle"
            type="button"
            phx-click="toggle_details"
            aria-controls="session-details"
            aria-expanded={to_string(@details_open)}
          >
            <.icon name="hero-adjustments-horizontal" class="size-4" /> Session details
            <.icon name="hero-chevron-down" class="session-details-chevron size-3.5" />
          </button>
          <aside
            :if={@has_voice_turns}
            id="session-details"
            aria-label="Session details and turn navigation"
          >
            <VoiceDetails.panel
              stats={@stats}
              turns={@voice_turn_index}
              latency_percentiles={@latency_percentiles}
            />
          </aside>
          <div class={@has_voice_turns && "voice-reader-column"}>
            <.cache_regression_notice :if={@cache_regression} finding={@cache_regression} />
            
    <!-- What the session's input tokens were made of. Shares are pro-rata
       allocations of the billed totals (no provider tokenizer is public),
       so the percentages are the trustworthy part. -->
            <div :if={attribution_rows(@token_attribution) != []} class="mb-6">
              <h2 class="text-lg font-semibold mb-3">Context breakdown</h2>
              <div
                id="session-token-attribution"
                class="bg-base-100 border border-base-300 rounded-lg p-4 space-y-2 text-xs max-w-xl"
              >
                <div :for={row <- attribution_rows(@token_attribution)} class="space-y-0.5">
                  <div class="flex justify-between">
                    <span class="text-base-content/60">{row.label}</span>
                    <span class="font-mono">
                      {row.pct}% <span class="text-base-content/40">· ~{row.tokens}</span>
                      <span
                        :if={row.cached_pct > 0}
                        class="text-success"
                        title="Share of this segment that sat in the cacheable prefix"
                      >
                        {row.cached_pct}% cached
                      </span>
                    </span>
                  </div>
                  <div class="h-1 rounded-full bg-base-300/60 overflow-hidden">
                    <div class="h-full rounded-full bg-primary/70" style={"width: #{row.pct}%"}></div>
                  </div>
                  <div :if={row.by_tool != []} class="text-[10px] text-base-content/45 text-right">
                    {Enum.map_join(row.by_tool, " · ", fn {tool, tokens} -> "#{tool} ~#{tokens}" end)}
                  </div>
                </div>
                <p class="text-[10px] text-base-content/40 pt-1">
                  Summed across {@token_attribution["rows"]} requests · shares of
                  ~{@token_attribution["basis_tokens"]} billed input tokens, allocated pro-rata
                </p>
              </div>
            </div>

            <section
              aria-labelledby="session-conversation-heading"
              class={@has_voice_turns && "voice-reader"}
            >
              <h2
                id="session-conversation-heading"
                class={if @has_voice_turns, do: "sr-only", else: "text-lg font-semibold mb-1"}
              >
                {cond do
                  !@has_voice_turns -> "Requests"
                  @view == "events" -> "Event timeline"
                  true -> "Session conversation"
                end}
              </h2>
              <header :if={@has_voice_turns} class="voice-reader-bar">
                <nav class="voice-view-switch" aria-label="Session view">
                  <.link
                    id="view-conversation"
                    patch={session_path(@router, @session_id, @page, "conversation", @oldest)}
                    aria-current={if @view == "conversation", do: "page"}
                  >
                    <.icon name="hero-chat-bubble-left-right" class="size-4" /> Conversation
                  </.link>
                  <.link
                    id="view-events"
                    patch={session_path(@router, @session_id, @page, "events", @oldest)}
                    aria-current={if @view == "events", do: "page"}
                  >
                    <.icon name="hero-list-bullet" class="size-4" /> Event timeline
                  </.link>
                </nav>
                <span class="voice-turn-count">
                  {@stats.request_count} {cond do
                    @voice_only && MapSet.size(@pending_ids) > 0 ->
                      ngettext("completed turn", "completed turns", @stats.request_count)

                    @voice_only ->
                      ngettext("turn", "turns", @stats.request_count)

                    true ->
                      ngettext("request", "requests", @stats.request_count)
                  end}
                </span>
              </header>
              <div id="session-in-flight" phx-update="stream" aria-live="polite">
                <div
                  :for={{dom_id, pending} <- @streams.pending_turns}
                  id={dom_id}
                  class="flex flex-wrap items-center gap-x-2 gap-y-1 border-b border-base-300 bg-primary/5 px-5 py-3 text-sm"
                >
                  <span
                    aria-hidden="true"
                    class="size-2 shrink-0 rounded-full bg-primary motion-safe:animate-pulse"
                  >
                  </span>
                  <span class="font-semibold">{GeminiTurn.label(pending)}</span>
                  <span>In flight</span>
                  <span class="break-all text-xs text-base-content/70">{pending.final_model}</span>
                </div>
              </div>
              <div class={@has_voice_turns && "voice-reader-body"}>
                <div
                  id="session-timeline"
                  phx-update="stream"
                  class={if !@has_voice_turns, do: "space-y-2"}
                >
                  <%= for {dom_id, %{log: log, index: index, show_prompt?: show_prompt?, growth: growth, cost_multiple: cost_multiple}} <- @streams.session_rows do %>
                    <GeminiTurn.turn
                      :if={GeminiTurn.matches?(log)}
                      id={dom_id}
                      log={log}
                      show_prompt?={show_prompt?}
                      label={if @voice_only, do: "Turn #{index}", else: GeminiTurn.label(log)}
                      href={~p"/logs/#{log.id}?#{[return_to: @conversation_path <> "#" <> dom_id]}"}
                      events_href={~p"/logs/#{log.id}?#{[return_to: @events_path <> "#" <> dom_id]}"}
                    />
                    <article
                      :if={!GeminiTurn.matches?(log)}
                      data-request-id={log.request_id}
                      id={dom_id}
                      class={[
                        "rounded-xl border border-base-300 bg-base-100 text-sm transition-colors hover:border-primary/40",
                        log.status == "error" && "border-l-4 border-l-error",
                        log.status == "fallback" && "border-l-4 border-l-warning",
                        diverging_turn?(@cache_regression, log) && "ring-2 ring-warning/60"
                      ]}
                    >
                      <a
                        class="block px-4 py-3"
                        href={~p"/logs/#{log.id}?#{[return_to: @session_path <> "#" <> dom_id]}"}
                      >
                        <div class="flex items-center justify-between gap-4">
                          <span class="truncate font-semibold">
                            {last_message_preview(log) || "Request #{index}"}
                          </span>
                          <.local_time
                            id={"log-time-#{log.id}"}
                            datetime={log.inserted_at}
                            class="shrink-0 text-xs tabular-nums text-base-content/60"
                          />
                        </div>
                        <div class="mt-1.5 flex items-center gap-3 text-xs text-base-content/65 tabular-nums">
                          <.provider_logo
                            slug={normalize_slug(log.final_provider)}
                            class="size-4 shrink-0"
                          />
                          <span>{log.final_model} · {log.final_provider}</span>
                          <span :if={log.call_type}>{call_type_name(log.call_type)}</span>
                          <span
                            :if={log.status != "success"}
                            class={[
                              "rounded px-1.5 py-0.5 font-medium",
                              status_badge_class(log.status)
                            ]}
                          >
                            {case log.status do
                              "fallback" -> "Recovered"
                              "error" -> "Failed"
                              "pending" -> "In flight"
                              status -> status
                            end}
                            {if log.status == "error", do: log.http_status}
                          </span>
                          <span :if={diverging_turn?(@cache_regression, log)} class="text-warning">
                            Cache stopped hitting here
                          </span>
                          <span :if={growth} class="text-warning">
                            Input grew by {format_compact(growth)} tokens
                          </span>
                          <span
                            :if={cost_multiple}
                            class="text-warning"
                            title="Compared with all positive metered costs in this session"
                          >
                            {cost_multiple}× paid median
                          </span>
                          <span class="ml-auto">
                            {if log.latency_ms, do: format_latency(log.latency_ms)}
                          </span>
                          <span :if={log.total_tokens}>
                            {Charts.format_compact(log.total_tokens)} tokens
                          </span>
                          <.log_cost log={log} />
                          <.icon name="hero-chevron-right" class="size-4" />
                        </div>
                      </a>
                      <.answer_preview log={log} />
                    </article>
                  <% end %>
                </div>
              </div>
              <nav
                :if={@pages > 1}
                aria-label="Session timeline pages"
                class="flex items-center justify-center gap-3 mt-4"
              >
                <a
                  :if={@page > 1}
                  href={session_path(@router, @session_id, @page - 1, @view, @oldest)}
                  class="btn btn-sm btn-ghost"
                >
                  Previous
                </a>
                <span class="text-sm tabular-nums">Page {@page} of {@pages}</span>
                <a
                  :if={@page < @pages}
                  href={session_path(@router, @session_id, @page + 1, @view, @oldest)}
                  class="btn btn-sm btn-ghost"
                >
                  Next
                </a>
              </nav>
            </section>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # A broken cache prefix produces no error and no latency change — the only
  # symptom is the bill — so the session view has to say it out loud.
  attr :finding, :map, required: true

  defp cache_regression_notice(assigns) do
    assigns =
      assign(assigns, :diff, prefix_diff(assigns.finding.last_hit, assigns.finding.diverged_at))

    ~H"""
    <div class="mb-6 rounded-xl border border-warning/40 bg-warning/5 overflow-hidden">
      <div class="p-4">
        <div class="flex items-start gap-3">
          <.icon name="hero-exclamation-triangle" class="size-5 text-warning shrink-0 mt-0.5" />
          <div class="flex-1 min-w-0">
            <h3 class="font-semibold">The prompt cache stopped hitting</h3>
            <p class="text-sm text-base-content/70 mt-1">
              From
              <a href={"#turn-#{@finding.diverged_at.id}"} class="link link-warning font-medium">
                <.local_time
                  id="cache-diverged-time"
                  datetime={@finding.diverged_at.inserted_at}
                />
              </a>
              onward, {@finding.turns} turns read back the same
              <span class="font-mono">{@finding.pinned_read}</span>
              tokens while the conversation grew by
              <span class="font-mono">{@finding.uncached_growth}</span>
              — input that was re-sent at full price instead of being read back at a tenth of it.
            </p>
          </div>
        </div>

        <details :if={@diff} class="mt-3 group">
          <summary class="cursor-pointer text-sm font-medium text-base-content/70 hover:text-base-content select-none">
            What changed in the cached prefix
          </summary>
          <p class="text-xs text-base-content/50 mt-2">
            The region both requests share, which should have come back byte-identical.
          </p>
          <div class="mt-2 max-h-80 overflow-y-auto rounded-lg bg-base-100 border border-base-300 p-3">
            <.diff_block segments={@diff.segments} mono eq_class="text-base-content/40" />
          </div>
        </details>

        <p
          :if={Map.get(@finding.diverged_at, :cache_diagnosis)}
          id="cache-diagnosis"
          class="text-sm text-base-content/80 mt-3"
        >
          {@finding.diverged_at.cache_diagnosis["message"]}
        </p>
        <p
          :if={!@diff && !Map.get(@finding.diverged_at, :cache_diagnosis)}
          class="text-xs text-base-content/50 mt-3"
        >
          No prefix diff to show — the request bodies were not recorded, or the shared region is
          unchanged and the breakpoint moved for a reason outside the messages (a changed tool
          list, system prompt, or model).
        </p>
      </div>
    </div>
    """
  end

  defp diverging_turn?(nil, _log), do: false
  defp diverging_turn?(finding, log), do: finding.diverged_at.id == log.id

  # Per-request spend. Plan/subscription traffic bills nothing marginal, so
  # "$0" alone reads like missing data — show the would-have-cost instead.
  attr :log, :map, required: true

  defp log_cost(assigns) do
    actual = decimal_float(Map.get(assigns.log, :estimated_cost_usd))
    list = decimal_float(Map.get(assigns.log, :list_cost_usd))

    assigns =
      cond do
        actual > 0 -> assign(assigns, label: format_usd(actual), plan?: false)
        list > 0 -> assign(assigns, label: "~" <> format_usd(list), plan?: true)
        true -> assign(assigns, label: nil, plan?: false)
      end

    ~H"""
    <span
      :if={@label}
      class={["font-mono", @plan? && "text-base-content/35"]}
      title={@plan? && "Included in plan — cost at pay-as-you-go API rates"}
    >
      {@label}
    </span>
    """
  end

  # The pay-as-you-go figure, shown only when it exceeds what was actually
  # billed (i.e. some of the session ran on a plan/subscription key).
  defp would_be_cost(stats) do
    list = decimal_float(Map.get(stats, :total_list_cost_usd))

    if list > decimal_float(Map.get(stats, :total_cost_usd)), do: list
  end

  defp decimal_float(nil), do: 0.0
  defp decimal_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_float(n) when is_number(n), do: n / 1

  @attribution_labels [
    {"system", "System prompt"},
    {"tools", "Tool definitions"},
    {"history", "History"},
    {"tool_results", "Tool results"},
    {"file_contents", "File contents"}
  ]

  # Non-empty buckets of the session rollup, largest first — same shape the
  # log page renders per request, summed by Logs.session_token_attribution.
  defp attribution_rows(%{"buckets" => buckets, "basis_tokens" => basis})
       when is_integer(basis) and basis > 0 do
    for {key, label} <- @attribution_labels,
        bucket = buckets[key],
        is_map(bucket),
        (bucket["allocated_tokens"] || 0) > 0 do
      tokens = bucket["allocated_tokens"]

      %{
        label: label,
        tokens: tokens,
        pct: round(tokens / basis * 100),
        cached_pct: round((bucket["cached_tokens"] || 0) / tokens * 100),
        by_tool: bucket |> Map.get("by_tool", %{}) |> Enum.sort_by(fn {_t, n} -> -n end)
      }
    end
    |> Enum.sort_by(&(-&1.tokens))
  end

  defp attribution_rows(_rollup), do: []

  defp add_pending(
         %{
           call_type: "realtime",
           final_provider: provider,
           router_id: router_id,
           session_id: session_id
         } = log,
         %{assigns: %{router: %{id: router_id}, session_id: session_id}} = socket
       )
       when provider in ["google", "openai"] do
    socket
    |> update(:pending_ids, &MapSet.put(&1, log.request_id))
    |> stream_insert(:pending_turns, log)
  end

  defp add_pending(_log, socket), do: socket

  defp remove_pending(socket, id) do
    if MapSet.member?(socket.assigns.pending_ids, id) do
      socket
      |> update(:pending_ids, &MapSet.delete(&1, id))
      |> stream_delete_by_dom_id(:pending_turns, "in-flight-#{id}")
    else
      socket
    end
  end

  defp sync_voice_mode(socket) do
    assign(socket, voice_mode(socket.assigns.stats, socket.assigns.pending_ids))
  end

  defp session_title(false, _stats), do: "Session"
  defp session_title(true, %{request_count: 0}), do: "Voice session"
  defp session_title(true, %{gemini_turn_count: 0}), do: "OpenAI Realtime session"
  defp session_title(true, %{gemini_turn_count: n, request_count: n}), do: "Gemini Live session"
  defp session_title(true, _stats), do: "Voice session"

  defp voice_mode(stats, pending_ids) do
    has_voice = stats.voice_turn_count > 0 || MapSet.size(pending_ids) > 0

    %{
      has_voice_turns: has_voice,
      voice_only: has_voice && stats.voice_turn_count == stats.request_count
    }
  end

  defp load_data(socket) do
    router = socket.assigns.router
    session_id = socket.assigns.session_id

    stats = Logs.session_stats(router, session_id)
    pages = max(ceil(stats.request_count / @per_page), 1)
    page = min(socket.assigns.page, pages)
    # Keep comparisons and turn numbers chronological in either display order.
    oldest = socket.assigns.oldest

    page_logs = fn offset ->
      logs =
        Logs.list_logs_by_session(router, session_id,
          limit: @per_page,
          offset: offset,
          order: if(oldest, do: :asc, else: :desc)
        )

      if oldest, do: logs, else: Enum.reverse(logs)
    end

    first_page = page_logs.(0)
    skipped = (page - 1) * @per_page
    logs = if page == 1, do: first_page, else: page_logs.(skipped)
    offset = if oldest, do: skipped, else: max(stats.request_count - skipped - length(logs), 0)

    session_name =
      case List.last(first_page) do
        nil -> nil
        latest -> latest.session_name
      end

    # A turn can finish between the Activity snapshot and the database read.
    socket = Enum.reduce(logs, socket, fn log, acc -> remove_pending(acc, log.request_id) end)

    %{has_voice_turns: has_voice, voice_only: voice_only} =
      voice_mode(stats, socket.assigns.pending_ids)

    conversation_path = session_path(router, session_id, page, "conversation", oldest)
    events_path = session_path(router, session_id, page, "events", oldest)

    path =
      if voice_only || socket.assigns.view == "conversation",
        do: conversation_path,
        else: events_path

    socket
    |> assign(:stats, stats)
    |> assign(
      :suggested_title,
      socket.assigns[:suggested_title] ||
        if(stats.request_count > 0 && session_name in [nil, ""],
          do: SessionInsights.title(socket.assigns.current_scope, router, session_id)
        )
    )
    |> assign(
      :overview,
      if(stats.request_count > @per_page,
        do: SessionInsights.overview(socket.assigns.current_scope, router, session_id)
      )
    )
    |> assign(
      :waits,
      logs
      |> Enum.with_index(offset + 1)
      |> Enum.flat_map(fn {log, i} ->
        Enum.map(SessionInsights.waits(log), &Map.put(&1, :index, i))
      end)
      |> Enum.sort_by(& &1.ms, :desc)
      |> Enum.take(5)
    )
    |> assign(:has_voice_turns, has_voice)
    |> assign(:page, page)
    |> assign(:pages, pages)
    |> assign(
      :voice_turn_index,
      if(voice_only,
        do: VoiceDetails.turn_index(logs, offset, socket.assigns[:voice_turn_index] || []),
        else: []
      )
    )
    |> assign(:conversation_path, conversation_path)
    |> assign(:events_path, events_path)
    |> stream_timeline(logs, offset, voice_only, path)
    |> assign(:session_name, session_name)
    |> assign(:cache_regression, if(page == 1, do: cache_regression(first_page)))
    |> assign(:latency_percentiles, Map.take(stats, [:p50, :p95]))
    |> assign(:token_attribution, Logs.session_token_attribution(router, session_id))
  end

  # Completed logs are immutable here. On an ordinary append, keep the earlier
  # rows in the browser, including any disclosure the reader has opened.
  defp stream_timeline(socket, logs, offset, voice_only, path) do
    ids = Enum.map(logs, & &1.id)
    old_ids = socket.assigns[:timeline_ids] || []
    same_order? = List.starts_with?(ids, old_ids) && socket.assigns[:session_path] == path

    keep =
      if same_order? && socket.assigns[:voice_only] == voice_only, do: length(old_ids), else: 0

    before =
      if offset > 0 do
        case Logs.list_logs_by_session(socket.assigns.router, socket.assigns.session_id,
               limit: 1,
               offset: offset - 1
             ) do
          [prev] -> prev.prompt_tokens
          _ -> nil
        end
      end

    {rows, _state} =
      logs
      |> Enum.with_index(offset + 1)
      |> Enum.map_reduce({nil, before}, fn {log, index}, {last_prompt, prior} ->
        growth =
          if is_integer(prior) && is_integer(log.prompt_tokens) && prior > 0 &&
               log.prompt_tokens - prior >= 1024 && log.prompt_tokens >= prior * 1.5,
             do: log.prompt_tokens - prior

        prompt = GeminiTurn.system_prompt_key(log)

        row = %{
          log: log,
          growth: growth,
          cost_multiple: cost_multiple(log, socket.assigns.stats),
          index: index,
          show_prompt?: !is_nil(prompt) && prompt != last_prompt
        }

        {row, {prompt || last_prompt, log.prompt_tokens}}
      end)

    previous = socket.assigns[:cost_multiples] || %{}
    multiples = Map.new(rows, &{&1.log.id, &1.cost_multiple})

    socket
    |> assign(:cost_multiples, multiples)
    |> assign(:voice_only, voice_only)
    |> assign(:session_path, path)
    |> assign(:timeline_ids, ids)
    |> assign(:activity, activity_points(rows))
    |> stream_page(rows, keep)
    |> refresh_badges(Enum.take(rows, keep), previous)
  end

  defp cost_multiple(log, %{paid_count: count, median_cost: median})
       when count >= 5 and median > 0 do
    cost = decimal_float(log.estimated_cost_usd)
    if cost >= 3 * median, do: Float.round(cost / median, 1)
  end

  defp cost_multiple(_, _), do: nil

  # An append can shift the median. Update only affected rows in place.
  defp refresh_badges(socket, retained, previous) do
    Enum.reduce(retained, socket, fn row, acc ->
      if previous[row.log.id] == row.cost_multiple,
        do: acc,
        else: stream_insert(acc, :session_rows, row, update_only: true)
    end)
  end

  defp stream_page(%{assigns: %{oldest: true}} = socket, rows, keep) do
    stream(socket, :session_rows, Enum.drop(rows, keep), reset: keep == 0)
  end

  defp stream_page(socket, rows, 0) do
    stream(socket, :session_rows, Enum.reverse(rows), reset: true)
  end

  defp stream_page(socket, rows, keep) do
    # LiveView prepends each new row at zero, reversing the batch.
    stream(socket, :session_rows, Enum.drop(rows, keep), at: 0)
  end

  # Only compact chart data lives in assigns. The stream owns the request bodies.
  defp activity_points(rows) do
    Enum.map(rows, fn %{log: log, index: i} ->
      %{
        id: log.id,
        index: i,
        status: log.status,
        cost: log.estimated_cost_usd && decimal_float(log.estimated_cost_usd),
        context: log.prompt_tokens,
        latency: log.latency_ms,
        cache: log.cache_read_tokens,
        model: log.final_model,
        tools: log.tools_invoked || []
      }
    end)
  end

  defp activity(assigns) do
    changes =
      assigns.points
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [prev, point] ->
        if prev.model != point.model && is_binary(point.model), do: [point], else: []
      end)

    assigns = assign(assigns, :switches, changes)

    series =
      for {key, label} <- [
            cost: "Cost",
            context: "Input",
            latency: "Latency",
            cache: "Cache read"
          ],
          points =
            if(assigns.overview,
              do: Map.fetch!(assigns.overview, Atom.to_string(key)),
              else: Enum.map(assigns.points, &Map.put(&1, :value, Map.fetch!(&1, key)))
            ),
          values = Enum.map(points, & &1.value) |> Enum.reject(&is_nil/1),
          values != [] do
        {key, label, Enum.max(values), points}
      end

    assigns = assign(assigns, :series, series)

    ~H"""
    <details
      :if={@series != []}
      class="mb-5 rounded-xl bg-base-100 border border-base-300 p-4"
      id="session-activity"
    >
      <summary class="cursor-pointer text-sm font-semibold">
        Session activity
        <span class="font-normal text-base-content/60">
          · All {@count} exchanges, earliest to latest
        </span>
      </summary>
      <p :if={@overview} class="mt-2 text-xs text-base-content/65">
        Each column covers consecutive exchanges. Each bar opens the peak request for that metric.
      </p>
      <div
        :for={{key, label, peak, points} <- @series}
        class="mt-3 grid grid-cols-[6rem_1fr] items-center gap-3 text-xs"
      >
        <span>
          {label}<br /><span class="text-base-content/60">Max {point_value(key, peak)}</span>
        </span>
        <div class="flex h-12 items-end gap-px border-b border-base-300">
          <a
            :for={p <- points}
            href={peak_path(assigns, p)}
            title={"##{p.index} · #{point_value(key,p.value)} · #{p.status}"}
            class="flex h-full min-w-0 flex-1 items-end hover:bg-primary/10"
          >
            <span
              :if={is_number(p.value)}
              class={[
                "block w-full rounded-t-sm",
                case p.status do
                  "error" -> "bg-error"
                  "fallback" -> "bg-warning"
                  _ -> "bg-primary/60"
                end
              ]}
              style={"height: #{if peak > 0,do: max(4,round(p.value/peak*100)),else: 4}%"}
            >
            </span>
          </a>
        </div>
      </div>
      <p class="mt-3 text-xs text-base-content/60">
        <a :for={p <- @switches} class="mr-3 text-primary hover:underline" href={"#turn-#{p.id}"}>
          #{p.index} switched to {p.model}
        </a>
        Select a bar to open an exchange. Amber marks recovery and red marks failure. Gaps indicate missing data.
      </p>
    </details>
    """
  end

  defp peak_path(a, p) do
    page = 1 + div(if(a.oldest, do: p.index - 1, else: max(0, a.count - p.index)), @per_page)

    prefix =
      if page == a.page, do: "", else: session_path(a.router, a.session, page, a.view, a.oldest)

    prefix <> "#turn-#{p.id}"
  end

  defp point_value(_, nil), do: "Unavailable"
  defp point_value(:cost, n), do: format_usd(n)
  defp point_value(:latency, n), do: Charts.format_ms(n)
  defp point_value(_, n), do: "#{Charts.format_compact(n)} tokens"

  defp session_path(router, session_id, page, view, oldest) do
    params = if oldest, do: [order: "oldest"], else: []
    query = if page > 1, do: params ++ [page: page], else: params
    query = if view == "events", do: query ++ [view: "events"], else: query
    ~p"/routers/#{router.id}/sessions/#{session_id}?#{query}"
  end

  defp page_number(page) when is_binary(page) and byte_size(page) <= 9 do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp page_number(_), do: 1

  # The classifier names the turn; the view also needs the turn *before* it —
  # the last one that still read its prefix back — to have something to diff
  # against.
  defp cache_regression(logs) do
    case CacheRegression.classify(logs) do
      {:regressed, finding} ->
        Map.put(finding, :last_hit, previous_log(logs, finding.diverged_at))

      _ ->
        nil
    end
  end

  defp previous_log(logs, %{id: id}) do
    logs
    |> Enum.take_while(&(&1.id != id))
    |> List.last()
  end

  # What the two requests share is supposed to be byte-stable: the second is an
  # extension of the first, so everything up to the first's length should come
  # back unchanged. Rendering only that region is the diagnosis — anything
  # highlighted here is what moved the breakpoint.
  defp prefix_diff(nil, _diverged), do: nil

  defp prefix_diff(last_hit, diverged) do
    before = render_prefix(last_hit)
    unchanged_length = before |> String.split("\n") |> length()
    after_ = diverged |> render_prefix() |> take_lines(unchanged_length)

    case TextDiff.diff(before, after_, granularity: :line) do
      %{stats: %{ins: 0, del: 0}} -> nil
      diff -> diff
    end
  end

  defp take_lines(text, count) do
    text |> String.split("\n") |> Enum.take(count) |> Enum.join("\n")
  end

  # System prompt and messages in wire order — the prefix the cache is keyed
  # on. Tool definitions render ahead of both upstream, but they are not stored
  # per turn, so a change there shows up as an unexplained diff rather than a
  # wrong one.
  defp render_prefix(log) do
    {messages, params} = MessageNormalizer.parse_request_body(log.request_body)

    system =
      case params["system"] do
        text when is_binary(text) -> ["system: " <> text]
        _ -> []
      end

    (system ++ Enum.map(messages, &render_message/1)) |> Enum.join("\n")
  end

  defp render_message(%{role: role, content: content} = message) do
    tools =
      case message[:tool_calls] do
        calls when is_list(calls) and calls != [] -> " " <> Jason.encode!(calls)
        _ -> ""
      end

    "#{role}: #{content}#{tools}"
  end

  defp format_latency(nil), do: "Unavailable"
  defp format_latency(ms), do: Charts.format_ms(ms)

  defp status_badge_class("success"), do: "bg-success/20 text-success"
  defp status_badge_class("fallback"), do: "bg-warning/20 text-warning"
  defp status_badge_class("error"), do: "bg-error/20 text-error"
  defp status_badge_class("pending"), do: "bg-info/20 text-info"
  defp status_badge_class(_), do: "bg-base-300 text-base-content/60"

  defp answer_preview(assigns) do
    text = SessionInsights.response(assigns.log)
    assigns = assign(assigns, :text, text && String.slice(text, 0, 500))

    ~H"""
    <details :if={@text} class="px-4 pb-3 text-sm">
      <summary class="cursor-pointer text-xs text-primary">Response preview</summary>
      <p class="mt-2 whitespace-pre-wrap break-words">{@text}</p>
    </details>
    """
  end

  defp last_message_preview(log) do
    case SessionInsights.prompt(log) do
      nil -> nil
      text -> if String.length(text) > 120, do: String.slice(text, 0, 120) <> "…", else: text
    end
  end
end
