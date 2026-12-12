defmodule DodoRouterWeb.WorkspaceActivityLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.Traces.Conversations

  @impl true
  def mount(_, _, socket) do
    {:ok,
     stream_configure(socket, :entries,
       dom_id: fn row ->
         "entry-#{row.router_id}-#{Base.url_encode64(row.id, padding: false)}"
       end
     )}
  end

  @impl true
  def handle_params(%{"open" => id}, _, %{assigns: %{live_action: :conversations}} = socket)
      when is_binary(id) and byte_size(id) in 1..512 do
    {:noreply, push_navigate(socket, to: detail(:conversations, %{id: id}))}
  end

  def handle_params(%{"open" => id}, _, socket) when is_binary(id) and byte_size(id) in 1..512 do
    kind = socket.assigns.live_action

    case DodoRouter.WorkspaceActivity.lookup(socket.assigns.current_scope, kind, id) do
      [row] -> {:noreply, push_navigate(socket, to: detail(kind, row))}
      _ -> handle_params(%{"q" => id}, nil, socket)
    end
  end

  def handle_params(params, _, socket) do
    kind = socket.assigns.live_action

    title =
      %{sessions: "Sessions", recordings: "Recordings", conversations: "Conversations"}[kind]

    q =
      case params["q"] do
        s when is_binary(s) -> String.slice(s, 0, 150)
        _ -> ""
      end

    page =
      case params["page"] do
        p when is_binary(p) and byte_size(p) <= 6 ->
          case Integer.parse(p) do
            {n, ""} when n > 0 -> n
            _ -> 1
          end

        _ ->
          1
      end

    scope = socket.assigns.current_scope

    view = if params["filter"] in Conversations.filters(), do: params["filter"], else: "all"
    previews = params["previews"] != "off"

    rows =
      if kind == :conversations do
        ids = Enum.map(DodoRouter.Routers.list_routers(scope.user), & &1.id)
        page_rows = Conversations.list(scope, ids, q, 31, (page - 1) * 30, view)
        visible = page_rows |> Enum.take(30) |> Enum.map(& &1.session_id)

        previews_by_id =
          if previews and visible != [],
            do: DodoRouter.Logs.SessionInsights.conversation_previews(scope, visible),
            else: %{}

        activity = if visible != [], do: Conversations.activity(scope, visible), else: %{}

        Enum.map(page_rows, fn row ->
          Map.merge(row, %{
            id: row.session_id,
            router_id: "all",
            preview: previews_by_id[row.session_id],
            bars: Map.get(activity, row.session_id, []),
            span: DateTime.diff(row.last_activity, row.started_at, :millisecond)
          })
        end)
      else
        DodoRouter.WorkspaceActivity.search(scope, kind, q, page)
      end

    {:noreply,
     socket
     |> assign(
       page_title: title,
       view: view,
       previews: previews,
       shown: min(length(rows), 30),
       page: page,
       q: q,
       form: to_form(%{"q" => q}, as: :search),
       more: length(rows) > 30
     )
     |> stream(:entries, Enum.take(rows, 30), reset: true)}
  end

  @impl true
  def handle_event("search", %{"search" => %{"q" => q}}, socket) do
    {:noreply, push_patch(socket, to: activity_path(socket.assigns, q, 1), replace: true)}
  end

  defp activity_path(%{live_action: :conversations, view: view, previews: previews}, q, page),
    do: directory(q, page, view, previews)

  defp activity_path(%{live_action: kind}, q, page), do: activity_path(kind, q, page)
  defp activity_path(:sessions, q, page), do: ~p"/sessions?#{[q: q, page: page]}"
  defp activity_path(:recordings, q, page), do: ~p"/recordings?#{[q: q, page: page]}"
  defp detail(:conversations, row), do: ~p"/sessions/#{row.id}/timeline"
  defp detail(:sessions, row), do: ~p"/routers/#{row.router_id}/sessions/#{row.id}"
  defp detail(:recordings, row), do: ~p"/routers/#{row.router_id}/recordings/#{row.id}"

  defp query(q, page, view, previews) do
    [q: q, page: page, filter: view, previews: if(previews, do: "on", else: "off")]
    |> Enum.reject(&(&1 in [{:q, ""}, {:page, 1}, {:filter, "all"}, {:previews, "on"}]))
  end

  defp directory(q, page, view, previews) do
    options = query(q, page, view, previews)
    ~p"/conversations?#{options}"
  end

  defp span(ms) when ms >= 3_600_000,
    do: "#{div(ms, 3_600_000)}h #{div(rem(ms, 3_600_000), 60000)}m"

  defp span(ms) when ms >= 60000, do: "#{div(ms, 60000)}m #{div(rem(ms, 60000), 1000)}s"
  defp span(ms) when ms >= 1000, do: "#{Float.round(ms / 1000, 1)}s"
  defp span(ms), do: "#{ms} ms"

  defp conversation(assigns) do
    row = assigns.row

    title =
      row.name || row.preview ||
        cond do
          row.voice_requests > 0 -> "Voice conversation"
          row.requests == 0 -> "Application activity"
          true -> "Conversation"
        end

    params = query(assigns.q, assigns.page, assigns.view, assigns.previews)

    params =
      if assigns.view == "interruptions",
        do: [focus: "interruptions"] ++ Keyword.delete(params, :filter),
        else: params

    assigns = assign(assigns, title: title, path: ~p"/sessions/#{row.id}/timeline?#{params}")

    ~H"""
    <.link id={@id} data-entry-id={@row.id} navigate={@path} class="cv-line cv-row">
      <span class="cv-subject">
        <span class={[
          "cv-symbol",
          (@row.voice_requests > 0 or @row.playback_starts > 0) && "cv-sound"
        ]}>
          <.icon
            name={
              cond do
                @row.voice_requests > 0 or @row.playback_starts > 0 -> "hero-microphone"
                @row.requests == 0 -> "hero-bolt"
                true -> "hero-chat-bubble-left-right"
              end
            }
            class="size-4"
          />
        </span>
        <span class="min-w-0">
          <span class="block truncate font-semibold" title={@title}>{@title}</span>
          <span
            :if={@row.name && @row.preview && @row.name != @row.preview}
            class="cv-muted block truncate"
          >
            {@row.preview}
          </span>
          <span class="cv-muted block truncate" title={Enum.join(@row.routers," · ")<>" · "<>@row.id}>
            {Enum.join(@row.routers, " · ")} · <span class="font-mono">{@row.id}</span>
          </span>
        </span>
      </span>
      <span
        class="cv-trend"
        title="Request completions and application events over time. Taller bars mean more activity in this conversation. Red marks failed requests."
      >
        <svg viewBox="0 0 120 22" width="120" height="22" aria-hidden="true">
          <rect
            :for={{{h, failed}, i} <- Enum.with_index(@row.bars)}
            x={i * 5}
            y={(22 - h) / 2}
            width="3.5"
            height={h}
            rx="1.75"
            class={
              cond do
                failed -> "fill-error"
                h == 2 -> "fill-base-content/15"
                true -> "fill-primary/65"
              end
            }
          />
        </svg>
        <span class="cv-muted">
          {pluralize(@row.requests, "request")} · {pluralize(@row.application_events, "event")}
        </span>
      </span>
      <span class="cv-signals">
        <span :if={@row.errors > 0} class="text-error">
          <.icon name="hero-exclamation-circle" class="size-3.5" /> {@row.errors} failed
        </span>
        <span :if={@row.interruptions > 0} class="text-warning">
          <.icon name="hero-pause-circle" class="size-3.5" /> {pluralize(
            @row.interruptions,
            "interruption"
          )}
        </span>
        <span :if={@row.playback_starts > 0} class="text-success">
          <.icon name="hero-play-circle" class="size-3.5" /> {pluralize(
            @row.playback_starts,
            "playback start"
          )}
        </span>
        <span :if={@row.errors + @row.interruptions + @row.playback_starts == 0} class="cv-muted">
          {if @row.voice_requests > 0, do: "Playback unknown", else: "—"}
        </span>
      </span>
      <span class="cv-cost">
        {if @row.cost_usd, do: format_usd(@row.cost_usd), else: "—"}
        <span :if={@row.unpriced_requests > 0} class="cv-muted block">
          {@row.unpriced_requests} unpriced
        </span>
      </span>
      <span class="cv-time">
        <.local_time id={"time-"<>@id} datetime={@row.last_activity} format="datetime" />
        <span :if={@row.span > 0} class="cv-muted block">{span(@row.span)} span</span>
      </span>
      <.icon name="hero-chevron-right" class="cv-chevron size-4" />
    </.link>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="cv-directory">
        <header class="cv-top">
          <div>
            <h1>{@page_title}</h1>
            <p class="mt-1 text-sm text-base-content/65">
              {case @live_action do
                :conversations -> "Follow each conversation across your routers."
                :sessions -> "Inspect each router’s part of a conversation."
                :recordings -> "Open a capture to inspect requests or compare models."
              end}
            </p>
          </div>
          <div :if={@live_action == :conversations} class="flex items-center gap-2">
            <DodoRouterWeb.ReplayLab.lab />
            <.link navigate={~p"/experiments"} class="btn btn-sm btn-primary">
              <.icon name="hero-arrows-right-left" class="size-4" /> Experiments
            </.link>
          </div>
        </header>
        <div class="cv-tools">
          <nav :if={@live_action != :recordings} class="cv-segment" aria-label="Group sessions">
            <.link
              navigate={~p"/conversations"}
              id="all-conversations"
              aria-current={@live_action == :conversations && "page"}
            >
              Across routers
            </.link>
            <.link navigate={~p"/sessions"} aria-current={@live_action == :sessions && "page"}>
              By router
            </.link>
          </nav>
          <.form for={@form} id="activity-search" phx-change="search" phx-submit="search">
            <.icon name="hero-magnifying-glass" class="size-4" />
            <.input
              type="search"
              field={@form[:q]}
              phx-debounce="250"
              placeholder="Search name, ID or router"
              aria-label="Search name, ID or router"
              maxlength="150"
              class="cv-input"
            />
          </.form>
          <.link
            :if={@live_action == :conversations}
            patch={directory(@q, @page, @view, !@previews)}
            id="toggle-excerpts"
            class="btn btn-ghost btn-sm text-base-content/70"
          >
            <.icon name={if @previews, do: "hero-eye-slash", else: "hero-eye"} class="size-4" />
            {if @previews, do: "Hide previews", else: "Show previews"}
          </.link>
          <details id="investigation-help" class="relative">
            <summary
              class="btn btn-sm btn-ghost list-none"
              aria-label="Keyboard shortcuts"
              title="Keyboard shortcuts"
            >
              <.icon name="hero-command-line" class="size-5" />
            </summary>
            <div class="absolute z-20 top-full right-0 w-56 p-4 text-sm bg-base-100 border border-base-300 rounded-lg shadow-lg">
              <p
                :for={
                  {key, action} <- [
                    {"J / K", "Select row"},
                    {"Enter", "Open"},
                    {"C", "Copy ID"},
                    {"F", "Search"},
                    {"?", "Shortcuts"}
                  ]
                }
                class="flex justify-between py-1"
              >
                {action}<kbd class="kbd kbd-sm">{key}</kbd>
              </p>
            </div>
          </details>
        </div>
        <span id="request-copy-result" role="status" class="text-xs text-primary"></span>
        <section class="cv-surface">
          <nav :if={@live_action == :conversations} class="cv-views" aria-label="Filter conversations">
            <.link
              :for={
                {key, label} <- [
                  {"all", "All"},
                  {"interruptions", "Interruptions"},
                  {"errors", "Failed requests"},
                  {"playback", "Playback"},
                  {"multiple_routers", "Multiple routers"}
                ]
              }
              id={"view-"<>key}
              aria-current={@view == key && "true"}
              patch={directory(@q, 1, key, @previews)}
            >
              {label}
            </.link>
          </nav>
          <div :if={@live_action == :conversations && @shown > 0} class="cv-line cv-head">
            <span>Conversation</span><span class="cv-trend">Activity</span><span>Signals</span><span class="cv-cost">Known cost</span><span class="cv-time">Last active ↓</span>
          </div>
          <div id="workspace-entries" phx-update="stream" class="divide-y divide-base-300">
            <div id="no-entries" class="hidden only:block px-6 py-12 text-center">
              <%= cond do %>
                <% @q != "" or @view != "all" or @page>1 -> %>
                  <p class="font-medium">No matches on this page</p>
                  <.link
                    patch={activity_path(%{assigns | view: "all"}, "", 1)}
                    class="btn btn-sm btn-ghost text-primary mt-2"
                  >
                    Clear filters
                  </.link>
                <% @live_action==:conversations -> %>
                  <.icon name="hero-chat-bubble-left-right" class="size-8 mb-2 text-primary" />
                  <p class="font-semibold">See a conversation from start to finish</p>
                  <p class="my-2 text-sm text-base-content/65">
                    Send the same <code>X-Session-Id</code> on related requests, even across routers.
                  </p>
                  <.link
                    href="https://www.dodorouter.com/docs/api/events/"
                    class="text-sm text-primary"
                  >
                    Connect application events →
                  </.link>
                <% true -> %>
                  No entries on this page.
                  <.link navigate={~p"/routers"} class="text-primary">Open routers</.link>
              <% end %>
            </div>
            <%= for {id,row} <- @streams.entries do %>
              <%= if @live_action == :conversations do %>
                <.conversation
                  id={id}
                  row={row}
                  view={@view}
                  q={@q}
                  page={@page}
                  previews={@previews}
                />
              <% else %>
                <.link
                  id={id}
                  data-entry-id={row.id}
                  navigate={detail(@live_action, row)}
                  class="flex items-center gap-5 px-5 py-4 hover:bg-base-200 transition-colors"
                >
                  <span class="min-w-0 flex-1">
                    <span class="block truncate font-semibold">{row.name || row.id}</span><span class="block truncate text-sm text-base-content/60">{row.router} · {row.id}</span>
                  </span>
                  <span class="text-sm">
                    {if @live_action != :recordings,
                      do: pluralize(row.count, "request"),
                      else: row.status}
                  </span>
                  <.local_time
                    id={"time-"<>id}
                    datetime={row.at}
                    format="datetime"
                    class="text-sm tabular-nums"
                  />
                  <.icon name="hero-chevron-right" class="size-4" />
                </.link>
              <% end %>
            <% end %>
          </div>
        </section>
      </div>
      <div class="mt-4 flex gap-3">
        <.link :if={@page > 1} patch={activity_path(assigns, @q, @page - 1)} class="btn btn-sm">
          Newer
        </.link>
        <.link :if={@more} patch={activity_path(assigns, @q, @page + 1)} class="btn btn-sm">
          Older
        </.link>
      </div>
    </Layouts.app>
    """
  end
end
