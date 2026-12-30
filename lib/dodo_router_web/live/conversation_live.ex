defmodule DodoRouterWeb.ConversationLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Activity, Providers}
  alias DodoRouter.Traces.{Continuity, Experiment, MemoryReview, Timeline, VoiceReplay}

  @impl true
  def mount(%{"session_id" => _} = params, _, socket) do
    scope = socket.assigns.current_scope

    case DodoRouter.Applications.resolve(scope, params) do
      :error ->
        {:ok,
         socket
         |> put_flash(:error, "Application unavailable.")
         |> redirect(to: ~p"/applications")}

      {:ok, app, routers} ->
        open(
          assign(socket, client_app: app, app_params: DodoRouter.Applications.params(app)),
          params,
          routers
        )
    end
  end

  defp open(socket, params, routers) do
    scope = socket.assigns.current_scope

    id = params["session_id"]

    ids = Enum.map(routers, & &1.id)

    if connected?(socket) do
      for rid <- ids,
          topic <- ["router:#{rid}:logs", "router:#{rid}:traces", Activity.voice_topic(rid)] do
        Phoenix.PubSub.subscribe(DodoRouter.PubSub, topic)
      end
    end

    socket = assign(socket, session_id: id, router_ids: ids, voice: voice(ids, id))

    case Timeline.fetch(scope, id, router_ids: ids) do
      {:error, _} when not is_nil(socket.assigns.voice) ->
        {:ok,
         assign(socket,
           waiting: params,
           page_title: "Live conversation",
           directory: directory(params),
           router_by_slug: Map.new(routers, &{&1.slug, &1.id})
         )}

      {:error, message} ->
        {:ok, socket |> put_flash(:error, message) |> redirect(to: ~p"/conversations")}

      {:ok, trace} ->
        {:ok,
         ready(assign(socket, router_by_slug: Map.new(routers, &{&1.slug, &1.id})), params, trace)}
    end
  end

  defp voice(ids, id), do: Enum.find(Activity.connected_voice(ids), &(&1.session_id == id))

  defp ready(socket, params, trace) do
    scope = socket.assigns.current_scope
    id = socket.assigns.session_id
    connections = Providers.list_model_keys(scope.user)

    keys =
      connections
      |> Enum.map(&{"#{&1.label} · #{&1.provider_slug}", &1.id})

    turn_keys =
      for provider <- ~w(google openai openai-codex),
          key <- connections,
          key.provider_slug == provider do
        label =
          Map.fetch!(
            %{"google" => "Google", "openai" => "OpenAI", "openai-codex" => "OpenAI Codex"},
            provider
          )

        {"#{label} · #{key.label}", key.id}
      end

    filters =
      for {key, value} <-
            Map.take(
              params,
              ~w(application_id q page filter previews focus request_id router_id first last)
            ),
          is_binary(value),
          into: %{},
          do: {key, value}

    socket =
      assign(socket,
        turn_keys: turn_keys,
        openai_ids:
          for(key <- connections, key.provider_slug in ~w(openai openai-codex), do: key.id),
        page_title: "Conversation timeline",
        session_id: id,
        directory: directory(filters),
        investigation?: investigation?(filters),
        investigation_params: filters,
        heading: heading(scope, trace, params),
        waiting: nil,
        keys: keys,
        voice_keys: for(k <- connections, k.provider_slug == "google", do: {k.label, k.id}),
        voice_form: to_form(%{"model" => "gemini-3.8-live"}, as: :voice),
        turn_open: false,
        memory_models: [],
        memory_form: nil,
        memory_quote: nil,
        memory_busy: false,
        memory_error: nil,
        session_run: nil,
        session_result: nil,
        session_error: nil,
        session_form: to_form(%{}, as: :session_replay),
        voice_run: nil,
        voice_result: nil,
        voice_error: nil,
        turn_form: nil,
        changed: false,
        running: false,
        focus: if(params["focus"] == "interruptions", do: "interruptions"),
        fork_at: nil,
        fork_open: false,
        result: nil,
        form: to_form(%{"log_ids" => []}, as: :fork)
      )

    present(socket, trace)
  end

  defp investigation?(params),
    do: Enum.all?(~w(application_id router_id first last), &Map.has_key?(params, &1))

  defp directory(params) do
    if investigation?(params) do
      filters = Map.take(params, ~w(router_id first last page))
      ~p"/applications/#{params["application_id"]}?#{filters}" <> "#investigation"
    else
      conversation_directory(params)
    end
  end

  defp conversation_directory(params) do
    filters = Map.take(params, ~w(q page filter previews router_id))

    filters =
      if params["focus"] == "interruptions",
        do: Map.put(filters, "filter", "interruptions"),
        else: filters

    if id = params["application_id"],
      do: ~p"/applications/#{id}/conversations?#{filters}",
      else: ~p"/conversations?#{filters}"
  end

  defp heading(scope, trace, params) do
    preview =
      if !params["application_id"] and is_nil(trace.name) and params["previews"] != "off" do
        DodoRouter.Logs.SessionInsights.conversation_previews(scope, [trace.session_id])[
          trace.session_id
        ]
      end

    trace.name || (preview && String.slice(preview, 0, 85)) || trace.session_id
  end

  defp present(socket, t) do
    choices =
      for e <- t.events,
          e.name == "request",
          not Map.has_key?(e, :event_id),
          e.attributes["call_type"] not in ["realtime", "speech"] do
        %{id: e.log_id, offset: e.offset_ms, model: e.label, router: e.router}
      end

    mic = Enum.find(t.events, &(&1.name == "audio.input" and &1[:audio_url]))

    turns = voice_turns(t.events)
    selected = socket.assigns.turn_form && socket.assigns.turn_form[:log_id].value

    turn_form =
      if Enum.any?(turns, &(&1.log_id == selected)) do
        socket.assigns.turn_form
      else
        case turns do
          [] ->
            nil

          [first | _] ->
            key =
              case socket.assigns.turn_keys do
                [{_, id} | _] -> id
                [] -> nil
              end

            model = if key in socket.assigns.openai_ids, do: "gpt-realtime-2.1", else: first.model

            to_form(%{"log_id" => first.log_id, "model" => model, "provider_key_id" => key},
              as: :turn
            )
        end
      end

    report =
      case Continuity.fetch(socket.assigns.current_scope, socket.assigns.router_ids, t.session_id) do
        {:ok, value} -> value
        _ -> nil
      end

    socket = load_reviews(socket)

    assign(socket,
      memory_report: report,
      attempts:
        DodoRouterWeb.RequestEvidence.attempts(
          socket.assigns.current_scope,
          socket.assigns.router_ids,
          t
        ),
      wait:
        DodoRouterWeb.WaitBreakdown.build(t, socket.assigns.investigation_params["request_id"]),
      voice_turns: turns,
      turn_form: turn_form,
      trace: %{
        t
        | events: Enum.map(t.events, &Map.put(&1, :interruption, Timeline.interruption?(&1)))
      },
      choices: choices,
      changed: false,
      microphone: mic,
      voice_router: mic && socket.assigns.router_by_slug[mic.router]
    )
  end

  defp voice_turns(events) do
    models =
      for %{
            name: "request",
            log_id: id,
            attributes: %{"provider" => "google", "call_type" => "realtime"}
          } = e <-
            events,
          not Map.has_key?(e, :event_id),
          into: %{},
          do: {id, e.label}

    transcripts =
      events
      |> Enum.filter(&(&1.name == "input_transcript" and not Map.has_key?(&1, :event_id)))
      |> Enum.group_by(& &1.log_id, & &1.label)

    for %{name: "audio.input", status: "saved", audio_url: _, log_id: id} = e <- events,
        model = models[id] do
      prompt =
        case Map.get(transcripts, id, []) do
          [] -> "Microphone · #{seconds(e.duration_ms)}"
          chunks -> chunks |> Enum.join("") |> String.slice(0, 96)
        end

      %{log_id: id, model: model, label: "#{timecode(e.offset_ms)} · #{prompt} · #{e.router}"}
    end
  end

  @impl true
  def handle_info({:poll_session, id}, %{assigns: %{session_run: id} = a} = socket) do
    case VoiceReplay.get(a.current_scope, a.router_ids, id) do
      {:ok, %{status: "running"}} ->
        Process.send_after(self(), {:poll_session, id}, 1000)
        {:noreply, socket}

      {:ok, %{status: "completed"} = result} ->
        {:noreply, assign(socket, session_run: nil, session_result: result)}

      {:ok, result} ->
        {:noreply, assign(socket, session_run: nil, session_error: result.error)}

      {:error, msg} ->
        {:noreply, assign(socket, session_run: nil, session_error: msg)}
    end
  end

  def handle_info({:poll_voice, id}, %{assigns: %{voice_run: id}} = socket) when is_binary(id) do
    case VoiceReplay.get(socket.assigns.current_scope, socket.assigns.router_ids, id) do
      {:ok, %{status: status}} when status in ["running", "waiting_for_tools"] ->
        Process.send_after(self(), {:poll_voice, id}, 1000)
        {:noreply, socket}

      {:ok, result} ->
        {:noreply,
         assign(socket, voice_run: nil, voice_result: result, voice_error: result[:error])}

      {:error, reason} ->
        {:noreply, assign(socket, voice_run: nil, voice_error: reason)}
    end
  end

  def handle_info({:voice_changed, id}, %{assigns: %{session_id: id}} = socket) do
    {:noreply, assign(socket, voice: voice(socket.assigns.router_ids, id))}
  end

  def handle_info({:trace_events, id}, socket), do: changed(socket, id)
  def handle_info({:log_created, %{session_id: id}}, socket), do: changed(socket, id)
  def handle_info(_, socket), do: {:noreply, socket}

  defp changed(%{assigns: %{session_id: id, waiting: params} = a} = socket, id)
       when is_map(params) do
    case Timeline.fetch(a.current_scope, id, router_ids: a.router_ids) do
      {:ok, trace} -> {:noreply, ready(socket, params, trace)}
      _ -> {:noreply, socket}
    end
  end

  defp changed(socket, id) do
    if id == socket.assigns.session_id,
      do: {:noreply, assign(socket, changed: true)},
      else: {:noreply, socket}
  end

  defp load_reviews(socket) do
    a = socket.assigns
    reviews = MemoryReview.list(a.current_scope, a.router_ids, a.session_id)
    socket |> assign(has_reviews: reviews != []) |> stream(:memory_reviews, reviews, reset: true)
  end

  @impl true
  def handle_event("open_memory", _, socket) do
    params = %{
      "criteria" =>
        "Was the earlier information relevant to the question? Did the answer contradict it?",
      "budget_usd" => "0.05"
    }

    {:noreply, assign(socket, memory_form: to_form(params, as: :judge))}
  end

  def handle_event("memory_connection", %{"judge" => %{"provider_key_id" => id}}, socket) do
    models =
      with true <- Enum.any?(socket.assigns.keys, &(elem(&1, 1) == id)),
           %{} = key <- Providers.get_provider_key(socket.assigns.current_scope.user, id) do
        provider = DodoRouter.Proxy.Adapter.Registry.adapter_provider(key.provider_slug)

        for m <- DodoRouter.Models.offerable_models(provider),
            m.input_price_per_million && m.output_price_per_million,
            do: m.model_id
      else
        _ -> []
      end

    {:noreply, assign(socket, memory_models: models)}
  end

  def handle_event("edit_memory", _, socket), do: {:noreply, assign(socket, memory_quote: nil)}

  def handle_event("preview_memory", %{"judge" => params}, socket) when is_map(params) do
    a = socket.assigns

    fields =
      Map.take(params, ~w(provider_key_id model budget_usd history question answer criteria))
      |> Map.filter(fn {_, v} -> is_binary(v) end)

    budget =
      case is_binary(fields["budget_usd"]) && Float.parse(fields["budget_usd"]) do
        {value, ""} -> value
        _ -> nil
      end

    args = Map.merge(fields, %{"budget_usd" => budget, "session_id" => a.session_id})
    socket = assign(socket, memory_form: to_form(fields, as: :judge), memory_quote: nil)

    case MemoryReview.preview(a.current_scope, a.router_ids, args) do
      {:ok, quote} -> {:noreply, assign(socket, memory_quote: quote, memory_error: nil)}
      {:error, msg} -> {:noreply, assign(socket, memory_error: msg)}
    end
  end

  def handle_event(
        "run_memory",
        _,
        %{assigns: %{memory_busy: false, memory_quote: %{} = quote} = a} = socket
      ) do
    args =
      Map.merge(a.memory_form.params, %{
        "budget_usd" => quote.budget_usd,
        "preview_id" => quote.preview_id,
        "confirm_paid" => true,
        "session_id" => a.session_id
      })

    scope = a.current_scope
    ids = a.router_ids

    {:noreply,
     socket
     |> assign(memory_busy: true, memory_error: nil)
     |> start_async(:memory, fn -> MemoryReview.run(scope, ids, args) end)}
  end

  def handle_event("run_memory", _, socket), do: {:noreply, socket}

  def handle_event("rate_memory", %{"id" => id, "choice" => choice}, socket) do
    a = socket.assigns

    case MemoryReview.review(a.current_scope, a.router_ids, a.session_id, id, choice) do
      {:ok, _} -> {:noreply, load_reviews(socket)}
      {:error, msg} -> {:noreply, assign(socket, memory_error: msg)}
    end
  end

  def handle_event("configure_turn", %{"turn" => params}, %{assigns: %{voice_run: nil}} = socket)
      when is_map(params) do
    %{turn_form: form, voice_turns: turns} = socket.assigns

    with %{} = previous <- Enum.find(turns, &(&1.log_id == form[:log_id].value)),
         %{} = selected <- Enum.find(turns, &(&1.log_id == params["log_id"])) do
      openai = socket.assigns.openai_ids

      params =
        cond do
          params["provider_key_id"] in openai and form[:provider_key_id].value not in openai ->
            params |> Map.drop(~w(thinking_level setup)) |> Map.put("model", "gpt-realtime-2.1")

          params["provider_key_id"] not in openai and form[:provider_key_id].value in openai ->
            params |> Map.delete("voice") |> Map.put("model", selected.model)

          previous != selected and params["model"] == previous.model ->
            Map.put(params, "model", selected.model)

          true ->
            params
        end

      {:noreply,
       assign(socket,
         turn_form: to_form(params, as: :turn),
         turn_open: true,
         voice_error: nil,
         voice_result: nil
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("configure_turn", _, socket), do: {:noreply, socket}

  def handle_event(
        "replay_session",
        %{"session_replay" => params},
        %{assigns: %{session_run: nil} = a} = socket
      )
      when is_map(params) do
    args =
      Map.take(params, ~w(provider_key_id model))
      |> Map.merge(%{"session_id" => a.session_id, "tool_mode" => "disabled"})

    socket =
      assign(socket,
        session_form: to_form(params, as: :session_replay),
        session_result: nil,
        session_error: nil
      )

    case VoiceReplay.start_session(a.current_scope, a.router_ids, args) do
      {:ok, %{replay_id: id}} ->
        Process.send_after(self(), {:poll_session, id}, 500)
        {:noreply, assign(socket, session_run: id)}

      {:error, msg} ->
        {:noreply, assign(socket, session_error: msg)}
    end
  end

  def handle_event("replay_session", _, socket), do: {:noreply, socket}

  def handle_event("replay_turn", %{"turn" => params}, %{assigns: %{voice_run: nil}} = socket)
      when is_map(params) do
    %{current_scope: scope, session_id: session, router_ids: ids, voice_turns: turns} =
      socket.assigns

    socket =
      assign(socket, turn_form: to_form(params, as: :turn), voice_result: nil, voice_error: nil)

    with true <- Enum.any?(turns, &(&1.log_id == params["log_id"])),
         true <- params["tool_mode"] in ["recorded", "disabled"],
         {:ok, setup} <- turn_setup(params["setup"]),
         args =
           params
           |> Map.take(
             ~w(log_id model provider_key_id thinking_level tool_mode system_prompt voice)
           )
           |> Map.reject(fn {_, v} -> v == "" end)
           |> Map.merge(%{"session_id" => session, "setup" => setup}),
         {:ok, %{replay_id: id}} <- VoiceReplay.start(scope, ids, args) do
      Process.send_after(self(), {:poll_voice, id}, 500)
      {:noreply, assign(socket, voice_run: id)}
    else
      false ->
        {:noreply, assign(socket, voice_error: "Choose a saved microphone turn and a tool mode.")}

      {:error, message} ->
        {:noreply, assign(socket, voice_error: message)}
    end
  end

  def handle_event("replay_turn", _, socket), do: {:noreply, socket}

  def handle_event("fork_here", %{"ms" => ms}, %{assigns: %{running: false}} = socket)
      when is_integer(ms) and ms >= 0 do
    selected =
      socket.assigns.choices
      |> Enum.filter(&(&1.offset >= ms))
      |> Enum.take(10)
      |> Enum.map(& &1.id)

    params = Map.merge(socket.assigns.form.params, %{"log_ids" => selected, "mode" => "stateful"})

    {:noreply,
     assign(socket,
       form: to_form(params, as: :fork),
       fork_open: true,
       fork_at: if(selected == [], do: ms)
     )}
  end

  def handle_event("fork_here", _, socket), do: {:noreply, socket}

  def handle_event("configure_fork", %{"fork" => params}, %{assigns: %{running: false}} = socket)
      when is_map(params) do
    selected = if is_list(params["log_ids"]), do: Enum.take(params["log_ids"], 10), else: []

    {:noreply,
     assign(socket,
       form: to_form(Map.put(params, "log_ids", selected), as: :fork),
       fork_open: true,
       fork_at: nil
     )}
  end

  def handle_event("configure_fork", _, socket), do: {:noreply, socket}

  def handle_event("refresh", _, socket) do
    case Timeline.fetch(socket.assigns.current_scope, socket.assigns.session_id,
           router_ids: socket.assigns.router_ids
         ) do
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
     |> assign(running: true, result: nil, fork_open: true, form: to_form(params, as: :fork))
     |> start_async(:fork, fn ->
       Experiment.run(scope, id, params["log_ids"] || [], target, ids)
     end)}
  end

  def handle_event("fork", _, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:memory, outcome, socket) do
    socket = assign(socket, memory_busy: false, memory_quote: nil)

    socket =
      case outcome do
        {:ok, {:ok, _}} -> assign(socket, memory_form: nil)
        {:ok, {:error, msg}} -> assign(socket, memory_error: msg)
        _ -> assign(socket, memory_error: "Review interrupted. Check usage before retrying.")
      end

    {:noreply, load_reviews(socket)}
  end

  def handle_async(:fork, {:ok, {:ok, result}}, socket),
    do: {:noreply, assign(socket, running: false, result: result, fork_open: false)}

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

  defp turn_setup(value) when value in [nil, ""], do: {:ok, %{}}

  defp turn_setup(value) do
    case is_binary(value) && Jason.decode(value) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, "Enter a JSON object for Gemini setup or leave it blank."}
    end
  end

  defp timecode(ms) do
    minutes = Integer.to_string(div(ms, 60_000)) |> String.pad_leading(2, "0")
    seconds = Integer.to_string(rem(div(ms, 1000), 60)) |> String.pad_leading(2, "0")
    fraction = Integer.to_string(rem(ms, 1000)) |> String.pad_leading(3, "0")
    "#{minutes}:#{seconds}.#{fraction}"
  end

  defp seconds(nil), do: "—"
  defp seconds(ms) when ms > 0 and ms < 1000, do: "#{ms} ms"
  defp seconds(ms) when ms >= 60_000, do: "#{div(ms, 60_000)}m #{div(rem(ms, 60_000), 1000)}s"
  defp seconds(ms), do: "#{Float.round(ms / 1000, 2)}s"
  defp price(nil), do: "—"
  defp price(cost), do: format_usd(cost)

  defp component_price(nil), do: "Unavailable"
  defp component_price(n) when n > 0 and n < 0.0001, do: "<$0.0001"
  defp component_price(n), do: "$" <> :erlang.float_to_binary(n, decimals: 4)

  defp session_cost(%{summary: %{gpt_live: live}} = assigns) do
    assigns = assign(assigns, :live, live)

    ~H"""
    <section id="session-cost" class="rounded-xl border border-base-300 bg-base-100 px-4 py-3 text-sm">
      <div class="flex flex-wrap items-center gap-x-6 gap-y-3 tabular-nums">
        <div>
          <div class="flex items-center gap-2 text-xs text-base-content/65">
            {if @summary.unpriced_requests > 0 or @truncated,
              do: "Partial estimate",
              else: "Estimated session cost"}
            <span :if={@live.provisional} class="badge badge-sm badge-soft badge-warning">
              Provisional
            </span>
          </div>
          <strong class="text-xl font-semibold tracking-tight">
            {if @summary.cost_usd, do: price(@summary.cost_usd), else: "Awaiting usage"}
          </strong>
        </div>
        <div class="border-l border-base-300 pl-4">
          <p class="text-xs text-base-content/65">
            GPT-Live · {seconds(round(@live.seconds * 1000))} connected
          </p>
          <span class="font-medium">{component_price(@live.audio_usd)}</span>
        </div>
        <div :if={@live.backends != []} class="min-w-0 border-l border-base-300 pl-4">
          <p class="break-all text-xs text-base-content/65">
            {Enum.join(@live.backends, ", ")} · {@live.input_tokens} in / {@live.output_tokens} out tokens
          </p>
          <span class="font-medium">{component_price(@live.delegation_usd)}</span>
          <span :if={@live.delegation_incomplete && @live.delegation_usd}> known</span>
        </div>
        <div :if={@live.other_usd} class="border-l border-base-300 pl-4">
          <p class="text-xs text-base-content/65">Other requests</p>
          <span class="font-medium">{component_price(@live.other_usd)}</span>
        </div>
      </div>
      <p :if={@live.delegation_incomplete} class="mt-2 text-xs text-base-content/70">
        Some tool usage or pricing is missing. The estimate includes connected time and any priced tokens.
      </p>
      <p :if={@live.provisional} class="mt-2 text-xs text-base-content/70">
        Based on usage reported so far. OpenAI hasn’t confirmed the final duration for every connection.
      </p>
    </section>
    """
  end

  defp session_cost(assigns), do: ~H""

  @impl true
  def render(%{waiting: params} = assigns) when is_map(params) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <.link navigate={@directory} class="text-primary">← Conversations</.link>
      <section id="waiting-for-turn" class="mt-6 rounded-2xl border border-base-300 bg-base-100 p-8">
        <h1 class="text-2xl font-semibold break-all">{@session_id}</h1>
        <%= if @voice do %>
          <p class="my-3 flex items-center gap-2">
            <span class="size-2 rounded-full bg-emerald-500 motion-safe:animate-pulse" />
            Connected · {@voice.final_provider} / {@voice.final_model}
          </p>
          <p>The first saved turn or application event will appear here automatically.</p>
        <% else %>
          <p class="mt-3">Disconnected. No turns or events have been saved yet.</p>
        <% end %>
      </section>
    </Layouts.app>
    """
  end

  def render(assigns) do
    selected = List.wrap(assigns.form[:log_ids].value)
    timings = for choice <- assigns.choices, choice.id in selected, do: choice.offset

    too_wide =
      assigns.form[:mode].value != "stateful" and timings != [] and
        List.last(timings) - hd(timings) > 20_000

    assigns = assign(assigns, selected: selected, too_wide: too_wide)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="min-w-0 space-y-5">
        <.link
          navigate={@directory}
          id="conversation-back"
          class="inline-flex items-center gap-2 text-sm text-base-content/60 hover:text-primary"
        >
          <.icon name="hero-arrow-left" class="size-4" /> {if @client_app,
            do: @client_app.name <> " / "}{if @investigation?,
            do: "Investigation",
            else: "Conversations"}
        </.link>
        <header class="flex flex-wrap items-center justify-between gap-4">
          <div class="min-w-0">
            <h1 class="break-words text-2xl font-semibold tracking-tight">
              {@heading}
              <span :if={@voice} id="voice-connected" class="badge badge-success">
                Connected · {@voice.final_model}
              </span>
            </h1>
            <p class="mt-1 text-sm text-base-content/60">
              <.local_time id="trace-start" datetime={@trace.started_at} format="datetime" />
              · {Enum.join(@trace.routers, " · ")}
              <span :if={@heading != @session_id} class="font-mono text-xs break-all">
                · {@session_id}
              </span>
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <button :if={@changed} class="btn btn-sm btn-info" id="refresh-trace" phx-click="refresh">
              New activity · Refresh
            </button>
            <.link
              id="compare-conversations"
              navigate={
                ~p"/experiments?#{Map.merge(@app_params, %{"view" => "compare", "session_id" => @session_id})}"
              }
              class="btn btn-sm btn-ghost"
            >
              <.icon name="hero-arrows-right-left" class="size-4" /> Compare conversations
            </.link>
            <.link
              href={~p"/sessions/#{@session_id}/trace?#{@app_params}"}
              id="export-trace"
              class="btn btn-sm btn-outline"
              download="conversation.json"
            >
              <.icon name="hero-arrow-down-tray" class="size-4" /> Export trace
            </.link>
            <a
              :if={@choices != [] || @turn_form || (@microphone && !@trace.truncated)}
              href="#try-change"
              class="btn btn-sm btn-primary"
            >
              <.icon name="hero-beaker" class="size-4" /> Try a change
            </a>
          </div>
        </header>
        <div class="flex flex-wrap gap-x-7 gap-y-2 text-sm text-base-content/65">
          <span>
            <strong class="font-semibold tabular-nums text-base-content">
              {seconds(@trace.duration_ms)}
            </strong>
            duration
          </span>
          <span>
            <strong class="font-semibold tabular-nums text-base-content">
              {@trace.summary.requests}
            </strong>
            {if @trace.summary.requests == 1, do: "request", else: "requests"}
          </span>
          <span :if={!@wait && @trace.summary.first_playback_ms}>
            <strong class="font-semibold tabular-nums text-base-content">
              {seconds(@trace.summary.first_playback_ms)}
            </strong>
            to first app playback
          </span>
          <span :if={@trace.summary.cost_usd && !@trace.summary[:gpt_live]}>
            <strong class="font-semibold tabular-nums text-base-content">
              {price(@trace.summary.cost_usd)}
            </strong>
            known cost
          </span>
          <span :if={@trace.summary.unpriced_requests > 0}>
            {@trace.summary.unpriced_requests} unpriced
          </span>
          <span :if={@trace.summary.interruptions > 0} class="text-base-content">
            <span class="inline-block size-2 rounded-full bg-[#e74a42] mr-1"></span>
            {@trace.summary.interruptions} {if @trace.summary.interruptions == 1,
              do: "interruption or cancellation",
              else: "interruptions and cancellations"}
          </span>
        </div>
        <.session_cost summary={@trace.summary} truncated={@trace.truncated} />
        <div :if={@trace.truncated} class="alert alert-warning">
          This is a partial trace. Totals reflect only the loaded events.
        </div>
        <DodoRouterWeb.MemoryPanel.panel
          :if={@memory_report || @memory_form || @has_reviews}
          report={@memory_report}
          models={@memory_models}
          keys={@keys}
          form={@memory_form}
          quote={@memory_quote}
          busy={@memory_busy}
          error={@memory_error}
          reviews={@streams.memory_reviews}
        />
        <DodoRouterWeb.WaitBreakdown.panel
          :if={@wait}
          wait={@wait}
          params={@investigation_params}
          session_id={@session_id}
        />
        <div
          id="conversation-player"
          data-attempts={Jason.encode!(@attempts)}
          data-request-id={@investigation_params["request_id"]}
          phx-hook="ConversationTimeline"
          phx-update="ignore"
          data-fork={if @choices != [], do: "enabled"}
          data-focus={@focus}
          data-trace={Jason.encode!(@trace)}
        >
        </div>
        <button
          :if={!@memory_report && !@memory_form && !@has_reviews}
          id="memory-start"
          phx-click="open_memory"
          class="btn btn-sm btn-ghost"
        >
          <.icon name="hero-circle-stack" class="size-4" /> Investigate memory
        </button>
        <section
          id="try-change"
          class="scroll-mt-24 flex flex-wrap gap-3 items-center justify-between border-t border-base-300 pt-5"
        >
          <div>
            <h2 class="text-xl font-semibold">Try a change</h2>
            <p class="text-sm text-base-content/65">
              {if @choices != [] || @turn_form || (@microphone && !@trace.truncated),
                do: "Compare with the original conversation. Live routing stays unchanged.",
                else:
                  "No text requests or recorded microphone turns are available for this conversation."}
            </p>
          </div>
          <.link
            :if={@choices != []}
            id="compare-session"
            navigate={
              ~p"/experiments/pipelines/from-traffic?#{Map.put(@app_params, "session_id", @session_id)}"
            }
            class="btn btn-sm btn-primary"
          >
            <.icon name="hero-beaker" class="size-4" /> Compare writers and voices
          </.link>
        </section>
        <details
          :if={@choices != []}
          id="fork-panel"
          open={@fork_open}
          class="rounded-2xl border border-base-300 bg-base-100 p-5 open:border-primary/40"
        >
          <summary id="show-fork" class="cursor-pointer font-semibold">
            Replay text requests
            <span class="ml-2 text-sm font-normal text-base-content/65">
              Try a different model or prompt
            </span>
          </summary>
          <.form
            for={@form}
            id="trace-fork"
            phx-submit="fork"
            phx-change="configure_fork"
            class="mt-5"
          >
            <fieldset disabled={@running} class="min-w-0">
              <div class="grid gap-6 lg:grid-cols-2">
                <div class="min-w-0">
                  <div class="flex justify-between gap-2 mb-2 text-sm">
                    <h3 class="font-semibold">Text requests</h3>
                    <span class="text-primary tabular-nums">{length(@selected)} of 10 selected</span>
                  </div>
                  <p :if={@fork_at && @selected == []} class="text-sm text-base-content/70 mb-2">
                    No text requests start here or later. Choose an earlier request below.
                  </p>
                  <p
                    :if={@too_wide}
                    class="text-sm text-warning-content bg-warning/70 p-2 rounded-lg mb-2"
                  >
                    The requests span more than 20 seconds. Choose a shorter interval for independent replay.
                  </p>
                  <div class="max-h-56 overflow-auto rounded-xl border border-base-300 divide-y divide-base-200">
                    <label
                      :for={choice <- @choices}
                      class="flex items-center gap-3 py-2.5 px-3 cursor-pointer hover:bg-base-200/60 has-checked:bg-primary/5 has-disabled:opacity-50"
                    >
                      <input
                        type="checkbox"
                        name="fork[log_ids][]"
                        id={"fork-#{choice.id}"}
                        value={choice.id}
                        checked={choice.id in @selected}
                        disabled={length(@selected) >= 10 and choice.id not in @selected}
                        class="checkbox checkbox-sm checkbox-primary"
                      />
                      <span class="min-w-0 flex-1">
                        <span class="block truncate text-sm font-medium">{choice.model}</span>
                        <span class="block truncate text-xs text-base-content/65">
                          {choice.router}
                        </span>
                      </span>
                      <span class="font-mono text-xs tabular-nums">{timecode(choice.offset)}</span>
                    </label>
                  </div>
                  <div class="mt-3">
                    <.input
                      field={@form[:mode]}
                      type="select"
                      label="History"
                      options={[
                        {"Independent · recorded history", "independent"},
                        {"Stateful · new answers", "stateful"}
                      ]}
                    />
                    <p class="text-xs text-base-content/70">
                      {if @form[:mode].value == "stateful",
                        do:
                          "Select consecutive plain text turns. Each new answer feeds into the next request.",
                        else:
                          "Select requests that start within 20 seconds of each other. Each keeps its original history and relative start time."}
                    </p>
                  </div>
                </div>
                <div class="min-w-0">
                  <.input
                    field={@form[:name]}
                    label="Experiment name"
                    placeholder="Use model name"
                    maxlength="120"
                  />
                  <.link :if={@keys == []} class="text-primary text-sm" navigate={~p"/providers"}>
                    Connect a provider to run a comparison →
                  </.link>
                  <.input
                    field={@form[:key]}
                    type="select"
                    options={@keys}
                    prompt="Choose a provider key"
                    label="Provider"
                    required
                  />
                  <.input field={@form[:model]} label="Alternative model ID" required />
                  <.input
                    field={@form[:prompt]}
                    type="textarea"
                    label="Replacement system prompt (optional)"
                    placeholder="Keep the original instructions"
                  />
                </div>
              </div>
            </fieldset>
            <div class="flex flex-wrap items-center justify-between mt-5 pt-4 border-t border-base-200 gap-3">
              <p class="text-xs text-base-content/65" role="status">
                {if @running,
                  do: "Running the comparison. Keep this tab open.",
                  else:
                    "Your provider may charge for each selected request. Voice and application events stay recorded."}
              </p>
              <button
                type="submit"
                disabled={@running or @selected == [] or @too_wide or @keys == []}
                class="btn btn-primary btn-sm"
                data-confirm={"Send #{pluralize(length(@selected), "request")} to #{@form[:model].value || "the selected model"}? Provider charges may apply."}
              >
                <span :if={@running} class="loading loading-spinner loading-xs"></span>
                {if @running, do: "Replaying…", else: "Run paid comparison"}
              </button>
            </div>
          </.form>
        </details>
        <section
          :if={@result}
          id="fork-results"
          class="rounded-2xl border border-base-300 bg-base-100 p-5"
          aria-live="polite"
        >
          <div class="flex flex-wrap gap-3 items-center justify-between mb-4">
            <h2 class="font-semibold">Comparison saved</h2>
            <.link
              navigate={~p"/experiments/#{@result.experiment_id}?#{@app_params}"}
              class="link link-primary text-sm"
            >
              Open experiment →
            </.link>
          </div>
          <div class="grid grid-cols-2 gap-4 text-xs font-medium text-base-content/65">
            <span>Recorded</span><span>Recomputed</span>
          </div>
          <div
            :for={c <- @result.comparisons}
            class="grid grid-cols-2 gap-4 border-b border-base-200 last:border-0 py-3 text-sm"
          >
            <.link navigate={~p"/logs/#{c.original_id}"} class="text-primary break-words">
              {c.original_model}
              <span class="block text-base-content/70">
                {c.original_status} · {seconds(c.original_latency_ms)} · {price(c.original_cost_usd)}
              </span>
            </.link>
            <div class="min-w-0">
              <.link
                :if={c.replay_id}
                navigate={~p"/logs/#{c.replay_id}"}
                class="text-primary break-words"
              >
                {c.replay_model}
                <span class="block text-base-content/70">
                  {c.replay_status} · {seconds(c.replay_latency_ms)} · {price(c.replay_cost_usd)}
                </span>
              </.link>
              <span :if={c.error} class="text-error">{c.error}</span>
              <span
                :if={
                  is_nil(c.error) and c.replay_status in ["success", "fallback"] and
                    c.original_status in ["success", "fallback"] and is_integer(c.original_latency_ms) and
                    is_integer(c.replay_latency_ms)
                }
                class="text-xs font-semibold tabular-nums"
              >
                {cond do
                  c.original_latency_ms > c.replay_latency_ms ->
                    "#{seconds(c.original_latency_ms - c.replay_latency_ms)} faster"

                  c.original_latency_ms < c.replay_latency_ms ->
                    "#{seconds(c.replay_latency_ms - c.original_latency_ms)} slower"

                  true ->
                    "Same latency"
                end}
              </span>
            </div>
          </div>
        </section>
        <details
          :if={@turn_form}
          id="voice-turn-panel"
          open={@turn_open or @voice_run != nil or @voice_result != nil or @voice_error != nil}
          class="rounded-2xl bg-base-100 border border-base-300 p-5 open:border-primary/40"
        >
          <summary class="cursor-pointer font-semibold">
            Replay one voice turn
            <span class="ml-2 text-xs font-normal text-base-content/60">
              {length(@voice_turns)} available
            </span>
          </summary>
          <p class="mt-2 mb-4 text-sm text-base-content/70">
            Send one saved question with the preceding conversation reconstructed from available transcripts. Later turns stay out of the replay.
          </p>
          <p :if={@turn_keys == []}>Connect Google, OpenAI or OpenAI Codex to replay a turn.</p>
          <.form
            :if={@turn_keys != []}
            for={@turn_form}
            phx-change="configure_turn"
            phx-submit="replay_turn"
            id="voice-turn-form"
          >
            <fieldset disabled={@voice_run != nil} class="grid gap-x-4 gap-y-2 sm:grid-cols-2 min-w-0">
              <div class="sm:col-span-2 min-w-0">
                <.input
                  field={@turn_form[:log_id]}
                  type="select"
                  label="Recorded question"
                  options={Enum.map(@voice_turns, &{&1.label, &1.log_id})}
                  required
                />
                <audio
                  :if={Enum.any?(@voice_turns, &(&1.log_id == @turn_form[:log_id].value))}
                  id={"voice-question-#{@turn_form[:log_id].value}"}
                  aria-label="Recorded question"
                  class="h-9 w-full mt-2"
                  controls
                  preload="none"
                  src={~p"/logs/#{@turn_form[:log_id].value}/audio/input"}
                />
              </div>
              <.input
                field={@turn_form[:provider_key_id]}
                type="select"
                label="Replay destination"
                options={@turn_keys}
                required
              />
              <.input field={@turn_form[:model]} label="Target model ID" required />
              <.input
                :if={@turn_form[:provider_key_id].value in @openai_ids}
                field={@turn_form[:voice]}
                type="select"
                label="OpenAI voice"
                options={~w(marin cedar alloy ash ballad coral echo sage shimmer verse)}
              />
              <.input
                :if={@turn_form[:provider_key_id].value not in @openai_ids}
                field={@turn_form[:thinking_level]}
                type="select"
                label="Thinking level"
                options={[
                  {"Keep setup", ""},
                  {"Minimal", "minimal"},
                  {"Low", "low"},
                  {"Medium", "medium"},
                  {"High", "high"}
                ]}
              />
              <.input
                field={@turn_form[:tool_mode]}
                type="select"
                label="Tools"
                options={[{"Use recorded results", "recorded"}, {"Disable tools", "disabled"}]}
              />
              <div class="sm:col-span-2">
                <.input
                  type="textarea"
                  field={@turn_form[:system_prompt]}
                  label="System instructions"
                  rows="2"
                  placeholder="Keep the recorded instructions"
                />
                <details
                  :if={@turn_form[:provider_key_id].value not in @openai_ids}
                  class="mt-2 text-sm"
                  open={@voice_error != nil}
                >
                  <summary class="cursor-pointer font-medium">Advanced setup</summary>
                  <.input
                    type="textarea"
                    field={@turn_form[:setup]}
                    label="Gemini setup overrides (JSON)"
                    rows="3"
                    placeholder={~s({"generationConfig":{"temperature":0.5}})}
                  />
                </details>
              </div>
              <div class="mt-2 flex flex-wrap items-center gap-3 sm:col-span-2">
                <button
                  class="btn btn-primary btn-sm"
                  type="submit"
                  id="run-voice-turn"
                  phx-disable-with="Starting…"
                >
                  <span :if={@voice_run} class="loading loading-spinner loading-xs"></span>
                  {if @voice_run, do: "Replaying…", else: "Run paid replay"}
                </button>
                <span class="text-xs text-base-content/65">
                  <%= if @turn_form[:provider_key_id].value in @openai_ids do %>
                    Sends this recording, history, instructions and enabled functions to OpenAI. Gemini settings stay out of the request.
                  <% else %>
                    Google may charge for this turn.
                  <% end %>
                </span>
              </div>
            </fieldset>
          </.form>
          <p :if={@voice_error} id="voice-turn-error" role="alert" class="mt-3 text-sm text-error">
            {@voice_error}
          </p>
          <div
            :if={@voice_result}
            id="voice-turn-result"
            class="mt-4 rounded-xl bg-base-200 p-4 space-y-2 text-sm"
            role="status"
          >
            <div class="flex flex-wrap items-center gap-3 tabular-nums">
              <strong>Replay · {@voice_result.model} · {@voice_result.status}</strong>
              <span :if={@voice_result[:ttfb_ms]}>
                First audio · {seconds(@voice_result.ttfb_ms)}
              </span>
              <span :if={@voice_result[:latency_ms]}>
                Total · {seconds(@voice_result.latency_ms)}
              </span>
              <span>
                <%= if @voice_result[:provider_key_slug] == "openai-codex" do %>
                  Codex plan<span :if={@voice_result[:list_cost_usd]}> · {price(@voice_result.list_cost_usd)} at API rates</span>
                <% else %>
                  {if @voice_result[:cost_usd],
                    do: price(@voice_result.cost_usd),
                    else: "Cost unknown"}
                <% end %>
              </span>
              <.link
                :if={@voice_result[:log_id]}
                class="ml-auto link link-primary"
                navigate={~p"/logs/#{@voice_result.log_id}"}
              >
                Open replay log
              </.link>
            </div>
            <audio
              :if={@voice_result[:log_id] && @voice_result[:audio] in ["saved", "partial"]}
              aria-label="Replay answer"
              class="h-9 w-full"
              controls
              preload="none"
              src={~p"/logs/#{@voice_result.log_id}/audio/output"}
            />
            <p :if={@voice_result[:audio] == "partial"} class="text-xs">
              Only part of the answer was recorded.
            </p>
            <p :for={warning <- @voice_result[:warnings] || []} class="text-base-content/70">
              {warning}
            </p>
            <p class="break-words whitespace-pre-wrap">
              {get_in(@voice_result, [:transcript, "output"])}
            </p>
          </div>
        </details>
        <details
          :if={@microphone && !@trace.truncated}
          id="voice-session-panel"
          open={!!(@session_run || @session_error || @session_result)}
          class="rounded-2xl border border-base-300 bg-base-100 p-5"
        >
          <summary class="cursor-pointer font-semibold">Replay the whole conversation</summary>
          <p class="my-3 text-sm">
            Hear how a different model responds to the same pauses and interruptions.
            The provider receives the recorded microphone track and original instructions. It builds its own history with tools off.
            Use a complete 16 kHz recording from one listener and route, up to ten minutes.
          </p>
          <p :if={@turn_keys == []}>Add a Google or OpenAI connection to run a replay.</p>
          <.form
            :if={@turn_keys != []}
            for={@session_form}
            id="voice-session-form"
            phx-submit="replay_session"
          >
            <fieldset disabled={@session_run != nil} class="grid gap-3 sm:grid-cols-2">
              <.input
                type="select"
                field={@session_form[:provider_key_id]}
                label="Connection"
                options={@turn_keys}
                prompt="Choose a connection"
                required
              />
              <.input
                type="select"
                field={@session_form[:model]}
                label="Voice model"
                prompt="Choose a matching model"
                required
                options={
                  ~w(gemini-live-1 gemini-live-duplex-1 gemini-4-live gpt-realtime-2.1 gpt-live-1.2)
                }
              />
              <p class="text-sm sm:col-span-2">
                Provider charges apply. Duplex and GPT-Live bill connected time including silence. Production routing stays unchanged.
              </p>
              <button
                class="btn btn-primary"
                id="run-voice-session"
                type="submit"
                phx-disable-with="Starting…"
              >
                {if @session_run, do: "Replaying in real time…", else: "Run paid session replay"}
              </button>
            </fieldset>
          </.form>
          <p :if={@session_error} id="voice-session-error" class="mt-3 text-error" role="alert">
            {@session_error}
          </p>
          <div :if={@session_result} id="voice-session-result" class="mt-3 space-y-2 text-sm">
            <strong>{@session_result.model}</strong>
            <span :if={@session_result.ttfb_ms}>
              First audio · {seconds(@session_result.ttfb_ms)}
            </span>
            <p :if={@session_result.turn_status == "no_audio"}>
              No speech returned. Check the recorded microphone track before retrying.
            </p>
            <p :for={warning <- @session_result.warnings}>{warning}</p>
            <.link
              class="link link-primary"
              navigate={~p"/sessions/#{"voice-replay-" <> @session_result.replay_id}/timeline"}
            >
              Inspect replay and listen
            </.link>
          </div>
          <p class="mt-3 text-sm text-base-content/70">
            For live tools or simulated listener decisions, use <code>replay_voice_session</code>
            through MCP.
          </p>
        </details>
        <details
          :if={@microphone && !@trace.truncated}
          id="voice-trial"
          class="rounded-2xl bg-base-100 border border-base-300 p-5 open:border-primary/40"
        >
          <summary class="font-semibold cursor-pointer">Replay microphone with Gemini Live</summary>
          <p class="my-3 text-sm">
            Send saved microphone clips on their recorded schedule to one new Playground session. Only audio is sent. The comparison stays in this tab. Provider charges apply.
          </p>
          <p class="mb-4 text-sm text-base-content/75">
            Need your app’s searches and tools?
            <a
              class="link link-primary"
              href="https://www.dodorouter.com/docs/conversation-replay/#continuous-replay-with-live-tools"
            >
              Compare Gemini Live and GPT Realtime with the Elixir SDK
            </a>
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
              <div class="sm:col-span-2 space-y-3">
                <div class="flex flex-wrap items-center gap-3">
                  <button
                    id="review-voice-trial"
                    class="btn btn-primary btn-sm"
                    type="submit"
                    disabled
                  >
                    Run paid voice replay
                  </button>
                  <button type="button" class="btn btn-sm" data-stop hidden disabled>Stop</button>
                </div>
                <progress
                  data-progress
                  hidden
                  class="progress progress-primary w-full"
                  aria-label="Voice replay"
                >
                </progress>
                <p role="status" class="text-sm text-base-content/80 tabular-nums" data-status>
                  Connecting replay controls… If this persists, reload the page.
                </p>
                <div data-review hidden>
                  <div class="flex flex-wrap items-center gap-3">
                    <button
                      id="start-voice-trial"
                      class="btn btn-primary btn-sm"
                      type="button"
                      data-start
                    >
                      Confirm paid replay
                    </button>
                    <button type="button" data-cancel class="btn btn-sm btn-ghost">Cancel</button>
                  </div>
                </div>
              </div>
            </.form>
          </div>
          <div id="voice-pair" hidden><DodoRouterWeb.ExperimentCompare.viewer /></div>
        </details>
        <p class="text-xs text-base-content/65">
          Times start at the first recorded event. Trace exports include text and event attributes. Audio files stay separate.
        </p>
      </div>
    </Layouts.app>
    """
  end
end
