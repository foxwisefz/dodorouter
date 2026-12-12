defmodule DodoRouterWeb.ConversationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Providers, Routers}
  alias DodoRouter.Traces.{Fork, Timeline}

  @impl true
  def mount(%{"session_id" => id}, _, socket) do
    scope = socket.assigns.current_scope
    routers = Routers.list_routers(scope.user)

    case Timeline.fetch(scope, id) do
      {:error, message} ->
        {:ok, socket |> put_flash(:error, message) |> redirect(to: ~p"/conversations")}

      {:ok, trace} ->
        if connected?(socket) do
          for r <- routers, suffix <- ["logs", "traces"] do
            Phoenix.PubSub.subscribe(DodoRouter.PubSub, "router:#{r.id}:#{suffix}")
          end
        end

        keys =
          Providers.list_model_keys(scope.user)
          |> Enum.map(&{"#{&1.label} · #{&1.provider_slug}", &1.id})

        socket =
          assign(socket,
            page_title: "Conversation timeline",
            session_id: id,
            router_ids: Enum.map(routers, & &1.id),
            keys: keys,
            changed: false,
            running: false,
            result: nil,
            form: to_form(%{"log_ids" => []}, as: :fork)
          )

        {:ok, present(socket, trace)}
    end
  end

  defp present(socket, t) do
    choices =
      for e <- t.events,
          e.name == "request",
          not Map.has_key?(e, :event_id),
          e.attributes["call_type"] not in ["realtime", "speech"] do
        {"+#{e.offset_ms} ms · #{e.router} · #{e.label}", e.log_id}
      end

    assign(socket, trace: t, choices: choices, changed: false)
  end

  @impl true
  def handle_info({:trace_events, id}, socket), do: changed(socket, id)
  def handle_info({:log_created, %{session_id: id}}, socket), do: changed(socket, id)
  def handle_info(_, socket), do: {:noreply, socket}

  defp changed(socket, id) do
    if id == socket.assigns.session_id,
      do: {:noreply, assign(socket, changed: true)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_event("refresh", _, socket) do
    case Timeline.fetch(socket.assigns.current_scope, socket.assigns.session_id) do
      {:ok, t} -> {:noreply, present(socket, t)}
      _ -> {:noreply, redirect(socket, to: ~p"/conversations")}
    end
  end

  def handle_event("fork", %{"fork" => params}, %{assigns: %{running: false}} = socket)
      when is_map(params) do
    %{current_scope: scope, session_id: id, router_ids: ids} = socket.assigns

    target = %{
      provider_key_id: params["key"],
      model: params["model"],
      system_prompt: if(params["prompt"] != "", do: params["prompt"])
    }

    {:noreply,
     socket
     |> assign(running: true, result: nil, form: to_form(params, as: :fork))
     |> start_async(:fork, fn -> Fork.run(scope, id, params["log_ids"] || [], target, ids) end)}
  end

  def handle_event("fork", _, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:fork, {:ok, {:ok, result}}, socket),
    do: {:noreply, assign(socket, running: false, result: result)}

  def handle_async(:fork, {:ok, {:error, message}}, socket),
    do: {:noreply, socket |> assign(running: false) |> put_flash(:error, message)}

  def handle_async(:fork, {:exit, _}, socket),
    do:
      {:noreply,
       socket
       |> assign(running: false)
       |> put_flash(
         :error,
         "Fork stopped. Check Logs for any completed requests before retrying."
       )}

  defp seconds(nil), do: "Unknown"
  defp seconds(ms), do: "#{Float.round(ms / 1000, 2)}s"
  defp price(nil), do: "—"
  defp price(cost), do: format_usd(cost)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="min-w-0 space-y-5">
        <.link
          navigate={~p"/conversations"}
          class="inline-flex items-center gap-2 text-sm text-base-content/60 hover:text-primary"
        >
          <.icon name="hero-arrow-left" class="size-4" /> Conversations
        </.link>
        <header class="flex flex-wrap items-center justify-between gap-4">
          <div class="min-w-0">
            <h1 class="break-words text-2xl font-semibold tracking-tight">
              {@trace.name || @session_id}
            </h1>
            <p class="mt-1 text-sm text-base-content/60">
              <.local_time id="trace-start" datetime={@trace.started_at} format="datetime" />
              · {Enum.join(@trace.routers, " · ")}
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <button :if={@changed} class="btn btn-sm btn-info" id="refresh-trace" phx-click="refresh">
              New activity · Refresh
            </button>
            <.link
              href={~p"/sessions/#{@session_id}/trace"}
              id="export-trace"
              class="btn btn-sm btn-outline"
              download="conversation.json"
            >
              <.icon name="hero-arrow-down-tray" class="size-4" /> Export trace
            </.link>
            <button
              :if={@choices != []}
              id="show-fork"
              type="button"
              phx-click={JS.toggle(to: "#fork-panel")}
              class="btn btn-sm btn-primary"
            >
              <.icon name="hero-arrows-right-left" class="size-4" /> Fork conversation
            </button>
          </div>
        </header>
        <div class="grid grid-cols-2 gap-4 rounded-xl border border-base-300 bg-base-100 px-5 py-4 lg:grid-cols-4">
          <div :for={
            {label, value} <- [
              {"Requests", @trace.summary.requests},
              {"First device playback", seconds(@trace.summary.first_playback_ms)},
              {"Interruptions & cancellations", @trace.summary.interruptions},
              {"Known cost", price(@trace.summary.cost_usd)}
            ]
          }>
            <p class="text-xs font-medium text-base-content/60">{label}</p>
            <p class="mt-1 text-xl font-semibold tabular-nums">{value}</p>
            <p
              :if={label == "Known cost" && @trace.summary.unpriced_requests > 0}
              class="text-xs text-base-content/60"
            >
              {@trace.summary.unpriced_requests} unpriced
            </p>
          </div>
        </div>
        <div :if={@trace.truncated} class="alert alert-warning">
          This is a partial trace. Totals reflect only the loaded events.
        </div>
        <section
          :if={@choices != []}
          id="fork-panel"
          style="display:none"
          class="rounded-xl border border-primary/30 bg-base-100 p-5"
        >
          <h2 class="font-semibold">Fork the writing model</h2>
          <p class="my-2 text-sm text-base-content/70">
            Re-run up to 10 text requests from a 20-second window at their original relative times. Voice, device and application events stay recorded. Each selected request can incur provider charges.
          </p>
          <.form for={@form} id="trace-fork" phx-submit="fork">
            <.input
              field={@form[:log_ids]}
              type="select"
              multiple
              required
              size="5"
              class="w-full rounded-lg border border-base-300 bg-base-100 p-2 text-sm"
              label="Requests · hold ⌘ or Ctrl to select several"
              options={@choices}
            />
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@form[:key]}
                type="select"
                options={@keys}
                prompt="Choose a provider key"
                label="Provider"
                required
              />
              <.input field={@form[:model]} label="Alternative model ID" required />
            </div>
            <.input
              field={@form[:prompt]}
              type="textarea"
              label="Replacement system prompt (optional)"
            />
            <button
              type="submit"
              disabled={@running}
              class="btn btn-primary btn-sm"
              data-confirm="Send these requests to the selected model? Provider charges may apply."
            >
              {if @running, do: "Replaying…", else: "Run paid comparison"}
            </button>
          </.form>
        </section>
        <section :if={@result} id="fork-results" class="space-y-2">
          <h2 class="font-semibold">Recorded vs. recomputed</h2>
          <div class="grid grid-cols-2 px-4 text-xs font-medium text-base-content/70">
            <span>Original</span><span>Alternative</span>
          </div>
          <div
            :for={c <- @result.comparisons}
            class="grid grid-cols-2 gap-2 rounded-xl border border-base-300 bg-base-100 p-4 text-sm"
          >
            <.link navigate={~p"/logs/#{c.original_id}"} class="text-primary">
              {c.original_model} · {c.original_status} · {seconds(c.original_latency_ms)} · {price(
                c.original_cost_usd
              )}
            </.link>
            <.link :if={c.replay_id} navigate={~p"/logs/#{c.replay_id}"} class="text-primary">
              {c.replay_model} · {c.replay_status} · {seconds(c.replay_latency_ms)} · {price(
                c.replay_cost_usd
              )}
            </.link>
            <span :if={c.error}>{c.error}</span>
          </div>
        </section>
        <div
          id="conversation-player"
          phx-hook="ConversationTimeline"
          phx-update="ignore"
          data-trace={Jason.encode!(@trace)}
        >
        </div>
        <p class="text-xs text-base-content/65">
          Times use the first recorded event as zero. Device events report playback. Source clips can include sound the listener never heard. Export includes text and event attributes, without audio files.
        </p>
      </div>
    </Layouts.app>
    """
  end
end
