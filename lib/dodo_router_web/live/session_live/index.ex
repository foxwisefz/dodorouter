defmodule DodoRouterWeb.SessionLive.Index do
  use DodoRouterWeb, :live_view

  alias DodoRouter.Logs
  alias DodoRouter.Activity
  alias DodoRouter.Routers

  @impl true
  def mount(%{"router_id" => router_id} = params, _socket_session, socket) do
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
      |> assign(:page_title, "Sessions — #{router.slug}")
      |> apply_action(params)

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
      {:noreply, update(socket, :pending, &Map.put(&1, log.request_id, log.session_id))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:log_pending_removed, %{request_id: id}}, socket),
    do: {:noreply, update(socket, :pending, &Map.delete(&1, id))}

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    counts = Enum.frequencies(Map.values(assigns.pending))

    extra =
      if assigns.page == 1,
        do: Map.keys(Map.drop(counts, Enum.map(assigns.sessions, & &1.session_id))),
        else: []

    assigns = assign(assigns, active_counts: counts, active_sessions: Enum.sort(extra))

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
              <h1 class="text-2xl font-bold">Sessions</h1>
              <p class="text-sm text-base-content/50">{@router.name}</p>
            </div>
          </div>
          <span class="text-sm text-base-content/60">
            <%= if @session_count > length(@sessions) do %>
              showing {length(@sessions)} of {pluralize(@session_count, "session")}
            <% else %>
              {pluralize(@session_count, "session")}
            <% end %>
            <span :if={map_size(@pending) > 0}> recorded</span>
          </span>
        </div>

        <div class="space-y-3">
          <.link
            :for={id <- @active_sessions}
            navigate={~p"/routers/#{@router.id}/sessions/#{id}"}
            class="flex items-center justify-between gap-4 rounded-xl border border-base-300 bg-base-100 p-4"
          >
            <span class="font-mono text-sm break-all">{id}</span>
            <span class="badge badge-info badge-soft">In flight · {@active_counts[id]}</span>
          </.link>
          <%= for session <- @sessions do %>
            <a
              href={~p"/routers/#{@router.id}/sessions/#{session.session_id}"}
              class="block bg-base-100 border border-base-300 rounded-xl p-4 hover:border-primary transition-colors"
            >
              <div class="flex items-center justify-between">
                <div>
                  <div class="font-mono text-sm text-primary">
                    {session.session_id}
                  </div>
                  <%= if session.session_name do %>
                    <div class="text-sm text-base-content/70 mt-1">
                      {session.session_name}
                    </div>
                  <% end %>
                  <div
                    :if={regressed?(@cache_verdicts, session)}
                    class="flex items-center gap-1.5 mt-1.5 text-xs font-medium text-warning"
                    title="The cached prefix stopped hitting partway through this session — open it to see where."
                  >
                    <.icon name="hero-exclamation-triangle" class="size-3.5" /> Cache stopped hitting
                  </div>
                </div>
                <div class="text-right text-sm text-base-content/60">
                  <span :if={@active_counts[session.session_id]} class="badge badge-info badge-soft">
                    In flight · {@active_counts[session.session_id]}
                  </span>
                  <div>{pluralize(session.request_count, "request")}</div>
                  <.session_cost session={session} />
                  <div>
                    <.local_time
                      id={"activity-#{Base.url_encode64(session.session_id,padding: false)}"}
                      datetime={session.last_activity}
                      format="datetime"
                    />
                  </div>
                </div>
              </div>
            </a>
          <% end %>

          <%= if Enum.empty?(@sessions) && @active_sessions == [] do %>
            <div class="text-center py-12 text-base-content/50">
              No sessions yet. Send requests with an
              <code class="bg-base-200 px-1 rounded">X-Session-Id</code>
              header to create one.
            </div>
          <% end %>
        </div>

        <%= if @page > 1 or length(@sessions) == @per_page do %>
          <div class="flex justify-center mt-6 gap-2">
            <%= if @page > 1 do %>
              <a
                id="sessions-prev-page"
                href={~p"/routers/#{@router.id}/sessions?page=#{@page - 1}"}
                class="btn btn-sm btn-ghost"
              >
                ← Prev
              </a>
            <% end %>
            <span class="btn btn-sm btn-disabled">Page {@page}</span>
            <%= if length(@sessions) == @per_page do %>
              <a
                id="sessions-next-page"
                href={~p"/routers/#{@router.id}/sessions?page=#{@page + 1}"}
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
        actual: if(actual > 0, do: format_usd(actual)),
        would_be: if(list > actual, do: format_usd(list))
      )

    ~H"""
    <div :if={@actual || @would_be} class="font-mono text-base-content/80">
      {@actual}
      <span
        :if={@would_be}
        class="text-base-content/40"
        title="Traffic served through subscription/coding-plan keys has no marginal per-token cost. This is what the same tokens would cost at pay-as-you-go API list prices."
      >
        {if @actual, do: "· "}~{@would_be} at API rates
      </span>
    </div>
    """
  end

  defp decimal_float(nil), do: 0.0
  defp decimal_float(%Decimal{} = d), do: Decimal.to_float(d)
  defp decimal_float(n) when is_number(n), do: n / 1

  defp voice_session?(%{call_type: "realtime", final_provider: "google", session_id: id}),
    do: is_binary(id) && id != ""

  defp voice_session?(_), do: false

  defp apply_action(socket, params) do
    page = String.to_integer(params["page"] || "1")
    per_page = 20

    socket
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

    socket
    |> assign(:sessions, sessions)
    |> assign(:session_count, Logs.count_sessions(router))
    |> assign_cache_verdicts(sessions)
  end

  defp assign_cache_verdicts(socket, sessions) do
    verdicts =
      Logs.cache_verdicts(socket.assigns.router, Enum.map(sessions, & &1.session_id))

    assign(socket, :cache_verdicts, verdicts)
  end

  defp regressed?(verdicts, session) do
    match?({:regressed, _}, Map.get(verdicts, session.session_id))
  end
end
