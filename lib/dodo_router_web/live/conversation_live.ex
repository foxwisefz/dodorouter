defmodule DodoRouterWeb.ConversationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Providers, Routers}
  alias DodoRouter.Traces.{Experiment, Timeline}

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

        connections = Providers.list_model_keys(scope.user)

        keys =
          connections
          |> Enum.map(&{"#{&1.label} · #{&1.provider_slug}", &1.id})

        socket =
          assign(socket,
            page_title: "Conversation timeline",
            session_id: id,
            router_ids: Enum.map(routers, & &1.id),
            router_by_slug: Map.new(routers, &{&1.slug, &1.id}),
            keys: keys,
            voice_keys: for(k <- connections, k.provider_slug == "google", do: {k.label, k.id}),
            voice_form: to_form(%{"model" => "gemini-3.8-live"}, as: :voice),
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

    mic = Enum.find(t.events, &(&1.name == "audio.input" and &1[:audio_url]))

    assign(socket,
      trace: t,
      choices: choices,
      changed: false,
      microphone: mic,
      voice_router: mic && socket.assigns.router_by_slug[mic.router]
    )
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
  def handle_event("fork_here", %{"ms" => ms}, socket) when is_integer(ms) and ms >= 0 do
    ids = for {_, id} <- socket.assigns.choices, do: id

    selected =
      socket.assigns.trace.events
      |> Enum.filter(
        &(&1.name == "request" and &1.offset_ms >= ms and &1.log_id in ids and
            not Map.has_key?(&1, :event_id))
      )
      |> Enum.take(10)
      |> Enum.map(& &1.log_id)

    form = to_form(%{"log_ids" => selected, "mode" => "stateful"}, as: :fork)
    {:noreply, assign(socket, form: form)}
  end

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
      mode: params["mode"],
      name: params["name"],
      provider_key_id: params["key"],
      model: params["model"],
      system_prompt: if(params["prompt"] != "", do: params["prompt"])
    }

    {:noreply,
     socket
     |> assign(running: true, result: nil, form: to_form(params, as: :fork))
     |> start_async(:fork, fn ->
       Experiment.run(scope, id, params["log_ids"] || [], target, ids)
     end)}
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
            Choose up to 10 requests. Independent runs preserve start times within a 20-second window. Stateful runs send consecutive text turns in order, using each new answer in the next turn. Voice, device and application events stay recorded. Each selected request can incur provider charges.
          </p>
          <.form for={@form} id="trace-fork" phx-submit="fork">
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@form[:name]}
                label="Experiment name"
                placeholder="Use model name"
                maxlength="120"
              />
              <.input
                field={@form[:mode]}
                type="select"
                label="History"
                options={[
                  {"Independent · recorded history", "independent"},
                  {"Stateful · new answers", "stateful"}
                ]}
              />
            </div>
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
          <.link
            navigate={~p"/experiments/#{@result.experiment_id}"}
            class="link link-primary text-sm"
          >
            Open saved experiment →
          </.link>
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
          data-fork={if @choices != [], do: "enabled"}
          data-trace={Jason.encode!(@trace)}
        >
        </div>
        <details
          :if={@microphone && !@trace.truncated}
          id="voice-trial"
          class="rounded-xl bg-base-100 border border-base-300 p-5"
        >
          <summary class="font-semibold cursor-pointer">Replay microphone with Gemini Live</summary>
          <p class="my-3 text-sm">
            Send saved microphone clips on their recorded schedule to one new Playground session. Only audio is sent. The comparison stays in this tab. Provider charges apply.
          </p>
          <p :if={@voice_keys == []}>Connect a Google model key to run a voice comparison.</p>
          <div
            :if={@voice_keys != []}
            id="voice-replay"
            phx-hook="VoiceReplay"
            phx-update="ignore"
            data-router={@voice_router}
          >
            <.form for={@voice_form} id="live-trial-form" class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@voice_form[:key]}
                type="select"
                options={@voice_keys}
                label="Google connection"
                required
              />
              <.input field={@voice_form[:model]} label="Gemini Live model ID" required />
              <.input field={@voice_form[:prompt]} label="System instructions (optional)" />
              <.input
                field={@voice_form[:silence]}
                type="number"
                min="100"
                max="2000"
                label="End-of-speech silence in ms (optional)"
              />
              <div class="flex gap-3">
                <button class="btn btn-primary btn-sm" type="submit">Run paid voice replay</button>
                <button type="button" class="btn btn-sm" data-stop disabled>Stop</button>
              </div>
              <p role="status" class="text-sm" data-status></p>
            </.form>
          </div>
          <div id="voice-pair" hidden><DodoRouterWeb.ExperimentCompare.viewer /></div>
        </details>
        <p class="text-xs text-base-content/65">
          Times use the first recorded event as zero. Device events report playback. Source clips can include sound the listener never heard. Export includes text and event attributes, without audio files.
        </p>
      </div>
    </Layouts.app>
    """
  end
end
