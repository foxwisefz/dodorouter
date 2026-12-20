defmodule DodoRouterWeb.SessionLive.Index do
  use DodoRouterWeb, :live_view

  alias DodoRouter.Logs
  alias DodoRouter.Activity
  alias DodoRouter.Routers

  @impl true
  def mount(%{"router_id" => router_id}, _socket_session, socket) do
    router = Routers.get_router!(socket.assigns.current_user, router_id)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(DodoRouter.PubSub, "router:#{router.id}:logs")
    end

    socket =
      socket
      |> assign(:router, router)
      |> assign(
        :pending,
        Activity.list_pending([router.id])
        |> Enum.filter(&voice_session?/1)
        |> Map.new(&{&1.request_id, &1.session_id})
      )
      |> assign(:page_title, "Route conversations — #{router.slug}")
      |> stream_configure(:sessions,
        dom_id: fn row -> "conversation-" <> Base.url_encode64(row.session_id, padding: false) end
      )

    {:ok, socket}
  end

  def mount(_params, _socket_session, socket) do
    {:ok, redirect(socket, to: ~p"/routers")}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, params)}
  end

  @impl true
  def handle_info({:log_created, log}, socket) do
    # Refresh the current page when new logs come in, keeping the reader on
    # whatever page they're on rather than snapping them back to page 1.
    {:noreply,
     socket |> update(:pending, &Map.delete(&1, Map.get(log, :request_id))) |> refetch_sessions()}
  end

  def handle_info({:log_pending, log}, socket) do
    if log.router_id == socket.assigns.router.id && voice_session?(log) do
      socket = update(socket, :pending, &Map.put(&1, log.request_id, log.session_id))
      {:noreply, refresh_pending(socket, log.session_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:log_pending_removed, %{request_id: id}}, socket) do
    {session_id, pending} = Map.pop(socket.assigns.pending, id)
    {:noreply, refresh_pending(assign(socket, :pending, pending), session_id)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Stream rows do not re-render when only the pending count changes.
  defp refresh_pending(socket, id) do
    if id in socket.assigns.session_ids, do: refetch_sessions(socket), else: socket
  end

  @impl true
  def render(assigns) do
    counts = Enum.frequencies(Map.values(assigns.pending))

    extra =
      if assigns.page == 1,
        do: Map.keys(Map.drop(counts, assigns.session_ids)),
        else: []

    assigns =
      assign(assigns,
        grid:
          "grid-cols-[1fr_auto_1fr] @3xl:grid-cols-[minmax(0,1fr)_7rem_8rem_9rem] gap-x-4 gap-y-2 items-center px-5",
        active_counts: counts,
        active_sessions: Enum.sort(extra)
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div>
        <div class="flex items-center justify-between mb-6">
          <div class="flex items-center gap-2">
            <.link
              navigate={~p"/routers/#{@router.id}"}
              class="btn btn-ghost btn-sm btn-circle"
              title={"Back to #{@router.name}"}
            >
              ←
            </.link>
            <div>
              <h1 class="text-2xl font-bold">Route conversations</h1>
              <p class="text-sm text-base-content/50">{@router.name}</p>
            </div>
          </div>
          <div class="flex flex-wrap items-center justify-end gap-3">
            <.link
              id="session-previews"
              patch={session_page(@router, @page, !@previews?)}
              class="btn btn-sm btn-ghost text-base-content/70"
            >
              <.icon name={if @previews?, do: "hero-eye-slash", else: "hero-eye"} class="size-4" />
              {if @previews?, do: "Hide previews", else: "Show previews"}
            </.link>
            <span class="text-sm text-base-content/60">
              <%= if @session_count > length(@session_ids) do %>
                showing {length(@session_ids)} of {pluralize(@session_count, "session")}
              <% else %>
                {pluralize(@session_count, "session")}
              <% end %>
              <span :if={map_size(@pending) > 0}> recorded</span>
            </span>
          </div>
        </div>

        <div
          id="router-conversations"
          class="@container overflow-hidden rounded-2xl border border-base-300 bg-base-100"
        >
          <div
            :if={@session_ids != []}
            class={[
              @grid,
              "hidden @3xl:grid bg-base-200/50 text-xs font-medium text-base-content/60 py-3"
            ]}
          >
            <span>Conversation</span>
            <span>Activity</span>
            <span class="text-right">Cost</span>
            <span class="text-right">Last active ↓</span>
          </div>
          <.link
            :for={id <- @active_sessions}
            navigate={~p"/routers/#{@router.id}/sessions/#{id}"}
            class="flex items-center justify-between gap-4 border-t border-base-300 p-4 hover:bg-primary/5"
          >
            <.session_id id={id} />
            <span class="badge badge-info badge-soft">In flight · {@active_counts[id]}</span>
          </.link>
          <div id="session-rows" phx-update="stream">
            <.link
              :for={{id, session} <- @streams.sessions}
              id={id}
              navigate={~p"/routers/#{@router.id}/sessions/#{session.session_id}"}
              class={[
                @grid,
                "group grid border-t border-base-300/70 py-3.5 transition-colors hover:bg-primary/5"
              ]}
            >
              <div class="col-span-full flex min-w-0 items-center gap-3 @3xl:col-span-1">
                <span class={[
                  "grid size-9 shrink-0 place-items-center rounded-xl",
                  if(session.voice?,
                    do: "bg-primary/10 text-primary",
                    else: "bg-base-200 text-base-content/60"
                  )
                ]}>
                  <.icon
                    name={
                      if session.voice?, do: "hero-microphone", else: "hero-chat-bubble-left-right"
                    }
                    class="size-5"
                  />
                </span>
                <div class="min-w-0 flex-1">
                  <div class="flex items-center gap-2">
                    <div
                      data-session-title
                      class="truncate text-sm font-semibold group-hover:text-primary"
                      title={session.title}
                    >
                      {session.title}
                    </div>
                    <div class="flex max-w-[50%] shrink-0 flex-wrap items-center gap-2 text-xs font-medium empty:hidden">
                      <span :if={@active_counts[session.session_id]} class="text-info">
                        In flight · {@active_counts[session.session_id]}
                      </span>
                      <span
                        :if={session.audio?}
                        class="flex items-center gap-1 rounded-md bg-primary/10 px-1.5 py-0.5 text-primary"
                      >
                        <.icon name="hero-speaker-wave" class="size-3.5" /> Audio
                      </span>
                      <span
                        :if={session.errors > 0}
                        class="rounded-md bg-error/10 px-1.5 py-0.5 text-error"
                      >
                        {pluralize(session.errors, "error")}
                      </span>
                      <span :if={session.regressed?} class="text-warning">Cache stopped hitting</span>
                    </div>
                  </div>
                  <div class="mt-1 flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60">
                    <.session_id id={session.session_id} />
                    <span
                      :if={session.caller}
                      data-user-id
                      class="inline-flex items-baseline gap-1"
                      title={session.caller}
                    >
                      User <code class="text-base-content/80">{compact_id(session.caller)}</code>
                    </span>
                    <span :if={session.model} class="min-w-0 truncate" title={session.model}>
                      {session.model}
                    </span>
                  </div>
                </div>
              </div>
              <div class="text-sm tabular-nums">
                {pluralize(session.request_count, "request")}
                <div class="mt-1 text-xs text-base-content/60">
                  {format_compact(session.total_tokens)} tokens
                </div>
              </div>
              <div class="text-right text-sm tabular-nums">
                <.session_cost session={session} />
              </div>
              <div class="text-right text-sm tabular-nums">
                <.local_time
                  id={"activity-" <> id}
                  datetime={session.last_activity}
                  format="datetime"
                />
                <div
                  :if={session.request_count > 1}
                  class="mt-1 text-xs text-base-content/60"
                  title="Time between the first and last logged requests"
                >
                  {elapsed(session.span)} span
                </div>
              </div>
            </.link>
          </div>
          <%= if @session_ids == [] && @active_sessions == [] do %>
            <div class="text-center py-12 text-base-content/50">
              No sessions yet. Send requests with an
              <code class="bg-base-200 px-1 rounded">X-Session-Id</code>
              header to create one.
            </div>
          <% end %>
        </div>

        <%= if @page > 1 or @page * @per_page < @session_count do %>
          <div class="flex justify-center mt-6 gap-2">
            <%= if @page > 1 do %>
              <a
                id="sessions-prev-page"
                href={session_page(@router, @page - 1, @previews?)}
                class="btn btn-sm btn-ghost"
              >
                ← Prev
              </a>
            <% end %>
            <span class="btn btn-sm btn-disabled">Page {@page}</span>
            <%= if @page * @per_page < @session_count do %>
              <a
                id="sessions-next-page"
                href={session_page(@router, @page + 1, @previews?)}
                class="btn btn-sm btn-ghost"
              >
                Next →
              </a>
            <% end %>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  # Actual spend, plus the pay-as-you-go figure whenever it is higher — that
  # gap is the part of the session served by plan/subscription keys, which
  # bill nothing marginal and would otherwise just show "$0".
  attr :session, :map, required: true

  defp session_cost(assigns) do
    actual = decimal_float(assigns.session.total_cost_usd)
    list = decimal_float(assigns.session.total_list_cost_usd)

    assigns =
      assign(assigns,
        actual: if(assigns.session.total_cost_usd, do: format_usd(actual)),
        would_be: if(list > actual, do: format_usd(list))
      )

    ~H"""
    <div class="text-base-content/80">
      {@actual || "—"}
      <span
        :if={@would_be}
        class="block text-xs text-base-content/60"
        title="Traffic served through subscription/coding-plan keys has no marginal per-token cost. This is what the same tokens would cost at pay-as-you-go API list prices."
      >
        ~{@would_be} at API rates
      </span>
    </div>
    """
  end

  defp decimal_float(nil), do: 0.0
  defp decimal_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_float(n) when is_number(n), do: n / 1

  defp voice_session?(%{call_type: "realtime", final_provider: provider, session_id: id})
       when provider in ["google", "openai"],
       do: is_binary(id) && id != ""

  defp voice_session?(_), do: false

  defp apply_action(socket, params) do
    page = String.to_integer(params["page"] || "1")
    per_page = 20

    socket
    |> assign(:previews?, params["previews"] != "off")
    |> assign(:page, page)
    |> assign(:per_page, per_page)
    |> refetch_sessions()
  end

  # Refetches the current page of sessions using the page/per_page already on
  # the socket, so a mid-session refresh (e.g. from :log_created) doesn't
  # bounce the reader back to page 1 or hand them every session in the router.
  defp refetch_sessions(socket) do
    %{page: page, per_page: per_page, router: router} = socket.assigns

    sessions =
      Logs.list_sessions(router,
        limit: per_page,
        offset: (page - 1) * per_page
      )

    ids = Enum.map(sessions, & &1.session_id)

    details =
      Logs.SessionInsights.overviews(
        socket.assigns.current_scope,
        router,
        ids,
        socket.assigns.previews?
      )

    socket
    |> assign(:session_ids, ids)
    |> assign(:session_count, Logs.count_sessions(router))
    |> stream(:sessions, Enum.map(sessions, &row(&1, details[&1.session_id])), reset: true)
  end

  defp row(session, detail) do
    detail =
      detail ||
        %{
          caller: nil,
          model: nil,
          type: nil,
          preview: nil,
          span: 0,
          errors: 0,
          audio?: false,
          regressed?: false
        }

    voice? = detail.type == "realtime"
    fallback = if voice?, do: "Voice conversation", else: call_type_name(detail.type)

    title = session.session_name || detail.preview || fallback

    session |> Map.merge(detail) |> Map.merge(%{title: title, voice?: voice?})
  end

  attr :id, :string, required: true

  defp session_id(assigns) do
    ~H"""
    <span
      data-session-id
      title={@id}
      class="inline-flex shrink-0 items-baseline gap-1 text-xs text-base-content/60"
    >
      Session <code class="font-medium text-base-content/80">{compact_id(@id)}</code>
    </span>
    """
  end

  defp compact_id(id) do
    if String.length(id) <= 16,
      do: id,
      else: String.slice(id, 0, 6) <> "…" <> String.slice(id, -6, 6)
  end

  defp elapsed(seconds) when seconds >= 3600,
    do: "#{div(seconds, 3600)}h #{div(rem(seconds, 3600), 60)}m"

  defp elapsed(seconds) when seconds >= 60, do: "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
  defp elapsed(0), do: "<1s"
  defp elapsed(seconds), do: "#{seconds}s"

  defp session_page(router, page, true), do: ~p"/routers/#{router.id}/sessions?page=#{page}"

  defp session_page(router, page, false),
    do: ~p"/routers/#{router.id}/sessions?page=#{page}&previews=off"
end
