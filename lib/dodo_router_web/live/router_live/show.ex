defmodule DodoRouterWeb.RouterLive.Show do
  use DodoRouterWeb, :live_view

  alias DodoRouter.Routers.RoutingVersion
  import DodoRouter.Routers.RoutingVersion, only: [matching_keys: 2, plan_type_for_slug: 1]

  alias DodoRouter.Models
  alias DodoRouter.Routers
  alias DodoRouter.Routers.RoutingStep
  alias DodoRouter.Logs
  alias DodoRouter.Logs.MessageNormalizer
  alias DodoRouter.Logs.PendingLog
  alias DodoRouter.Providers
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouter.Usage
  alias DodoRouterWeb.Components.Charts
  alias DodoRouterWeb.RequestComponents
  alias DodoRouterWeb.RouterLive.Connect
  alias DodoRouter.Routers.Proposal

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    router = Routers.get_router!(socket.assigns.current_user, id) |> Routers.with_routing_steps()

    apps = DodoRouter.Applications.for_route(socket.assigns.current_scope, router.id)

    app_id =
      cond do
        params["application_id"] in apps -> params["application_id"]
        length(apps) == 1 -> hd(apps)
        true -> nil
      end

    back = if app_id, do: ~p"/applications/#{app_id}/routing", else: ~p"/applications"
    try_params = if app_id, do: [router_id: id, application_id: app_id], else: [router_id: id]

    socket =
      assign(socket,
        routing_back: back,
        try_params: try_params,
        routing_app: app_id,
        affected_apps: Enum.sort(apps),
        receipt: nil
      )

    if connected?(socket) do
      Phoenix.PubSub.subscribe(DodoRouter.PubSub, "router:#{router.id}:events")
      Logs.subscribe_to_logs(router.id)
    end

    provider_keys = Providers.list_model_keys(socket.assigns.current_user)

    # Requests already in flight have no request_logs row yet, and their
    # :log_pending broadcast fired before this LiveView existed — merge them
    # in from Activity so the list agrees with the sidebar's activity count.
    pending_logs =
      DodoRouter.Activity.list_pending([router.id])
      |> Enum.filter(&(Map.get(&1, :traffic_type, "proxy") == "proxy"))
      |> Enum.map(&Map.put(&1, :id, &1.request_id))

    recent_logs = pending_logs ++ Logs.list_logs(router, limit: 10)
    has_served_request = Logs.has_served_request?(router)

    socket =
      socket
      |> assign(:router, router)
      # In-flight rows by request_id: LiveView streams can't be read back, so
      # a :log_pending_update (a fallback firing mid-request) rebuilds the row
      # from this copy. Entries leave when the terminal :log_created arrives.
      |> assign(:pending_by_request, Map.new(pending_logs, &{&1.request_id, &1}))
      |> assign(:stats, Logs.stats(router))
      |> assign(:latency_percentiles, Logs.latency_percentiles(router))
      |> assign(:step_traffic, Logs.step_traffic(router))
      |> assign(:timeseries, Logs.timeseries(router))
      |> assign(:recent_events, [])
      |> assign(:stats_timer, nil)
      |> assign(:active_requests, 0)
      |> assign(:active_request, false)
      |> assign(:has_routing_steps, length(router.routing_steps) > 0)
      |> assign(:has_served_request, has_served_request)
      |> assign(:connection_result, nil)
      |> assign(:api_format, "openai_chat")
      |> assign(:code_language, "curl")
      |> assign(:connect_collapsed, has_served_request)
      |> assign(:provider_keys, provider_keys)
      |> assign(:provider_info, Registry.provider_info())
      |> assign(:steps_list, router.routing_steps)
      |> assign(:prices, prices(router.routing_steps))
      |> assign(:history, RoutingVersion.history(socket.assigns.current_scope, router.id))
      |> assign(:baseline, RoutingVersion.snapshot(router, router.routing_steps))
      |> assign(:restoring, nil)
      |> assign(:trial, nil)
      |> assign(:draft, nil)
      |> stream(:routing_steps, router.routing_steps)
      |> stream(:recent_logs, recent_logs)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :show, %{"experiment_id" => id, "run_id" => run}) do
    %{current_scope: scope, baseline: baseline, router: router} = socket.assigns
    socket = assign(socket, :page_title, router.name)
    ids = Enum.map(Routers.list_routers(scope.user), & &1.id)

    case Proposal.review(scope, ids, id, run) do
      {:ok, %{baseline: ^baseline, draft: draft} = proposal} ->
        socket
        |> assign(:trial, proposal)
        |> assign(:draft, draft)
        |> show_steps(RoutingVersion.steps(draft))

      {:ok, _} ->
        put_flash(socket, :error, "The experiment does not match this route configuration.")

      {:error, msg} ->
        put_flash(socket, :error, msg)
    end
  end

  defp apply_action(socket, :show, _params) do
    assign(socket, :page_title, socket.assigns.router.name)
  end

  defp apply_action(socket, :edit, _params) do
    assign(socket, :page_title, "Edit #{socket.assigns.router.name}")
  end

  defp apply_action(socket, :routing, _params) do
    socket
    |> assign(:page_title, "Routing - #{socket.assigns.router.name}")
    |> assign(:new_step, %RoutingStep{})
    |> assign(:editing_step, nil)
    |> assign(:step_connection, nil)
    |> assign_step_key_slug(default_step_key_slug(socket.assigns.provider_keys))
    |> assign(:step_model, "")
    |> assign(:step_model_custom, false)
    |> assign_step_efforts()
  end

  defp apply_action(socket, :edit_step, %{"step_id" => step_id}) do
    step =
      Enum.find(socket.assigns.steps_list, &(&1.id == step_id)) ||
        raise Ecto.NoResultsError, queryable: RoutingStep

    # Asked of the catalog, not the adapter's hardcoded list: that list was
    # written mid-2025, so a step on a current model was classified "custom"
    # and got a free-text box, while a retired one counted as known.
    custom? = step.model not in model_options(step.provider)

    socket
    |> assign(:page_title, "Edit Step - #{socket.assigns.router.name}")
    |> assign(:editing_step, step)
    |> assign(:step_connection, step.provider_key_id)
    |> assign_step_key_slug(step_key_slug_for(step, socket.assigns.provider_keys))
    |> assign(:step_model, step.model)
    |> assign(:step_model_custom, custom?)
    |> assign_step_efforts()
  end

  # Effort levels offered in the step form: the model's supported set from
  # models.dev when known, otherwise the canonical list. A step's saved effort
  # is always included so editing never silently drops it.
  defp assign_step_efforts(socket) do
    known =
      Models.reasoning_efforts_for(socket.assigns.step_provider, socket.assigns.step_model)

    base = if known == [], do: RoutingStep.reasoning_efforts(), else: known

    current =
      case socket.assigns.editing_step do
        %RoutingStep{reasoning_effort: effort} -> effort
        _ -> nil
      end

    efforts = if current && current not in base, do: base ++ [current], else: base

    socket
    |> assign(:step_efforts, efforts)
    |> assign(:step_efforts_known, known != [])
  end

  @impl true
  def handle_event("delete_route", _, socket) do
    apps =
      DodoRouter.Applications.for_route(socket.assigns.current_scope, socket.assigns.router.id)

    {:ok, _} = Routers.delete_router(socket.assigns.router)
    Enum.each(apps, &DodoRouter.Applications.notify(%{id: &1}))
    {:noreply, push_navigate(socket, to: socket.assigns.routing_back)}
  end

  def handle_event("set_api_format", %{"format" => format}, socket) do
    if List.keymember?(Connect.formats(), format, 0) do
      clients = Connect.clients(format)
      language = socket.assigns.code_language
      {selected, _} = List.keyfind(clients, language, 0) || hd(clients)
      {:noreply, assign(socket, api_format: format, code_language: selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_code_language", %{"language" => language}, socket) do
    if List.keymember?(Connect.clients(socket.assigns.api_format), language, 0) do
      {:noreply, assign(socket, :code_language, language)}
    else
      {:noreply, socket}
    end
  end

  def handle_event(event, _params, socket) when event in ~w(set_api_format set_code_language) do
    {:noreply, socket}
  end

  def handle_event("toggle_connect", _params, socket) do
    {:noreply, assign(socket, :connect_collapsed, !socket.assigns.connect_collapsed)}
  end

  def handle_event("open_connect", _params, socket) do
    {:noreply, assign(socket, :connect_collapsed, false)}
  end

  def handle_event("toggle_fail_on_context_overflow", params, socket) do
    {:noreply,
     stage(socket, socket.assigns.steps_list, params["fail_on_context_overflow"] == "true")}
  end

  def handle_event("update_step_form", %{"step" => step_params}, socket) do
    prev_slug = socket.assigns.step_key_slug
    key_slug = Map.get(step_params, "key_slug", prev_slug)
    provider_changed? = key_slug != prev_slug
    model = Map.get(step_params, "model")

    {custom?, model} =
      cond do
        provider_changed? ->
          {false, ""}

        model == "__custom__" ->
          {true, ""}

        socket.assigns.step_model_custom ->
          {true, model || ""}

        is_binary(model) and model != "" ->
          {false, model}

        true ->
          {socket.assigns.step_model_custom, socket.assigns.step_model}
      end

    {:noreply,
     socket
     |> assign_step_key_slug(key_slug)
     |> assign(
       :step_connection,
       if(!provider_changed?,
         do: Map.get(step_params, "provider_key_id", socket.assigns.step_connection)
       )
     )
     |> assign(:step_model, model)
     |> assign(:step_model_custom, custom?)
     |> assign_step_efforts()}
  end

  def handle_event("update_step_form", _params, socket) do
    {:noreply, socket}
  end

  def handle_event(event, %{"step" => params}, socket)
      when event in ["add_step", "update_step"] do
    socket =
      assign(socket, :provider_keys, Providers.list_model_keys(socket.assigns.current_scope.user))

    case step_form_attrs(params, socket.assigns) do
      {:ok, attrs} ->
        save_step(socket, attrs)

      :error ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Choose a connection for the selected provider before continuing."
         )}
    end
  end

  def handle_event("delete_step", %{"id" => id}, socket) do
    {:noreply, stage(socket, Enum.reject(socket.assigns.steps_list, &(&1.id == id)))}
  end

  def handle_event(event, %{"id" => id} = params, socket)
      when event in ~w(move_step_up move_step_down drop_step) do
    steps = socket.assigns.steps_list
    from = Enum.find_index(steps, &(&1.id == id))

    target =
      case event do
        "drop_step" -> Enum.find_index(steps, &(&1.id == params["target"]))
        "move_step_up" -> from && from - 1
        "move_step_down" -> from && from + 1
      end

    if from && is_integer(target) && target >= 0 && target < length(steps) do
      {step, rest} = List.pop_at(steps, from)
      {:noreply, stage(socket, List.insert_at(rest, target, step))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("assign_key", %{"key_id" => key_id, "step_id" => id}, socket) do
    steps = socket.assigns.steps_list
    step = Enum.find(steps, &(&1.id == id))

    if step &&
         (key_id == "" or
            Enum.any?(matching_keys(socket.assigns.provider_keys, step), &(&1.id == key_id))) do
      updated = %{step | provider_key_id: if(key_id != "", do: key_id)}
      {:noreply, stage(socket, Enum.map(steps, &if(&1.id == id, do: updated, else: &1)))}
    else
      {:noreply, put_flash(socket, :error, "Choose a key for this provider and plan.")}
    end
  end

  def handle_event("restore_version", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.history, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      version ->
        staged = stage(socket, RoutingVersion.steps(version), version.fail_on_context_overflow)

        undo =
          if version == hd(socket.assigns.history) and
               RoutingVersion.after_snapshot(version) == socket.assigns.baseline,
             do: version.id

        {:noreply, assign(staged, :restoring, undo)}
    end
  end

  def handle_event("discard_routing", _, socket), do: {:noreply, reload_chain(socket)}

  def handle_event("apply_routing", _, %{assigns: %{draft: nil}} = socket), do: {:noreply, socket}

  def handle_event("apply_routing", _, socket) do
    %{current_scope: scope, baseline: baseline, draft: draft} = socket.assigns

    result =
      cond do
        Enum.sort(DodoRouter.Applications.for_route(scope, baseline.router_id)) !=
            socket.assigns.affected_apps ->
          {:error, :stale}

        socket.assigns.trial ->
          Proposal.publish(
            scope,
            Enum.map(Routers.list_routers(scope.user), & &1.id),
            socket.assigns.trial
          )

        socket.assigns.restoring ->
          RoutingVersion.publish_with_version(scope, baseline, draft,
            source: "rollback",
            source_id: socket.assigns.restoring
          )

        true ->
          RoutingVersion.publish_with_version(scope, baseline, draft, [])
      end

    case result do
      {:ok, change} ->
        {:noreply,
         socket
         |> reload_chain()
         |> assign(:receipt, change.id)
         |> put_flash(:info, "Routing changes applied")}

      {:error, :stale} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Routing changed elsewhere. Discard this draft to load the latest configuration."
         )}

      {:error, :invalid_key} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A provider key is no longer available. Discard and reopen the draft to choose a replacement."
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Check all routing steps before applying changes.")}
    end
  end

  defp reload_chain(socket) do
    scope = socket.assigns.current_scope

    router =
      Routers.get_router!(scope.user, socket.assigns.router.id) |> Routers.with_routing_steps()

    socket
    |> assign(:router, router)
    |> assign(:history, RoutingVersion.history(scope, router.id))
    |> assign(:provider_keys, Providers.list_model_keys(scope.user))
    |> assign(:baseline, RoutingVersion.snapshot(router, router.routing_steps))
    |> assign(:restoring, nil)
    |> assign(:trial, nil)
    |> assign(:draft, nil)
    |> show_steps(router.routing_steps)
  end

  defp stage(socket, steps) do
    version = socket.assigns.draft || socket.assigns.baseline
    stage(socket, steps, version.fail_on_context_overflow)
  end

  defp stage(socket, steps, overflow) do
    steps = Enum.with_index(steps, fn step, i -> %{step | position: i} end)

    draft =
      RoutingVersion.snapshot(
        %{socket.assigns.router | fail_on_context_overflow: overflow},
        steps
      )

    socket
    |> assign(:restoring, nil)
    |> assign(:trial, nil)
    |> assign(:draft, if(draft != socket.assigns.baseline, do: draft))
    |> show_steps(steps)
  end

  defp show_steps(socket, steps) do
    socket
    |> assign(:steps_list, steps)
    |> assign(:prices, prices(steps, socket.assigns.prices))
    |> assign(:has_routing_steps, steps != [])
    |> stream(:routing_steps, steps, reset: true)
  end

  defp prices(steps, cached \\ %{}) do
    steps
    |> Enum.map(&{&1.provider, &1.model})
    |> Enum.uniq()
    |> Map.new(fn {provider, model} = key ->
      label =
        Map.get_lazy(cached, key, fn ->
          case Models.get_metered_model(provider, model) do
            %{input_price_per_million: input, output_price_per_million: output}
            when not is_nil(input) and not is_nil(output) ->
              "List price · $#{Decimal.to_string(Decimal.normalize(input), :normal)} in / $#{Decimal.to_string(Decimal.normalize(output), :normal)} out per 1M tokens"

            _ ->
              "List price unavailable"
          end
        end)

      {key, label}
    end)
  end

  @impl true
  def handle_info({:step_started, step_info}, socket) do
    socket =
      if step_info.step_index == 0 do
        active_requests = socket.assigns.active_requests + 1

        socket
        |> assign(:active_requests, active_requests)
        |> assign(:active_request, true)
      else
        socket
      end

    {:noreply,
     push_event(socket, "step_started", %{
       request_id: step_info.request_id,
       step_id: step_info.step_id,
       step_index: step_info.step_index,
       provider: step_info.provider,
       model: step_info.model
     })}
  end

  def handle_info({:step_completed, step_info}, socket) do
    {:noreply,
     push_event(socket, "step_completed", %{
       step_id: step_info.step_id,
       status: to_string(step_info.status),
       latency_ms: step_info.latency_ms
     })}
  end

  def handle_info({DodoRouterWeb.RouterLive.FormComponent, {:saved, router}}, socket) do
    {:noreply, assign(socket, :router, router)}
  end

  def handle_info({:proxy_event, event}, socket) do
    recent_events = [event | Enum.take(socket.assigns.recent_events, 9)]

    if socket.assigns[:stats_timer], do: Process.cancel_timer(socket.assigns[:stats_timer])
    timer = Process.send_after(self(), :refresh_stats, 500)

    active_requests = max(0, socket.assigns.active_requests - 1)

    {:noreply,
     socket
     |> assign(:recent_events, recent_events)
     |> assign(:stats_timer, timer)
     |> assign(:active_requests, active_requests)
     |> assign(:active_request, active_requests > 0)
     |> push_event("request_completed", %{
       request_id: event.request_id,
       status: to_string(event.status)
     })}
  end

  def handle_info(:refresh_stats, socket) do
    router = socket.assigns.router
    stats = Logs.stats(router)

    {:noreply,
     socket
     |> assign(:stats, stats)
     |> assign(:latency_percentiles, Logs.latency_percentiles(router))
     |> assign(:step_traffic, Logs.step_traffic(router))
     |> assign(:timeseries, Logs.timeseries(router))}
  end

  def handle_info({event, %{traffic_type: type}}, socket)
      when event in [:log_created, :log_pending] and type != "proxy",
      do: {:noreply, socket}

  def handle_info({:log_pending, pending}, socket) do
    # Use request_id as stream key so completed log replaces it in place
    pending = Map.put(pending, :id, pending.request_id)

    {:noreply,
     socket
     |> assign(
       :pending_by_request,
       Map.put(socket.assigns.pending_by_request, pending.request_id, pending)
     )
     |> stream_insert(:recent_logs, pending, at: 0, limit: 10)}
  end

  def handle_info({:log_pending_removed, %{request_id: id}}, socket) do
    case Map.pop(socket.assigns.pending_by_request, id) do
      {nil, _} ->
        {:noreply, socket}

      {pending, remaining} ->
        {:noreply,
         socket
         |> assign(:pending_by_request, remaining)
         |> stream_delete(:recent_logs, pending)}
    end
  end

  def handle_info({:log_pending_update, update}, socket) do
    # A fallback moved an in-flight request to its backup step: rebuild the
    # row from the tracked copy so it names the step actually serving, not
    # the provider that already failed.
    case socket.assigns.pending_by_request[update.request_id] do
      nil ->
        {:noreply, socket}

      pending ->
        pending = PendingLog.apply_fallback(pending, update)

        {:noreply,
         socket
         |> assign(
           :pending_by_request,
           Map.put(socket.assigns.pending_by_request, update.request_id, pending)
         )
         |> stream_insert(:recent_logs, pending)}
    end
  end

  def handle_info({:log_created, log}, socket) do
    # Use request_id as key to replace pending entry in place
    log = Map.put(log, :id, log.request_id)

    {:noreply,
     socket
     |> track_first_response(log)
     |> assign(
       :pending_by_request,
       Map.delete(socket.assigns.pending_by_request, log.request_id)
     )
     |> stream_insert(:recent_logs, log)}
  end

  defp track_first_response(
         %{assigns: %{has_served_request: false}} = socket,
         %{traffic_type: "proxy", replayed_from_id: nil, status: status} = log
       )
       when status in ["success", "fallback", "error"] do
    assign(socket,
      connection_result: Map.take(log, [:status, :request_id, :latency_ms]),
      has_served_request: status in ["success", "fallback"]
    )
  end

  defp track_first_response(socket, _log), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="router-show-page" class="relative overflow-hidden">
        <!-- Content -->
        <div class="relative z-10">
          <!-- Header -->
          <div
            id="router-header"
            class="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-4 mb-8"
          >
            <div>
              <div class="flex items-center gap-3">
                <.link
                  navigate={@routing_back}
                  class="p-2 rounded-lg hover:bg-base-200 transition-colors text-base-content/60 hover:text-base-content"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    class="h-5 w-5"
                    fill="none"
                    viewBox="0 0 24 24"
                    stroke="currentColor"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      stroke-width="2"
                      d="M15 19l-7-7 7-7"
                    />
                  </svg>
                </.link>
                <div>
                  <h1 class="text-2xl font-bold">{@router.name}</h1>
                  <p class="text-base-content/50 font-mono text-sm">{@router.slug}</p>
                  <p class="text-xs text-base-content/40 mt-0.5">
                    Session header: <span class="font-mono">{@router.session_header}</span>
                  </p>
                </div>
              </div>
            </div>
            <div class="flex flex-wrap items-center gap-2">
              <.link
                :if={@affected_apps != []}
                id="router-sessions-link"
                navigate={
                  if @routing_app,
                    do: ~p"/applications/#{@routing_app}/conversations?router_id=#{@router.id}",
                    else: ~p"/applications?#{[destination: "conversations", router_id: @router.id]}"
                }
                class="btn btn-sm btn-outline btn-primary gap-2"
              >
                <.icon name="hero-rectangle-stack" class="size-4" /> Sessions
              </.link>
              <.link
                patch={~p"/routers/#{@router}/edit"}
                class="btn btn-sm bg-base-200 border-base-300/50 hover:bg-base-300 gap-2"
              >
                <.icon name="hero-pencil" class="size-4" /> Edit
              </.link>
              <.link
                id="router-playground-link"
                navigate={~p"/playground?#{@try_params}"}
                class="btn btn-sm bg-base-200 border-base-300/50 hover:bg-base-300 gap-2"
              >
                <.icon name="hero-chat-bubble-left-right" class="size-4" /> Try it
              </.link>
            </div>
          </div>

          <div :if={@draft} class="card-bordered mb-6">
            <a href="#routing-draft" class="link link-primary font-medium">Review routing draft</a>
            <span class="ml-2 text-sm">Live requests still use the saved route.</span>
          </div>
          <.router_setup
            :if={is_nil(@draft)}
            router={@router}
            steps={@steps_list}
            provider_keys={@provider_keys}
            has_served_request={@has_served_request}
          />
          
    <!-- Stats -->
          <div class="grid grid-cols-2 lg:grid-cols-4 gap-3 mb-8">
            <Charts.stat_tile
              id="router-requests"
              label="Requests (24h)"
              value={to_string(@stats.total_requests)}
              spark={Enum.map(@timeseries, & &1.total)}
            />
            <Charts.stat_tile
              id="router-success"
              label="Success Rate"
              value={success_rate(@stats)}
              value_class={success_color(@stats)}
            />
            <Charts.stat_tile
              id="router-tokens"
              label="Tokens Used"
              value={Charts.format_compact(@stats.total_tokens)}
              spark={Enum.map(@timeseries, &(&1.total_tokens || 0))}
            />
            <Charts.stat_tile
              id="router-latency"
              label="p95 Latency"
              value={Charts.format_ms(@latency_percentiles.p95)}
              subtext={"p50 #{Charts.format_ms(@latency_percentiles.p50)}"}
            />
          </div>

          <Connect.panel
            application_id={@try_params[:application_id]}
            router={@router}
            format={@api_format}
            language={@code_language}
            collapsed={@connect_collapsed}
            result={@connection_result}
          />
          
    <!-- Primary model and fallbacks -->
          <div class="card-bordered mb-8" id="routing-chain-container" phx-hook="RequestFlowAnimation">
            <div class="flex items-center justify-between mb-3">
              <div class="flex items-center gap-3">
                <h2 class="section-title mb-0">Primary model and fallbacks</h2>
                <span
                  :if={@has_routing_steps}
                  class="text-xs text-base-content/40"
                  title="Share of served requests and error rate per step, last 24h"
                >
                  traffic share · last 24h
                </span>
                <div
                  :if={@active_request}
                  class="flex items-center gap-2 px-2.5 py-1 bg-green-500/25 rounded-full text-xs font-medium text-green-400"
                >
                  <span class="request-flow-pulse w-2 h-2 rounded-full bg-green-400"></span>
                  Processing...
                </div>
              </div>
              <div class="flex items-center gap-4">
                <form phx-change="toggle_fail_on_context_overflow" class="flex items-center gap-2">
                  <label class="relative inline-flex items-center cursor-pointer">
                    <input
                      type="checkbox"
                      name="fail_on_context_overflow"
                      value="true"
                      checked={(@draft || @baseline).fail_on_context_overflow}
                      class="sr-only peer"
                    />
                    <div class="w-9 h-5 bg-base-300 peer-focus:outline-none rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-gray-300 after:border after:rounded-full after:h-4 after:w-4 after:transition-all peer-checked:bg-primary">
                    </div>
                    <span class="ml-2 text-sm text-base-content/70">
                      Skip fallback on context overflow
                    </span>
                  </label>
                  <div class="relative group">
                    <.icon
                      name="hero-question-mark-circle"
                      class="size-4 text-base-content/40 cursor-help"
                    />
                    <div class="absolute bottom-full left-1/2 -translate-x-1/2 mb-2 hidden group-hover:block w-64 p-2 text-xs bg-base-100 border border-base-300 rounded-lg shadow-lg text-base-content/80 z-50">
                      When enabled, requests that exceed a model's context window will skip fallbacks and fail immediately.
                    </div>
                  </div>
                </form>
                <.link patch={~p"/routers/#{@router}/routing"} class="btn btn-primary btn-sm">
                  {if @has_routing_steps, do: "Add fallback", else: "Choose primary"}
                </.link>
              </div>
            </div>
            <div :if={@routing_app} class="mb-4 flex gap-4 text-sm text-primary">
              <.link navigate={~p"/applications/#{@routing_app}/changes"} class="hover:underline">
                Change history
              </.link>
              <.link
                :if={@receipt}
                id="view-impact"
                navigate={~p"/applications/#{@routing_app}/changes/#{@receipt}"}
                class="font-semibold hover:underline"
              >
                View production impact →
              </.link>
            </div>
            <.routing_review
              shared={length(@affected_apps)}
              baseline={@baseline}
              draft={@draft}
              trial={@trial}
              history={@history}
              keys={@provider_keys}
            />
            <p :if={@has_routing_steps} class="mb-4 text-sm text-base-content/65">
              Requests start at the primary model. If it cannot serve a request, the next eligible fallback takes over.
              Drag a step number or use the arrows to change the order.
            </p>
            <div id="routing-steps" phx-update="stream" class="relative">
              <div
                :for={{dom_id, step} <- @streams.routing_steps}
                id={dom_id}
                data-step-id={step.id}
                data-step-index={step.position}
                class="step-card-wrapper"
              >
                <!-- The step card itself -->
                <div class="step-card flex items-center gap-4 relative overflow-hidden">
                  <!-- Animated border glow overlay -->
                  <div class="step-glow-overlay"></div>
                  <!-- Step number with status ring -->
                  <div
                    draggable="true"
                    data-routing-handle
                    title="Drag to reorder"
                    class="step-number-ring cursor-grab active:cursor-grabbing"
                    data-step-number={step.position + 1}
                  >
                    <div class="w-8 h-8 rounded-full bg-primary/20 text-primary flex items-center justify-center font-bold text-sm flex-shrink-0 relative z-10">
                      {step.position + 1}
                    </div>
                  </div>
                  <div class="flex-1 min-w-0">
                    <div class="flex items-center gap-2 flex-wrap">
                      <div class="w-5 h-5 rounded flex items-center justify-center shrink-0 bg-base-200">
                        <.provider_logo
                          slug={Registry.to_key_slug(step.provider, step.plan_type)}
                          class="w-3.5 h-3.5"
                        />
                      </div>
                      <span class="text-xs font-semibold text-primary">
                        {if step.position == 0, do: "Primary", else: "Fallback #{step.position}"}
                      </span>
                      <span class="font-medium text-base-content/90">{step.provider}</span>
                      <span class="text-base-content/40">/</span>
                      <span class="font-mono text-sm text-base-content/70">{step.model}</span>
                      <span
                        :if={step.plan_type == "coding"}
                        class="px-1.5 py-0.5 rounded text-xs bg-secondary/20 text-secondary"
                      >
                        coding
                      </span>
                      <span
                        :if={step.reasoning_effort}
                        class="px-1.5 py-0.5 rounded text-xs bg-accent/20 text-accent"
                        title="Reasoning effort"
                      >
                        thinking: {step.reasoning_effort}
                      </span>
                      <span
                        :if={is_nil(step.reasoning_effort) and step.thinking_enabled}
                        class="px-1.5 py-0.5 rounded text-xs bg-accent/20 text-accent"
                      >
                        thinking
                      </span>
                    </div>
                    <p class="mt-1 text-xs text-base-content/60">
                      {@prices[{step.provider, step.model}]}
                    </p>
                    <p
                      :if={warning = RoutingStep.live_transport_warning(step.provider, step.model)}
                      id={"unsupported-live-#{step.id}"}
                      class="alert alert-warning mt-2 text-sm"
                    >
                      {warning}
                    </p>
                    <p
                      :if={
                        step.model == "gpt-live-1.2" and step.provider in ["openai", "openai-codex"]
                      }
                      class="alert alert-info mt-2 text-sm"
                    >
                      Connect to <code>/v1/live</code>. GPT-Live bills by session time and tool delegation may cost extra. Turn boundaries are estimated. Tool backend · {@router.gpt_live_backend ||
                        "Off — choose Edit to enable tools."}
                      <span :if={step.provider == "openai-codex"}>
                        Codex access is unverified. Test in Playground first.
                      </span>
                    </p>
                    <p
                      :if={step.provider == "google" and step.model == "gemini-live-duplex-1"}
                      class="alert alert-info mt-2 text-sm"
                    >
                      Connect to <code>/v1/live</code>
                      with continuous 16 kHz audio. Google charges for connected time, including silence. Turn boundaries are estimated.
                    </p>
                    <.step_traffic_indicator
                      :if={is_nil(@draft)}
                      step={step}
                      traffic={Map.get(@step_traffic, step.id)}
                      total_served={step_traffic_total(@step_traffic)}
                    />
                    <% eligible_keys = matching_keys(@provider_keys, step) %>
                    <% assigned? = Enum.any?(eligible_keys, &(&1.id == step.provider_key_id)) %>
                    <div class="mt-2">
                      <.form id={"step-key-form-#{step.id}"} for={%{}} phx-change="assign_key">
                        <input type="hidden" name="step_id" value={step.id} />
                        <select
                          id={"step-key-#{step.id}"}
                          aria-label={"Provider key for step #{step.position + 1}, #{step.model}"}
                          name="key_id"
                          class={[
                            "text-sm py-1.5 px-3 rounded-lg border transition-colors appearance-none bg-no-repeat bg-right pr-8",
                            if(assigned?,
                              do: "bg-base-200/50 border-base-300/30 text-base-content/70",
                              else: "bg-warning/5 border-warning/30 text-warning"
                            )
                          ]}
                          style="background-image: url('data:image/svg+xml;charset=UTF-8,%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 20 20%22 fill=%22%236b7280%22%3E%3Cpath fill-rule=%22evenodd%22 d=%22M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z%22 clip-rule=%22evenodd%22/%3E%3C/svg%3E');"
                        >
                          <option value="">Choose a provider key</option>
                          <%!-- Same label as every other provider-key picker. --%>
                          <%= for key <- eligible_keys do %>
                            <option value={key.id} selected={step.provider_key_id == key.id}>
                              {DodoRouterWeb.ProviderComponents.provider_key_option_label(key)}
                            </option>
                          <% end %>
                        </select>
                      </.form>
                      <p
                        :if={selected_key_problem(eligible_keys, step)}
                        class="mt-1.5 text-xs text-error flex items-center gap-1"
                      >
                        <.icon name="hero-x-circle" class="size-3.5 shrink-0" />
                        {selected_key_problem(eligible_keys, step)}
                        <.link navigate={~p"/providers"} class="underline">Fix in Providers</.link>
                      </p>
                      <p :if={step.provider_key_id && !assigned?} class="mt-1.5 text-xs text-warning">
                        Choose a key that matches this step’s provider and plan.
                      </p>
                    </div>
                  </div>
                  <.link
                    :if={assigned? && is_nil(@draft)}
                    id={"test-step-#{step.id}"}
                    navigate={~p"/playground?#{@try_params ++ [step_id: step.id]}"}
                    class="btn btn-sm btn-ghost text-primary"
                    title="Try this model and key in Playground. Sending may incur provider charges."
                  >
                    Test in Playground
                  </.link>
                  <div class="flex flex-col gap-1">
                    <button
                      phx-click="move_step_up"
                      phx-value-id={step.id}
                      class="p-1 rounded hover:bg-base-300 text-base-content/40 hover:text-base-content transition-colors"
                      title="Move up"
                    >
                      <svg
                        xmlns="http://www.w3.org/2000/svg"
                        class="h-4 w-4"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke="currentColor"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          stroke-width="2"
                          d="M5 15l7-7 7 7"
                        />
                      </svg>
                    </button>
                    <button
                      phx-click="move_step_down"
                      phx-value-id={step.id}
                      class="p-1 rounded hover:bg-base-300 text-base-content/40 hover:text-base-content transition-colors"
                      title="Move down"
                    >
                      <svg
                        xmlns="http://www.w3.org/2000/svg"
                        class="h-4 w-4"
                        fill="none"
                        viewBox="0 0 24 24"
                        stroke="currentColor"
                      >
                        <path
                          stroke-linecap="round"
                          stroke-linejoin="round"
                          stroke-width="2"
                          d="M19 9l-7 7-7-7"
                        />
                      </svg>
                    </button>
                  </div>
                  <.link
                    patch={~p"/routers/#{@router}/routing/#{step.id}/edit"}
                    class="p-2 rounded-lg hover:bg-base-300 text-base-content/40 hover:text-base-content transition-colors"
                    title="Edit step"
                  >
                    <.icon name="hero-pencil" class="size-4" />
                  </.link>
                  <button
                    phx-click="delete_step"
                    phx-value-id={step.id}
                    class="p-2 rounded-lg hover:bg-error/10 text-base-content/40 hover:text-error transition-colors"
                    title="Remove from draft"
                  >
                    <svg
                      xmlns="http://www.w3.org/2000/svg"
                      class="h-4 w-4"
                      fill="none"
                      viewBox="0 0 24 24"
                      stroke="currentColor"
                    >
                      <path
                        stroke-linecap="round"
                        stroke-linejoin="round"
                        stroke-width="2"
                        d="M19 7l-.867 12.142A2 2 0 0116.138 21H7.862a2 2 0 01-1.995-1.858L5 7m5 4v6m4-6v6m1-10V4a1 1 0 00-1-1h-4a1 1 0 00-1 1v3M4 7h16"
                      />
                    </svg>
                  </button>
                </div>
              </div>
            </div>
            <p :if={!@has_routing_steps} class="empty-state py-8">
              No routing steps configured. Add one to start proxying requests.
            </p>
          </div>
          
    <!-- Recent Logs -->
          <div class="card-bordered mb-8" id="recent-logs-card">
            <div class="flex items-center justify-between mb-3">
              <h2 class="section-title mb-0">Recent Logs</h2>
              <.link
                navigate={~p"/logs?router_id=#{@router.id}"}
                class="text-sm text-primary hover:underline"
              >
                View all logs
              </.link>
            </div>
            <div
              id="recent-logs"
              phx-update="stream"
              phx-hook="LogEntryAnimations"
              class="peer space-y-2"
            >
              <.link
                :for={{dom_id, log} <- @streams.recent_logs}
                id={dom_id}
                navigate={
                  if log.status != "pending",
                    do: RequestComponents.detail_path(log, ~p"/routers/#{@router.id}"),
                    else: nil
                }
                class={[
                  "block p-3 rounded-lg text-sm transition-colors",
                  log.status == "pending" && "bg-info/10 animate-pulse",
                  log.status == "success" && "hover:bg-base-200",
                  log.status == "fallback" && "bg-warning/10 hover:bg-warning/20",
                  log.status == "error" && "bg-error/10 hover:bg-error/20"
                ]}
              >
                <div class="flex items-center justify-between">
                  <div class="flex items-center gap-3">
                    <span class={[
                      "w-2 h-2 rounded-full shrink-0",
                      log.status == "pending" && "bg-info",
                      log.status == "success" && "bg-success",
                      log.status == "fallback" && "bg-warning",
                      log.status == "error" && "bg-error"
                    ]}>
                    </span>
                    <div class="flex items-center gap-2">
                      <div class="w-4 h-4 rounded flex items-center justify-center shrink-0 bg-base-200">
                        <.provider_logo slug={normalize_slug(log.final_provider)} class="w-3 h-3" />
                      </div>
                      <span class="font-mono text-base-content/80">
                        {log.final_provider}/{log.final_model}
                      </span>
                    </div>
                    <span
                      :if={log.call_type}
                      class="px-1.5 py-0.5 rounded text-xs font-medium bg-base-300/50 text-base-content/70"
                    >
                      {call_type_name(log.call_type)}
                    </span>
                    <span class={[
                      "px-1.5 py-0.5 rounded text-xs font-medium",
                      status_badge_class(log.status)
                    ]}>
                      {RequestComponents.status_label(log.status)}
                    </span>
                  </div>
                  <div class="flex items-center gap-4 text-base-content/50 text-sm shrink-0">
                    <%= if Map.get(log, :cache_read_tokens) && log.cache_read_tokens > 0 do %>
                      <span class="inline-flex items-center gap-1 text-[10px] text-success bg-success/10 px-1.5 py-0.5 rounded">
                        <svg class="w-3 h-3" fill="none" viewBox="0 0 24 24" stroke="currentColor">
                          <path
                            stroke-linecap="round"
                            stroke-linejoin="round"
                            stroke-width="2"
                            d="M13 10V3L4 14h7v7l9-11h-7z"
                          />
                        </svg>
                        {cache_pct(log)}
                      </span>
                    <% end %>
                    <span :if={Map.get(log, :latency_ms)} class="font-mono">
                      {Charts.format_ms(log.latency_ms)}
                    </span>
                    <.local_time
                      id={"#{dom_id}-time"}
                      datetime={log.inserted_at}
                      class="font-mono text-xs"
                    />
                  </div>
                </div>
                <div
                  :if={last_message_preview(log)}
                  class="mt-2 text-xs text-base-content/60 truncate pl-5"
                >
                  {last_message_preview(log)}
                </div>
              </.link>
            </div>
            <p class="empty-state py-8 peer-has-[a]:hidden">
              Requests will appear here as they arrive.
            </p>
          </div>
          
    <!-- Live Events -->
          <div :if={length(@recent_events) > 0} class="card-bordered">
            <div class="flex items-center gap-3 mb-3">
              <h2 class="section-title mb-0">Recent Events</h2>
              <span class="flex items-center gap-1.5 px-2 py-0.5 bg-success/10 rounded text-xs font-medium text-success">
                <span class="live-dot"></span> Live
              </span>
            </div>
            <div class="space-y-2">
              <div
                :for={event <- @recent_events}
                class={"flex items-center justify-between p-3 rounded-lg text-sm #{event_class(event)}"}
              >
                <div class="flex items-center gap-3">
                  <span class={"w-2 h-2 rounded-full #{event_dot_class(event)}"}></span>
                  <div class="flex items-center gap-2">
                    <div class="w-4 h-4 rounded flex items-center justify-center shrink-0 bg-base-200">
                      <.provider_logo slug={normalize_slug(event.provider)} class="w-3 h-3" />
                    </div>
                    <span class="font-mono text-base-content/80">{event.provider}/{event.model}</span>
                  </div>
                  <span
                    :if={event.had_fallback}
                    class="px-1.5 py-0.5 bg-warning/20 text-warning rounded text-xs"
                  >
                    fallback
                  </span>
                </div>
                <span class="text-base-content/50 font-mono">{event.latency_ms}ms</span>
              </div>
            </div>
          </div>
          
    <!-- Routing Modal -->
          <.modal
            :if={@live_action in [:routing, :edit_step]}
            id="routing-modal"
            show
            on_cancel={JS.patch(~p"/routers/#{@router}")}
          >
            <h3 class="text-lg font-semibold mb-6">
              {cond do
                @editing_step -> "Edit routing step"
                @has_routing_steps -> "Add fallback"
                true -> "Choose primary"
              end}
            </h3>
            <form
              phx-submit={if @editing_step, do: "update_step", else: "add_step"}
              phx-change="update_step_form"
              class="space-y-5"
            >
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-2">Provider</label>
                <select
                  name="step[key_slug]"
                  class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                  required
                >
                  <%= for slug <- step_slug_options() do %>
                    <option value={slug} selected={@step_key_slug == slug}>
                      {@provider_info[slug][:name] || slug}
                    </option>
                  <% end %>
                </select>
                <%= case connections(@provider_keys, @step_key_slug) do %>
                  <% [] -> %>
                    <p
                      id="step-provider-no-keys"
                      class="text-xs text-warning mt-1.5 flex items-center gap-1.5"
                    >
                      <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
                      <span>
                        You haven't added an API key for this provider —
                        <.link
                          navigate={
                            ~p"/providers?#{[provider: @step_key_slug, return_to: ~p"/routers/#{@router}"]}"
                          }
                          class="underline font-medium"
                        >
                          add one in Providers
                        </.link>
                        so this step can serve requests.
                      </span>
                    </p>
                  <% keys -> %>
                    <.input
                      id="step-connection"
                      name="step[provider_key_id]"
                      type="select"
                      label="Connection"
                      prompt="Choose a connection"
                      options={
                        Enum.map(
                          keys,
                          &{DodoRouterWeb.ProviderComponents.provider_key_option_label(&1), &1.id}
                        )
                      }
                      value={@step_connection}
                      required
                    />
                    <p
                      :if={warning = selected_key_problem(keys, %{provider_key_id: @step_connection})}
                      id="step-key-warning"
                      class="mt-1.5 text-xs text-error"
                    >
                      {warning}
                    </p>
                <% end %>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-2">Model</label>
                <select
                  :if={not @step_model_custom}
                  name="step[model]"
                  class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                >
                  <option value="" disabled selected={@step_model == ""}>
                    Select a model…
                  </option>
                  <%= for model <- model_options(@step_provider) do %>
                    <option value={model} selected={@step_model == model}>
                      {model}
                    </option>
                  <% end %>
                  <option value="__custom__" selected={@step_model_custom}>
                    Custom…
                  </option>
                </select>
                <input
                  :if={@step_model_custom}
                  type="text"
                  name="step[model]"
                  value={@step_model}
                  placeholder="Enter exact model name"
                  class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                  required
                />
                <p class="text-xs text-base-content/50 mt-1.5">
                  Pick a known model or choose <span class="font-medium">Custom…</span>
                  to enter any model id.
                </p>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-2">
                  Reasoning Effort
                </label>
                <select
                  name="step[reasoning_effort]"
                  class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                >
                  <option
                    value=""
                    selected={is_nil(@editing_step) or is_nil(@editing_step.reasoning_effort)}
                  >
                    Default (provider decides)
                  </option>
                  <%= for effort <- @step_efforts do %>
                    <option
                      value={effort}
                      selected={@editing_step && @editing_step.reasoning_effort == effort}
                    >
                      {effort_label(effort)}
                    </option>
                  <% end %>
                </select>
                <p :if={@step_efforts_known} class="text-xs text-base-content/50 mt-1.5">
                  Levels this model supports (from models.dev), translated into whatever depth control the provider actually takes — a level for OpenAI-family and Anthropic, a token budget for Gemini, on/off for providers with only a switch. Leave unset to honor the client request or provider default.
                </p>
                <p :if={!@step_efforts_known} class="text-xs text-base-content/50 mt-1.5">
                  Supported levels unknown for this model — the level is translated into the provider's own depth control and an unsupported one will error visibly in the logs rather than being silently downgraded. Leave unset to honor the client request or provider default.
                </p>
              </div>
              <%!-- z.ai specific options --%>
              <details
                class="group rounded-lg border border-base-300/40 bg-base-200/30"
                open={@editing_step && (@editing_step.temperature || @editing_step.max_tokens)}
              >
                <summary class="cursor-pointer list-none px-4 py-3 flex items-center justify-between text-sm font-medium text-base-content/70 select-none">
                  Advanced
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    class="h-4 w-4 text-base-content/40 transition-transform group-open:rotate-180"
                    fill="none"
                    viewBox="0 0 24 24"
                    stroke="currentColor"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      stroke-width="2"
                      d="M19 9l-7 7-7-7"
                    />
                  </svg>
                </summary>
                <div class="px-4 pb-4 pt-1 grid grid-cols-2 gap-4">
                  <div>
                    <label class="block text-sm font-medium text-base-content/70 mb-2">
                      Temperature
                    </label>
                    <input
                      type="number"
                      name="step[temperature]"
                      step="0.1"
                      min="0"
                      max="2"
                      placeholder="Optional"
                      value={@editing_step && @editing_step.temperature}
                      class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                    />
                  </div>
                  <div>
                    <label class="block text-sm font-medium text-base-content/70 mb-2">
                      Max Tokens
                    </label>
                    <input
                      type="number"
                      name="step[max_tokens]"
                      min="1"
                      placeholder="Optional"
                      value={@editing_step && @editing_step.max_tokens}
                      class="w-full py-2.5 px-3 bg-base-200 border border-base-300/50 rounded-lg"
                    />
                  </div>
                  <p class="col-span-2 text-xs text-base-content/50">
                    Optional overrides. Most requests forward the client's values automatically.
                  </p>
                </div>
              </details>
              <div class="flex justify-end gap-3 pt-4 border-t border-base-300/50">
                <button
                  type="button"
                  phx-click={JS.patch(~p"/routers/#{@router}")}
                  class="btn btn-ghost"
                >
                  Cancel
                </button>
                <button type="submit" class="btn btn-primary">
                  {if @editing_step, do: "Save to draft", else: "Add to draft"}
                </button>
              </div>
            </form>
          </.modal>
        </div>
        <!-- close content z-10 wrapper -->

        <.modal
          :if={@live_action == :edit}
          id="router-edit-modal"
          show
          on_cancel={JS.patch(~p"/routers/#{@router}")}
        >
          <.live_component
            module={DodoRouterWeb.RouterLive.FormComponent}
            id={@router.id}
            title="Edit route"
            action={:edit}
            router={@router}
            current_user={@current_user}
            patch={~p"/routers/#{@router}"}
          />
          <button
            id="delete-route"
            type="button"
            class="btn btn-ghost text-error mt-6"
            phx-click="delete_route"
            data-confirm={"Permanently delete #{@router.name} from every application, including its keys, logs and experiments?"}
          >
            Delete route
          </button>
        </.modal>
      </div>
    </Layouts.app>
    """
  end

  defp routing_review(assigns) do
    ~H"""
    <div
      :if={@draft}
      id="routing-draft"
      class="mb-5 scroll-mt-24 rounded-xl border border-primary/25 bg-primary/5 p-5"
      phx-hook="ScrollIntoView"
    >
      <h3 class="font-semibold">Review routing draft</h3>
      <p :if={@shared > 1} class="text-sm font-medium">
        This route is shared by {@shared} applications. Changes affect all of them.
      </p>
      <div :if={@trial} class="my-4 space-y-3 text-sm">
        <.link navigate={~p"/experiments/pipelines/#{@trial.id}"} class="link link-primary">
          View blind comparison
        </.link>
        <DodoRouterWeb.RoutingDecision.evidence row={@trial.evidence} />
        <p :for={warning <- @trial.warnings}>{warning}</p>
      </div>
      <p class="text-sm mt-1 text-base-content/70">
        Changes take effect together on the next request after you apply them. This draft lasts only while the page stays connected.
      </p>
      <div class="grid grid-cols-2 gap-5 my-4">
        <div :for={{title, version} <- [{"Live", @baseline}, {"Draft", @draft}]} class="min-w-0">
          <h4 class="font-medium text-sm">{title}</h4>
          <.version_summary version={version} keys={@keys} />
        </div>
      </div>
      <p :if={@draft.steps == []} class="mb-3 text-error text-sm">
        Removing all steps stops requests from reaching any model.
      </p>
      <p
        :if={Enum.any?(@draft.steps, &is_nil(&1["provider_key_id"]))}
        class="mb-3 text-warning text-sm"
      >
        Unassigned steps have no provider connection. Z.ai and Moonshot may still use legacy router credentials.
      </p>
      <div class="flex gap-2">
        <button
          id="apply-routing"
          data-confirm="Apply this routing draft to production?"
          phx-click="apply_routing"
          phx-disable-with="Applying…"
          class="btn btn-primary btn-sm"
        >
          Apply changes
        </button>
        <button id="discard-routing" phx-click="discard_routing" class="btn btn-ghost btn-sm">
          Discard draft
        </button>
      </div>
    </div>
    <details :if={@history != [] && is_nil(@draft)} id="routing-history" class="mb-4">
      <summary class="cursor-pointer text-sm font-medium text-primary">Routing history</summary>
      <p class="mt-2 text-xs text-base-content/70">
        Previous configurations, newest first. Restore opens a draft for review.
      </p>
      <div :for={version <- @history} class="flex justify-between gap-4 border-b border-base-300 py-3">
        <div>
          <p class="text-sm font-medium">
            Before {Calendar.strftime(version.inserted_at, "%d %b %Y · %H:%M:%S UTC")}
          </p>
          <.version_summary version={version} keys={@keys} />
        </div>
        <button class="btn btn-ghost btn-sm" phx-click="restore_version" phx-value-id={version.id}>
          Restore
        </button>
      </div>
    </details>
    """
  end

  defp version_summary(assigns) do
    ~H"""
    <ol class="text-sm break-words">
      <li :for={step <- RoutingVersion.steps(@version)} class="my-2">
        <strong>{step.position + 1}. {step.model}</strong>
        <p class="text-xs text-base-content/75">
          {step.provider} · {step.plan_type} · {case assigned_key(@keys, step) do
            nil -> if step.provider_key_id, do: "Key unavailable", else: "No key"
            key -> DodoRouterWeb.ProviderComponents.provider_key_option_label(key)
          end}
        </p>
        <p class="text-xs text-base-content/75">
          {Enum.join(
            Enum.reject(
              [
                step.reasoning_effort && "Effort #{step.reasoning_effort}",
                if(!is_nil(step.thinking_enabled), do: "Thinking #{step.thinking_enabled}"),
                step.max_tokens && "Max tokens #{step.max_tokens}",
                step.temperature && "Temperature #{step.temperature}"
              ],
              &is_nil/1
            ),
            " · "
          )}
        </p>
      </li>
    </ol>
    <p :if={@version.steps == []} class="text-sm">No steps</p>
    <p class="text-xs text-base-content/70">
      Context overflow · {if @version.fail_on_context_overflow, do: "Stop", else: "Try fallback"}
    </p>
    """
  end

  defp success_rate(%{total_requests: 0}), do: "-"

  defp success_rate(stats), do: RequestComponents.delivery_rate(stats)

  defp effort_label("none"), do: "None (disabled)"
  defp effort_label("minimal"), do: "Minimal"
  defp effort_label("low"), do: "Low"
  defp effort_label("medium"), do: "Medium"
  defp effort_label("high"), do: "High"
  defp effort_label("xhigh"), do: "Extra High"
  defp effort_label("max"), do: "Max"
  defp effort_label(other), do: other

  defp success_color(%{total_requests: 0}), do: ""

  defp success_color(%{total_requests: total, successful_requests: success}) do
    rate = success / total * 100

    cond do
      rate >= 95 -> ""
      rate >= 80 -> "text-warning"
      true -> "text-error"
    end
  end

  defp event_class(%{status: :success}), do: "bg-success/10"
  defp event_class(%{status: :fallback}), do: "bg-warning/10"
  defp event_class(_), do: "bg-error/10"

  defp event_dot_class(%{status: :success}), do: "bg-success"
  defp event_dot_class(%{status: :fallback}), do: "bg-warning"
  defp event_dot_class(_), do: "bg-error"

  defp status_badge_class("success"), do: "text-base-content/70"
  defp status_badge_class("fallback"), do: "bg-warning/20 text-warning"
  defp status_badge_class("error"), do: "bg-error/20 text-error"
  defp status_badge_class("pending"), do: "bg-info/20 text-info"
  defp status_badge_class(_), do: "bg-base-300 text-base-content/60"

  defp last_message_preview(log) do
    if is_nil(Map.get(log, :request_body)) do
      nil
    else
      {messages, _} = MessageNormalizer.parse_request_body(log.request_body)

      messages
      |> Enum.reverse()
      |> Enum.find(fn msg ->
        msg.role in ~w(user assistant)
      end)
      |> case do
        nil -> nil
        %{content: content} when is_binary(content) and content != "" -> truncate_preview(content)
        %{reasoning_content: rc} when is_binary(rc) and rc != "" -> truncate_preview(rc)
        _ -> nil
      end
    end
  end

  defp truncate_preview(content) do
    if String.length(content) > 120 do
      String.slice(content, 0, 120) <> "..."
    else
      content
    end
  end

  defp cache_pct(log) do
    case Usage.cache_hit_pct(log.prompt_tokens, log.cache_read_tokens, log.cache_write_tokens, 0) do
      nil -> ""
      pct -> "#{trunc(pct)}%"
    end
  end

  # New users get the provider they already added a key for preselected.
  defp default_step_key_slug([]), do: "zai_standard"
  defp default_step_key_slug([key | _]), do: key.provider_slug

  # The step form is driven by a provider-KEY slug (same list the Providers
  # page shows); the adapter slug and plan type are derived from it.
  defp assign_step_key_slug(socket, key_slug) do
    socket
    |> assign(:step_key_slug, key_slug)
    |> assign(:step_provider, Registry.adapter_provider(key_slug))
  end

  defp step_key_slug_for(step, provider_keys) do
    assigned = assigned_key(provider_keys, step)

    if assigned,
      do: assigned.provider_slug,
      else: Registry.to_key_slug(step.provider, step.plan_type || "standard")
  end

  defp step_slug_options do
    Registry.provider_slugs()
    |> Enum.reject(&(&1 == "test_provider"))
  end

  defp save_step(socket, attrs) do
    editing = socket.assigns.editing_step
    steps = socket.assigns.steps_list

    step =
      editing ||
        %RoutingStep{
          id: Ecto.UUID.generate(),
          router_id: socket.assigns.router.id,
          position: length(steps)
        }

    changeset =
      step |> RoutingStep.changeset(attrs) |> Ecto.Changeset.validate_length(:model, max: 255)

    case Ecto.Changeset.apply_action(changeset, :validate) do
      {:ok, updated} ->
        proposed =
          if editing,
            do: Enum.map(steps, &if(&1.id == updated.id, do: updated, else: &1)),
            else: steps ++ [updated]

        {:noreply,
         socket |> stage(proposed) |> push_patch(to: ~p"/routers/#{socket.assigns.router}")}

      {:error, changeset} ->
        {field, {message, _}} = hd(changeset.errors)
        {:noreply, put_flash(socket, :error, "Check #{field} — #{message}")}
    end
  end

  defp connections(keys, slug), do: Enum.filter(keys, &(&1.provider_slug == slug))

  defp step_form_attrs(params, assigns) do
    slug = Map.get(params, "key_slug", assigns.step_key_slug)
    keys = connections(assigns.provider_keys, slug)
    id = params["provider_key_id"]

    if slug in step_slug_options() and
         ((keys == [] and id in [nil, ""]) or Enum.any?(keys, &(&1.id == id))) do
      attrs =
        params
        |> Map.take(~w(model reasoning_effort temperature max_tokens thinking_enabled))
        |> Map.merge(%{
          "provider" => Registry.adapter_provider(slug),
          "plan_type" => plan_type_for_slug(slug),
          "provider_key_id" => if(keys != [], do: id)
        })

      {:ok, attrs}
    else
      :error
    end
  end

  attr :router, :map, required: true
  attr :provider_keys, :list, required: true
  attr :steps, :list, required: true
  attr :has_served_request, :boolean, required: true

  defp router_setup(assigns) do
    unassigned = Enum.find(assigns.steps, &is_nil(assigned_key(assigns.provider_keys, &1)))

    milestones = [
      {:provider, "Provider key", assigns.provider_keys != []},
      {:routing, "Routing step", assigns.steps != []},
      {:assignment, "Keys assigned", assigns.steps != [] and is_nil(unassigned)},
      {:request, "First response", assigns.has_served_request}
    ]

    next_step = Enum.find_value(milestones, fn {step, _, complete} -> !complete && step end)

    assigns =
      assigns
      |> assign(:milestones, milestones)
      |> assign(:complete_count, Enum.count(milestones, &elem(&1, 2)))
      |> assign(:next_step, next_step)
      |> assign(:unassigned, unassigned)

    ~H"""
    <section
      :if={@next_step}
      id="setup-checklist"
      aria-labelledby="setup-heading"
      class="card-bordered mb-6"
    >
      <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-3">
        <div>
          <h2 id="setup-heading" class="text-lg font-semibold tracking-tight">
            {if @has_served_request,
              do: "Complete your routing setup",
              else: "Send your first request through DodoRouter"}
          </h2>
          <p class="mt-0.5 text-sm text-base-content/65">{@complete_count} of 4 complete</p>
          <p class="mt-1 text-sm text-base-content/70">
            {case @next_step do
              :provider ->
                "Your app calls DodoRouter with an application key. A separate provider key connects DodoRouter to your model."

              :routing ->
                "Choose your primary model and review the provider key that will be billed."

              :assignment ->
                "Each model needs a matching provider key. Review your draft before applying it."

              :request ->
                "Run the example in your terminal with your application key. Your provider may charge for this request."
            end}
          </p>
        </div>

        <%= case @next_step do %>
          <% :provider -> %>
            <.link
              id="setup-action"
              navigate={setup_providers_path(@router, @unassigned)}
              class="btn btn-primary"
            >
              Add a provider key
            </.link>
          <% :routing -> %>
            <.link id="setup-action" patch={~p"/routers/#{@router}/routing"} class="btn btn-primary">
              Add a routing step
            </.link>
          <% :assignment -> %>
            <%= if matching_keys(@provider_keys, @unassigned) == [] do %>
              <.link
                id="setup-action"
                navigate={setup_providers_path(@router, @unassigned)}
                class="btn btn-primary"
              >
                Add a key for {@unassigned.provider}
              </.link>
            <% else %>
              <a id="setup-action" href={"#step-key-#{@unassigned.id}"} class="btn btn-primary">
                Assign a key to step {@unassigned.position + 1}
              </a>
            <% end %>
          <% :request -> %>
            <a id="setup-action" href="#connect" phx-click="open_connect" class="btn btn-primary">
              Open request example
            </a>
        <% end %>
      </div>

      <ol aria-label="Setup progress" class="mt-5 grid grid-cols-2 gap-3 sm:grid-cols-4">
        <li
          :for={{step, label, complete} <- @milestones}
          id={"setup-#{step}"}
          aria-current={step == @next_step && "step"}
          class={[
            "flex items-center gap-1.5 border-t-2 pt-2 text-xs",
            complete && "border-success/60 text-base-content/75",
            step == @next_step && "border-primary font-semibold text-base-content",
            !complete && step != @next_step && "border-base-300 text-base-content/60"
          ]}
        >
          <.icon :if={complete} name="hero-check" class="size-3.5 shrink-0 text-success" />
          <span :if={complete} class="sr-only">Complete</span>
          {label}
        </li>
      </ol>
    </section>
    """
  end

  defp setup_providers_path(router, step) do
    params = [return_to: ~p"/routers/#{router}"]

    params =
      if step,
        do:
          Keyword.put(
            params,
            :provider,
            Registry.to_key_slug(step.provider, step.plan_type || "standard")
          ),
        else: params

    ~p"/providers?#{params}"
  end

  # A chain where step 1 serves 100% and one where step 1 500s every
  # request used to render identically — this is the ambient-awareness fix
  # (dodo_router-f6v.6): share of served requests plus an error-rate pill,
  # for the same 24h window as the page's other stat cards. A step absent
  # from `traffic` (no attempts at all in the window) is dimmed rather than
  # shown as "0%" — that's a distinct, worse signal (dead or unreachable
  # step) from "reached but never served".
  attr :step, :map, required: true
  attr :traffic, :map, default: nil
  attr :total_served, :integer, required: true

  defp step_traffic_indicator(assigns) do
    ~H"""
    <div
      :if={@traffic}
      class="mt-1.5 flex items-center gap-2 text-xs"
      data-step-share={"#{step_share_pct(@traffic, @total_served)}%"}
      data-step-errors={@traffic.errors}
    >
      <span class="font-medium text-base-content/70">
        {step_share_pct(@traffic, @total_served)}% of traffic
      </span>
      <span
        :if={@traffic.errors > 0}
        class="px-1.5 py-0.5 rounded-full bg-error/15 text-error font-medium"
        title={"#{@traffic.errors} error#{if @traffic.errors == 1, do: "", else: "s"} in the last 24h"}
      >
        {@traffic.errors} error{if @traffic.errors == 1, do: "", else: "s"}
      </span>
    </div>
    <div
      :if={!@traffic}
      class="mt-1.5 text-xs text-base-content/30"
      data-step-share="0%"
    >
      no traffic in 24h
    </div>
    """
  end

  defp step_share_pct(_traffic, 0), do: 0
  defp step_share_pct(%{served: served}, total_served), do: round(served / total_served * 100)

  defp step_traffic_total(step_traffic) do
    step_traffic
    |> Map.values()
    |> Enum.map(& &1.served)
    |> Enum.sum()
  end

  # Synced model catalog first, adapter's built-in list as fallback/extras.
  defp model_options(provider) do
    # The adapter's hardcoded list is a fallback for a provider with no
    # catalog, not an addition to one that has been synced.
    provider
    |> normalize_models_provider()
    |> Models.offerable_model_ids(Registry.available_models(provider))
    |> Enum.reject(&RoutingStep.live_transport_warning(provider, &1))
    |> Enum.uniq()
  end

  defp normalize_models_provider("openai-codex"), do: "openai"
  defp normalize_models_provider(slug), do: slug

  defp selected_key_problem(provider_keys, step) do
    case Enum.find(provider_keys, &(&1.id == step.provider_key_id)) do
      %{status: "invalid"} ->
        "This key is failing authentication — requests through it will fail."

      %{status: "quota_exceeded"} ->
        "This key is out of credits or quota."

      _ ->
        nil
    end
  end

  defp assigned_key(_keys, %{provider_key_id: nil}), do: nil

  defp assigned_key(keys, step) do
    Enum.find(matching_keys(keys, step), &(&1.id == step.provider_key_id))
  end
end
