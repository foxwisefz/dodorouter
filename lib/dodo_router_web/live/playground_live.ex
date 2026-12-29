defmodule DodoRouterWeb.PlaygroundLive do
  @moduledoc """
  A thread you can point at any configured provider key × model, turn by
  turn — switch the model mid-conversation, attach images, and read back
  what each answer cost and how long it took. Every turn is a real dispatch
  through the proxy and lands as a playground request log.
  """
  use DodoRouterWeb, :live_view

  alias DodoRouter.Logs
  alias DodoRouter.Models
  alias DodoRouter.Playground
  alias DodoRouter.Playground.Audio
  alias DodoRouter.Proxy.{Realtime, RealtimeLog}
  alias DodoRouter.Routers
  alias DodoRouter.Routers.RoutingStep
  alias DodoRouterWeb.ProviderComponents

  @max_images 4
  # Anthropic caps a single image at 5 MB after decoding; the base64 data
  # URL is a third larger again. Bigger uploads are refused here rather
  # than a provider error minutes of typing later.
  @max_image_bytes 5_000_000

  @impl true
  def mount(params, _session, socket) do
    case DodoRouter.Applications.resolve(socket.assigns.current_scope, params) do
      :error -> {:ok, redirect(socket, to: ~p"/applications")}
      {:ok, app, routers} -> start(socket, params, app, routers)
    end
  end

  defp start(socket, params, app, routers) do
    if app && connected?(socket),
      do:
        Phoenix.PubSub.subscribe(
          DodoRouter.PubSub,
          DodoRouter.Applications.Flow.app_topic(app.id)
        )

    user = socket.assigns.current_scope.user
    targets = Playground.list_targets(user)

    socket =
      socket
      |> assign(:page_title, "Try a model")
      |> assign(:app, app)
      |> assign(:app_params, DodoRouter.Applications.params(app))
      |> assign(:source, nil)
      |> assign(:testing_step, false)
      |> assign(:routers, routers)
      |> assign(:router, List.first(routers))
      |> assign(:targets, targets)
      |> assign(:target_form, to_form(default_target(targets), as: :target))
      |> assign(:voice_protocol, nil)
      |> assign(:playground_id, Ecto.UUID.generate())
      |> assign(:voice_topic, nil)
      |> assign(:voice_receipts?, false)
      |> stream(:voice_logs, [])
      |> assign(:facts, nil)
      |> assign(:chat_audio, %{input: false, output: false})
      |> assign(:composer_form, to_form(%{"text" => ""}, as: :composer))
      |> assign(:system_prompt, "")
      |> assign(:show_system?, false)
      |> assign(:history, [])
      |> assign(:turn_count, 0)
      |> assign(:sending?, false)
      |> assign(:in_flight, nil)
      |> assign(:totals, empty_totals())
      |> stream(:turns, [])
      |> allow_upload(:audio,
        accept: ~w(.mp3 .wav),
        max_entries: 1,
        max_file_size: Audio.clip_bytes()
      )
      |> allow_upload(:images,
        accept: ~w(.png .jpg .jpeg .gif .webp),
        max_entries: @max_images,
        max_file_size: @max_image_bytes
      )

    {:ok, prepare_draft(socket, params)}
  end

  defp prepare_draft(socket, %{"source" => id}) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = log <- Logs.get_log(socket.assigns.current_user, uuid),
         %{} = draft <- Logs.PlaygroundDraft.from_log(log),
         router when not is_nil(router) <-
           Enum.find(socket.assigns.routers, &(&1.id == log.router_id)) do
      response = Logs.MessageNormalizer.parse_response_body(log.response_body)

      source = %{
        id: log.id,
        model: log.final_model,
        cost: log.estimated_cost_usd,
        latency: log.latency_ms,
        answer: response && response.content
      }

      socket =
        socket
        |> assign(:router, router)
        |> assign(:source, source)
        |> assign(:system_prompt, draft.system)
        |> assign(:show_system?, draft.system != "")
        |> assign(:composer_form, to_form(%{"text" => draft.text}, as: :composer))

      case Enum.find(socket.assigns.targets, &(&1.provider == log.final_provider)) do
        nil -> socket
        target -> preset(socket, target.provider_key.id, log.final_model, nil)
      end
    else
      _ -> put_flash(socket, :error, "This request has no available text draft.")
    end
  end

  defp prepare_draft(socket, %{"router_id" => router_id, "step_id" => id}) do
    with %{} = router <- Enum.find(socket.assigns.routers, &(&1.id == router_id)),
         %{} = step <- Enum.find(Routers.list_routing_steps(router), &(&1.id == id)),
         %{} <- selected_target(socket.assigns.targets, step.provider_key_id) do
      socket
      |> assign(:testing_step, true)
      |> preset(step.provider_key_id, step.model, step.reasoning_effort)
    else
      _ -> put_flash(socket, :error, "Choose an available key and model to test this step.")
    end
  end

  defp prepare_draft(socket, _params), do: socket

  defp preset(socket, key_id, model, effort) do
    target = %{
      "provider_key_id" => key_id,
      "model" => model || "",
      "reasoning_effort" => effort || ""
    }

    socket |> assign(:target_form, to_form(target, as: :target)) |> assign_target_capabilities()
  end

  @impl true
  def handle_params(params, _uri, socket) do
    router =
      case params["router_id"] do
        nil -> socket.assigns.router
        id -> Enum.find(socket.assigns.routers, &(&1.id == id)) || socket.assigns.router
      end

    {:noreply, socket |> assign(:router, router) |> subscribe_to_voice_turns(router)}
  end

  defp subscribe_to_voice_turns(socket, nil), do: socket

  defp subscribe_to_voice_turns(socket, router) do
    topic = RealtimeLog.playground_topic(router.id, socket.assigns.playground_id)

    if connected?(socket) and socket.assigns.voice_topic != topic do
      if previous = socket.assigns.voice_topic,
        do: Phoenix.PubSub.unsubscribe(DodoRouter.PubSub, previous)

      Phoenix.PubSub.subscribe(DodoRouter.PubSub, topic)

      socket
      |> assign(:voice_topic, topic)
      |> assign(:voice_receipts?, false)
      |> stream(:voice_logs, [], reset: true)
    else
      socket
    end
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("validate_target", %{"target" => params}, socket) do
    # phx-change re-sends the whole form, so a provider-key switch would
    # otherwise carry the previous provider's model along.
    params =
      if params["provider_key_id"] != socket.assigns.target_form[:provider_key_id].value do
        params |> Map.put("model", "") |> Map.put("reasoning_effort", "")
      else
        params
      end

    {:noreply,
     socket
     |> assign(:target_form, to_form(params, as: :target))
     |> assign_target_capabilities()}
  end

  def handle_event("select_router", %{"router_id" => id}, socket) do
    if Enum.any?(socket.assigns.routers, &(&1.id == id)) do
      params = Map.put(socket.assigns.app_params, "router_id", id)
      {:noreply, push_patch(socket, to: ~p"/playground?#{params}")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("validate_composer", %{"composer" => params}, socket) do
    {:noreply, assign(socket, :composer_form, to_form(params, as: :composer))}
  end

  def handle_event("validate_composer", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_audio_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :audio, ref)}
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :images, ref)}
  end

  def handle_event("toggle_system", _params, socket) do
    {:noreply, assign(socket, :show_system?, not socket.assigns.show_system?)}
  end

  def handle_event("update_system", %{"system" => %{"prompt" => prompt}}, socket) do
    {:noreply, assign(socket, :system_prompt, prompt)}
  end

  def handle_event(action, _, %{assigns: %{voice_protocol: protocol}} = socket)
      when action in ["send", "ask_again"] and not is_nil(protocol), do: {:noreply, socket}

  def handle_event("send", params, socket) do
    composer = params["composer"] || %{}
    text = String.trim(composer["text"] || "")
    socket = assign(socket, :composer_form, to_form(composer, as: :composer))
    entries = socket.assigns.uploads.audio.entries

    cond do
      socket.assigns.sending? ->
        {:noreply, socket}

      is_nil(socket.assigns.router) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Add a route to log test requests."
         )}

      text == "" and socket.assigns.uploads.images.entries == [] and entries == [] ->
        {:noreply, socket}

      error = chat_audio_error(socket, entries) ->
        {:noreply, put_flash(socket, :error, error)}

      true ->
        user_turn = %{
          id: next_turn_id(),
          role: :user,
          text: text,
          images: consume_images(socket),
          audio: consume_audio(socket),
          sent_to: current_target_label(socket)
        }

        {:noreply,
         socket
         |> assign(:composer_form, to_form(Map.put(composer, "text", ""), as: :composer))
         |> append_turn(user_turn)
         |> dispatch_turn()}
    end
  end

  # Re-ask the last question on whatever model is selected now — the
  # two-click loop that makes "does the cheaper model handle this?" a
  # comparison rather than a retype.
  def handle_event("ask_again", _params, socket) do
    case Enum.reverse(socket.assigns.history) do
      [%{role: :assistant, status: status} = last | _rest]
      when status in [:done, :error] and not socket.assigns.sending? ->
        if error = chat_audio_error(socket, []) do
          {:noreply, put_flash(socket, :error, error)}
        else
          {:noreply,
           socket
           |> assign(:history, List.delete_at(socket.assigns.history, -1))
           |> stream_delete(:turns, last)
           |> dispatch_turn()}
        end

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_thread", _params, socket) do
    if socket.assigns.sending? do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:history, [])
       |> assign(:turn_count, 0)
       |> assign(:totals, empty_totals())
       |> stream(:turns, [], reset: true)}
    end
  end

  # ---------------------------------------------------------------------------
  # Dispatch
  # ---------------------------------------------------------------------------

  defp dispatch_turn(socket) do
    %{current_user: user, router: router, history: history, target_form: form} = socket.assigns
    model = String.trim(form[:model].value || "")

    target = %{
      provider_key_id: form[:provider_key_id].value,
      model: model,
      reasoning_effort: form[:reasoning_effort].value
    }

    audio_room = Audio.remaining_bytes(history)

    request =
      Playground.build_request(history, model,
        system_prompt: socket.assigns.system_prompt,
        audio_reference_key: if(socket.assigns.chat_audio.input, do: target.provider_key_id),
        spoken_reply: spoken_reply?(socket)
      )

    turn_id = next_turn_id()

    placeholder = %{
      id: turn_id,
      role: :assistant,
      status: :streaming,
      text: "",
      reasoning: "",
      model: model,
      provider: target_provider(socket, target.provider_key_id),
      provider_key_id: target.provider_key_id,
      key_label: current_target_label(socket)
    }

    lv = self()

    on_delta = fn delta -> send(lv, {:playground_delta, turn_id, delta}) end

    socket
    |> assign(:sending?, true)
    |> assign(:in_flight, turn_id)
    |> append_turn(placeholder)
    |> start_async(:send_turn, fn ->
      Playground.send_turn(user, router, target, request,
        on_delta: on_delta,
        audio_room: audio_room
      )
    end)
  end

  @impl true
  def handle_info(:flow_membership_changed, socket) do
    {:noreply, redirect(socket, to: ~p"/applications/#{socket.assigns.app.id}/routing")}
  end

  def handle_info({:playground_voice_log, summary}, socket) do
    if socket.assigns.router && summary.router_id == socket.assigns.router.id do
      {:noreply,
       socket
       |> assign(:voice_receipts?, true)
       |> stream_insert(:voice_logs, summary, at: 0, limit: 8)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:playground_delta, turn_id, delta}, socket) do
    if socket.assigns.in_flight == turn_id do
      {:noreply,
       update_turn(socket, turn_id, fn turn ->
         %{
           turn
           | text: turn.text <> delta.content,
             reasoning: turn.reasoning <> delta.reasoning
         }
       end)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:send_turn, {:ok, {:ok, reply}}, socket) do
    turn_id = socket.assigns.in_flight

    socket =
      socket
      |> update_turn(turn_id, fn turn ->
        Map.merge(turn, %{
          status: :done,
          text: reply.text,
          audio: reply.audio,
          audio_notice: reply.audio_notice,
          reasoning: reply.reasoning,
          tool_calls: reply.tool_calls,
          model: reply.model,
          finish_reason: reply.finish_reason,
          log_id: reply.log && reply.log.id,
          latency_ms: reply.latency_ms,
          ttfb_ms: reply.ttfb_ms,
          prompt_tokens: reply.prompt_tokens,
          completion_tokens: reply.completion_tokens,
          cache_read_tokens: reply.cache_read_tokens,
          cost_usd: reply.cost_usd,
          list_cost_usd: reply.list_cost_usd
        })
      end)
      |> update(:totals, &add_totals(&1, reply))
      |> finish_sending()

    {:noreply, socket}
  end

  def handle_async(:send_turn, {:ok, {:error, failure}}, socket) do
    socket =
      socket
      |> update_turn(socket.assigns.in_flight, fn turn ->
        Map.merge(turn, %{
          status: :error,
          error: failure.message,
          log_id: failure[:log] && failure.log.id,
          latency_ms: failure[:latency_ms]
        })
      end)
      |> finish_sending()

    {:noreply, socket}
  end

  def handle_async(:send_turn, {:exit, reason}, socket) do
    socket =
      socket
      |> update_turn(socket.assigns.in_flight, fn turn ->
        Map.merge(turn, %{status: :error, error: "The turn crashed: #{inspect(reason)}"})
      end)
      |> finish_sending()

    {:noreply, socket}
  end

  defp finish_sending(socket) do
    socket |> assign(:sending?, false) |> assign(:in_flight, nil)
  end

  # ---------------------------------------------------------------------------
  # Thread state — the history is the source of truth the request is built
  # from; the stream is its rendering, updated one turn at a time so a
  # streaming delta never re-sends the images of every earlier turn.
  # ---------------------------------------------------------------------------

  defp append_turn(socket, turn) do
    socket
    |> update(:history, &(&1 ++ [turn]))
    |> update(:turn_count, &(&1 + 1))
    |> stream_insert(:turns, turn)
  end

  defp update_turn(socket, turn_id, fun) do
    case Enum.find(socket.assigns.history, &(&1.id == turn_id)) do
      nil ->
        socket

      turn ->
        updated = fun.(turn)

        socket
        |> update(:history, fn history ->
          Enum.map(history, &if(&1.id == turn_id, do: updated, else: &1))
        end)
        |> stream_insert(:turns, updated)
    end
  end

  defp next_turn_id, do: "turn-#{System.unique_integer([:positive, :monotonic])}"

  defp spoken_reply?(socket),
    do: socket.assigns.composer_form[:spoken_reply].value in [true, "true"]

  defp chat_audio_error(socket, entries) do
    history = socket.assigns.history

    has_input =
      entries != [] or Enum.any?(history, &(&1.role == :user and not is_nil(&1[:audio])))

    cond do
      has_input and not socket.assigns.chat_audio.input ->
        "Choose a model that accepts audio to send this recording, or clear the thread."

      spoken_reply?(socket) and not socket.assigns.chat_audio.output ->
        "Choose a model that supports spoken replies."

      Enum.any?(
        entries,
        &(not &1.done? or String.downcase(Path.extname(&1.client_name)) not in [".wav", ".mp3"])
      ) ->
        "Attach one WAV or MP3 file up to 5 MB and wait for its upload to finish."

      Enum.sum_by(entries, & &1.client_size) > Audio.remaining_bytes(history) ->
        "This thread holds up to 12 MB of audio. Clear it to attach another recording."

      true ->
        nil
    end
  end

  defp consume_audio(socket) do
    socket
    |> consume_uploaded_entries(:audio, fn %{path: path}, entry ->
      {:ok, Audio.from_file(path, entry.client_name)}
    end)
    |> List.first()
  end

  defp consume_images(socket) do
    consume_uploaded_entries(socket, :images, fn %{path: path}, entry ->
      data = File.read!(path)

      {:ok,
       %{
         data_url: "data:#{entry.client_type};base64,#{Base.encode64(data)}",
         name: entry.client_name,
         bytes: byte_size(data)
       }}
    end)
  end

  defp empty_totals,
    do: %{turns: 0, cost_usd: Decimal.new(0), unpriced: 0, tokens: 0, latency_ms: 0}

  defp add_totals(totals, reply) do
    %{
      turns: totals.turns + 1,
      cost_usd: Decimal.add(totals.cost_usd, reply.cost_usd || Decimal.new(0)),
      unpriced: totals.unpriced + if(is_nil(reply.cost_usd), do: 1, else: 0),
      tokens: totals.tokens + (reply.prompt_tokens || 0) + (reply.completion_tokens || 0),
      latency_ms: totals.latency_ms + (reply.latency_ms || 0)
    }
  end

  # ---------------------------------------------------------------------------
  # Target helpers
  # ---------------------------------------------------------------------------

  defp default_target(targets) do
    %{"provider_key_id" => default_key_id(targets), "model" => "", "reasoning_effort" => ""}
  end

  defp default_key_id([%{provider_key: key} | _rest]), do: key.id
  defp default_key_id([]), do: nil

  defp assign_target_capabilities(socket) do
    form = socket.assigns.target_form
    model = String.trim(form[:model].value || "")
    target = selected_target(socket.assigns.targets, form[:provider_key_id].value)
    key = target && target.provider_key
    facts = Playground.model_facts(key, model)
    protocol = key && Realtime.playground_protocol(key.provider_slug, model)
    audio = Audio.capabilities(target, model, facts)
    socket = assign(socket, facts: facts, voice_protocol: protocol, chat_audio: audio)

    if spoken_reply?(socket) and not audio.output do
      composer = Map.put(socket.assigns.composer_form.params, "spoken_reply", "false")
      assign(socket, :composer_form, to_form(composer, as: :composer))
    else
      socket
    end
  end

  defp selected_target(targets, provider_key_id) do
    Enum.find(targets, &(&1.provider_key.id == provider_key_id))
  end

  defp selected_target_models(targets, provider_key_id) do
    case selected_target(targets, provider_key_id) do
      nil ->
        []

      target ->
        # Live models can ship before the pricing catalog lists them. Keep
        # the catalog's label and price when it does have a matching entry.
        examples =
          case target.provider_key.provider_slug do
            "openai" ->
              [
                {"gpt-live-1.2", "Full-duplex voice"},
                {"gpt-realtime-2.1", "Live voice"},
                {"gpt-audio-1.5", "Chat audio"}
              ]

            "openai-codex" ->
              [
                {"gpt-realtime-2.1", "Live voice"},
                {"gpt-live-1.2", "Full-duplex voice · access unverified"}
              ]

            "google" ->
              [
                {"gemini-live-1", "Live voice"},
                {"gemini-live-duplex-1", "Full-duplex voice"},
                {"gemini-4-live", "Live voice"},
                {"gemini-3.8-live", "Live voice"}
              ]

            _ ->
              []
          end

        audio =
          Enum.map(examples, fn {id, label} ->
            %{id: id, display_name: label, input_price: nil}
          end)

        Enum.uniq_by(target.models ++ audio, & &1.id)
    end
  end

  defp target_provider(socket, provider_key_id) do
    case selected_target(socket.assigns.targets, provider_key_id) do
      nil -> nil
      target -> target.provider
    end
  end

  defp current_target_label(socket) do
    form = socket.assigns.target_form

    case selected_target(socket.assigns.targets, form[:provider_key_id].value) do
      nil -> nil
      target -> ProviderComponents.provider_key_option_label(target.provider_key)
    end
  end

  defp target_options(targets) do
    Enum.map(targets, fn target ->
      {ProviderComponents.provider_key_option_label(target.provider_key), target.provider_key.id}
    end)
  end

  defp model_option_label(%{display_name: name, input_price: nil}), do: name

  defp model_option_label(%{display_name: name, input_price: input, output_price: output}) do
    if Decimal.eq?(input, 0) and not is_nil(output) and Decimal.eq?(output, 0),
      do: "#{name} — included in plan",
      else: "#{name} — $#{input}/$#{output} per Mtok"
  end

  defp effort_options(targets, provider_key_id, model) do
    known =
      case selected_target(targets, provider_key_id) do
        %{provider: provider} when is_binary(model) and model != "" ->
          Models.reasoning_efforts_for(provider, model)

        _target ->
          []
      end

    efforts = if known == [], do: RoutingStep.reasoning_efforts(), else: known
    [{"Model default", ""} | Enum.map(efforts, &{&1, &1})]
  end

  defp last_turn_answered?(history) do
    match?(
      [%{role: :assistant, status: status} | _] when status in [:done, :error],
      Enum.reverse(history)
    )
  end

  defp format_tokens(nil), do: "–"
  defp format_tokens(n) when is_integer(n), do: format_compact(n)

  defp context_label(nil), do: nil
  defp context_label(tokens) when is_integer(tokens), do: "#{format_compact(tokens)} ctx"

  defp price_label(%{input_price_per_million: nil}), do: nil

  defp price_label(%{input_price_per_million: input, output_price_per_million: output}) do
    if Decimal.eq?(input, 0) and (is_nil(output) or Decimal.eq?(output, 0)),
      do: "included in plan",
      else: "$#{plain(input)} in / $#{plain(output)} out per Mtok"
  end

  defp plain(nil), do: "?"
  defp plain(%Decimal{} = d), do: d |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp audio_upload_error(:too_large), do: "Audio files can be up to 5 MB."
  defp audio_upload_error(:too_many_files), do: "Attach one audio file per turn."
  defp audio_upload_error(_), do: "Choose a WAV or MP3 file."

  defp upload_error_text(:too_large), do: "over 5 MB"
  defp upload_error_text(:too_many_files), do: "at most #{@max_images} images"
  defp upload_error_text(:not_accepted), do: "not an image"
  defp upload_error_text(other), do: to_string(other)

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-5xl">
        <div class="flex flex-wrap items-end justify-between gap-3 mb-5">
          <div>
            <.link
              id="try-back"
              navigate={
                cond do
                  @app -> ~p"/applications/#{@app.id}/routing"
                  @router -> ~p"/routers/#{@router}"
                  true -> ~p"/applications"
                end
              }
              class="inline-flex items-center gap-1 mb-3 text-sm text-base-content/70 hover:text-primary"
            >
              <.icon name="hero-arrow-left" class="size-4" />
              {cond do
                @app -> @app.name <> " · Routing"
                @router -> @router.name
                true -> "Applications"
              end}
            </.link>
            <h1 class="text-2xl font-bold tracking-tight">Try a model</h1>
            <p class="text-sm text-base-content/60 mt-1">
              Choose a provider key and model to try a message, an attachment, or a live voice conversation.
            </p>
          </div>
          <form
            :if={length(@routers) > 1}
            id="playground-router-form"
            phx-change="select_router"
            class="flex items-center gap-2"
          >
            <label for="playground-router" class="text-xs font-medium text-base-content/50">
              Log under
            </label>
            <select id="playground-router" name="router_id" class="select select-sm">
              {Phoenix.HTML.Form.options_for_select(
                Enum.map(@routers, &{&1.name, &1.id}),
                @router && @router.id
              )}
            </select>
          </form>
        </div>

        <div
          :if={@routers == []}
          id="playground-no-router"
          class="rounded-2xl border border-dashed border-base-300 p-8 text-center"
        >
          <.icon name="hero-adjustments-horizontal" class="size-8 text-base-content/30 mx-auto mb-3" />
          <p class="font-medium">Add a route first</p>
          <p class="text-sm text-base-content/60 mt-1 mb-4">
            Test requests appear under the selected route, separate from production traffic.
          </p>
          <.link navigate={~p"/routers/new?#{@app_params}"} class="btn btn-primary btn-sm">
            Add route
          </.link>
        </div>

        <div
          :if={@routers != [] and @targets == []}
          id="playground-no-keys"
          class="rounded-2xl border border-dashed border-base-300 p-8 text-center"
        >
          <.icon name="hero-key" class="size-8 text-base-content/30 mx-auto mb-3" />
          <p class="font-medium">No provider keys yet</p>
          <p class="text-sm text-base-content/60 mt-1 mb-4">
            Add a provider key and every model it can reach shows up here.
          </p>
          <.link navigate={~p"/providers?return_to=/playground"} class="btn btn-primary btn-sm">
            Add a provider key
          </.link>
        </div>

        <div :if={@routers != [] and @targets != []} class="space-y-4">
          <section
            :if={@source}
            id="original-request"
            class="bg-base-100 border border-base-300 rounded-xl p-4 text-sm"
          >
            <div class="flex flex-wrap gap-3 items-baseline">
              <strong>Original · {@source.model}</strong>
              <span :if={@source.cost}>{format_usd(@source.cost)}</span>
              <span :if={@source.latency}>{format_ms(@source.latency)}</span>
              <.link navigate={~p"/logs/#{@source.id}"} class="link ml-auto">View original</.link>
              <.link navigate={~p"/logs/#{@source.id}/evals/new"} class="link">Create eval</.link>
            </div>
            <p class="mt-1 text-xs">
              Draft includes the latest user text and available system instructions. Earlier messages, tools and attachments are omitted. Check your selected key before sending.
            </p>
            <details :if={@source.answer} class="mt-3">
              <summary class="cursor-pointer font-medium">Original answer</summary>
              <pre class="text-sm whitespace-pre-wrap break-words max-h-60 overflow-auto mt-2">{@source.answer}</pre>
            </details>
          </section>
          <p class="text-sm text-base-content/70" id="playground-billing">
            <span :if={@testing_step}>Loaded the step’s key, model and reasoning effort.</span>
            Sending tests the selected provider directly and may incur charges. The routing chain and fallbacks are bypassed.
          </p>
          <%!-- Target picker --%>
          <section class="rounded-2xl border border-base-300/60 bg-base-100 p-4 shadow-sm">
            <.form
              for={@target_form}
              id="playground-form"
              phx-change="validate_target"
              class="flex flex-col md:flex-row md:items-end gap-3"
            >
              <div class="w-full md:w-72">
                <label class="text-xs font-medium text-base-content/50 block mb-1">
                  Provider key
                </label>
                <select
                  name={@target_form[:provider_key_id].name}
                  id="playground-provider-key"
                  class="select select-sm w-full"
                >
                  {Phoenix.HTML.Form.options_for_select(
                    target_options(@targets),
                    @target_form[:provider_key_id].value
                  )}
                </select>
              </div>

              <div class="w-full md:flex-1">
                <label class="text-xs font-medium text-base-content/50 block mb-1">Model</label>
                <input
                  type="text"
                  name={@target_form[:model].name}
                  id="playground-model"
                  value={@target_form[:model].value}
                  list="playground-model-options"
                  placeholder="Pick a model or type any model id…"
                  autocomplete="off"
                  phx-debounce="300"
                  class="input input-sm w-full"
                />
                <datalist id="playground-model-options">
                  <option
                    :for={
                      model <-
                        selected_target_models(@targets, @target_form[:provider_key_id].value)
                    }
                    value={model.id}
                  >
                    {model_option_label(model)}
                  </option>
                </datalist>
              </div>

              <div :if={is_nil(@voice_protocol)} class="w-full md:w-40">
                <label class="text-xs font-medium text-base-content/50 block mb-1">Reasoning</label>
                <select
                  name={@target_form[:reasoning_effort].name}
                  id="playground-effort"
                  class="select select-sm w-full"
                >
                  {Phoenix.HTML.Form.options_for_select(
                    effort_options(
                      @targets,
                      @target_form[:provider_key_id].value,
                      @target_form[:model].value
                    ),
                    @target_form[:reasoning_effort].value
                  )}
                </select>
              </div>
            </.form>

            <%!-- What the catalog says this model can do --%>
            <div
              id="playground-facts"
              class="mt-3 flex flex-wrap items-center gap-1.5 text-xs min-h-6"
            >
              <%= cond do %>
                <% String.trim(@target_form[:model].value || "") == "" -> %>
                  <span class="text-base-content/40">
                    Pick a model to see what the catalog says it supports.
                  </span>
                <% is_nil(@facts) -> %>
                  <span class="text-base-content/50">
                    <.icon name="hero-question-mark-circle" class="size-3.5 inline -mt-0.5" />
                    Not in the catalog — send a turn and the provider will tell you.
                  </span>
                <% true -> %>
                  <.capability id="cap-vision" on={@facts.supports_vision} label="Images" />
                  <.capability id="cap-tools" on={@facts.supports_function_calling} label="Tools" />
                  <.capability id="cap-reasoning" on={@facts.supports_reasoning} label="Reasoning" />
                  <.capability
                    id="cap-cache"
                    on={@facts.supports_prompt_caching}
                    label="Prompt cache"
                  />
                  <span
                    :if={context_label(@facts.max_input_tokens)}
                    class="badge badge-ghost badge-sm font-mono"
                  >
                    {context_label(@facts.max_input_tokens)}
                  </span>
                  <span :if={price_label(@facts)} class="text-base-content/50 ml-1">
                    {price_label(@facts)}
                  </span>
              <% end %>
            </div>

            <%!-- System prompt --%>
            <div class="mt-3 border-t border-base-300/50 pt-3">
              <button
                type="button"
                id="playground-toggle-system"
                phx-click="toggle_system"
                class="flex items-center gap-1.5 text-xs font-medium text-base-content/60 hover:text-base-content transition-colors"
              >
                <.icon
                  name="hero-chevron-right-micro"
                  class={"size-3.5 transition-transform #{if @show_system?, do: "rotate-90"}"}
                /> System prompt
                <span :if={String.trim(@system_prompt) != ""} class="badge badge-accent badge-xs">
                  set
                </span>
              </button>
              <form
                :if={@show_system?}
                id="playground-system-form"
                phx-change="update_system"
                class="mt-2"
              >
                <textarea
                  id="playground-system"
                  name="system[prompt]"
                  rows="3"
                  phx-debounce="300"
                  placeholder={
                    if @voice_protocol,
                      do: "Instructions for the next voice conversation.",
                      else: "Optional. Sent as the system message on every turn."
                  }
                  class="textarea textarea-sm w-full font-mono text-xs"
                >{@system_prompt}</textarea>
              </form>
            </div>
          </section>

          <section
            id="playground-voice-panel"
            hidden={is_nil(@voice_protocol)}
            class="rounded-2xl border border-base-300/60 bg-base-100 shadow-sm"
          >
            <.voice_controls
              :if={@voice_protocol}
              router={@router}
              form={@target_form}
              protocol={@voice_protocol}
              playground_id={@playground_id}
              instructions={@system_prompt}
            />
            <div hidden={not @voice_receipts?} class="border-t border-base-300/60 px-5 py-3">
              <h3 class="mb-1 text-xs font-medium text-base-content/60">Recent voice turns</h3>
              <div id="playground-voice-turns" phx-update="stream" class="divide-y divide-base-300/50">
                <div
                  :for={{id, log} <- @streams.voice_logs}
                  id={id}
                  class="flex flex-wrap items-center gap-3 py-2 text-xs"
                >
                  <span class="font-mono">{log.model}</span>
                  <span :if={log.status == "error"} class="text-error">Failed</span>
                  <span :if={is_integer(log.total_tokens)}>
                    {format_tokens(log.total_tokens)} tokens
                  </span>
                  <span :if={log.cost_usd}>{format_usd(log.cost_usd)}</span>
                  <.link navigate={~p"/logs/#{log.id}"} class="link ml-auto">View log</.link>
                </div>
              </div>
            </div>
          </section>

          <%!-- Keep the chat thread mounted across model changes so its streamed turns survive. --%>
          <section
            id="playground-chat-panel"
            hidden={not is_nil(@voice_protocol)}
            class="rounded-2xl border border-base-300/60 bg-base-100 shadow-sm"
          >
            <div class="flex items-center justify-between px-4 py-2.5 border-b border-base-300/50">
              <div id="playground-totals" class="flex items-center gap-3 text-xs text-base-content/60">
                <span :if={@turn_count == 0}>New thread</span>
                <span :if={@turn_count > 0 and @totals.turns == 0}>No answer yet</span>
                <span :if={@totals.turns > 0}>
                  {pluralize(@totals.turns, "answer")}
                </span>
                <span :if={@totals.turns > 0} class="font-mono">
                  {if @totals.unpriced == 0,
                    do: format_usd(@totals.cost_usd),
                    else: "Cost unavailable"}
                </span>
                <span :if={@totals.turns > 0} class="font-mono">
                  {format_tokens(@totals.tokens)} tok
                </span>
                <span :if={@totals.turns > 0} class="font-mono">
                  {format_ms(@totals.latency_ms / @totals.turns)} avg
                </span>
              </div>
              <div class="flex items-center gap-1">
                <button
                  :if={last_turn_answered?(@history)}
                  type="button"
                  id="playground-ask-again"
                  phx-click="ask_again"
                  disabled={@sending?}
                  title="Send the last question again to the model selected above"
                  class="btn btn-ghost btn-xs gap-1"
                >
                  <.icon name="hero-arrow-path" class="size-3.5" /> Ask again
                </button>
                <button
                  :if={@turn_count > 0}
                  type="button"
                  id="playground-clear"
                  phx-click="clear_thread"
                  disabled={@sending?}
                  class="btn btn-ghost btn-xs gap-1"
                >
                  <.icon name="hero-trash" class="size-3.5" /> Clear
                </button>
              </div>
            </div>

            <div class="p-4">
              <div
                :if={@turn_count == 0}
                id="playground-empty-state"
                class="py-10 text-center text-sm text-base-content/50"
              >
                <.icon name="hero-chat-bubble-left-right" class="size-8 mx-auto mb-3 opacity-40" />
                Pick a model, say something, and watch what comes back — then switch models and ask again.
              </div>

              <div id="playground-thread" phx-update="stream" class="space-y-4">
                <div :for={{dom_id, turn} <- @streams.turns} id={dom_id}>
                  <.turn turn={turn} />
                </div>
              </div>
            </div>

            <%!-- Composer --%>
            <div class="border-t border-base-300/50 p-3">
              <.form
                for={@composer_form}
                id="playground-composer"
                phx-change="validate_composer"
                phx-submit="send"
                class="space-y-2"
              >
                <div
                  :if={@uploads.images.entries != []}
                  id="playground-pending-images"
                  class="flex flex-wrap gap-2"
                >
                  <div :for={entry <- @uploads.images.entries} class="relative group">
                    <.live_img_preview
                      entry={entry}
                      class="h-16 w-16 rounded-lg object-cover border border-base-300"
                    />
                    <button
                      type="button"
                      phx-click="cancel_upload"
                      phx-value-ref={entry.ref}
                      aria-label="Remove image"
                      class="absolute -top-1.5 -right-1.5 rounded-full bg-base-100 border border-base-300 p-0.5 shadow-sm opacity-0 group-hover:opacity-100 transition-opacity"
                    >
                      <.icon name="hero-x-mark-micro" class="size-3" />
                    </button>
                    <p
                      :for={err <- upload_errors(@uploads.images, entry)}
                      class="text-[10px] text-error mt-0.5"
                    >
                      {upload_error_text(err)}
                    </p>
                  </div>
                </div>

                <p
                  :if={@uploads.images.entries != [] and Playground.rejects_images?(@facts)}
                  id="playground-vision-warning"
                  class="flex items-center gap-1.5 text-xs text-warning"
                >
                  <.icon name="hero-exclamation-triangle-micro" class="size-3.5" />
                  The catalog says {@facts.display_name} does not take images. Sending anyway shows you what the provider does with them.
                </p>
                <p :for={err <- upload_errors(@uploads.images)} class="text-xs text-error">
                  {upload_error_text(err)}
                </p>

                <div
                  :if={@chat_audio.input or @chat_audio.output or @uploads.audio.entries != []}
                  class="flex flex-wrap items-center gap-3"
                >
                  <label
                    :if={@chat_audio.input}
                    id="playground-attach-audio"
                    for={@uploads.audio.ref}
                    class="btn btn-ghost btn-xs gap-1.5"
                    title="Attach one WAV or MP3 file up to 5 MB"
                  >
                    <.icon name="hero-musical-note" class="size-4" /> Attach audio
                    <.live_file_input upload={@uploads.audio} class="sr-only" disabled={@sending?} />
                  </label>
                  <.input
                    :if={@chat_audio.output}
                    type="checkbox"
                    field={@composer_form[:spoken_reply]}
                    id="playground-spoken-reply"
                    label="Spoken reply"
                    disabled={@sending?}
                  />
                  <div
                    :if={@uploads.audio.entries != []}
                    id="playground-pending-audio"
                    class="text-xs"
                  >
                    <div :for={entry <- @uploads.audio.entries} class="flex items-center gap-2">
                      <span class="break-all">{entry.client_name}</span>
                      <button
                        type="button"
                        phx-click="cancel_audio_upload"
                        phx-value-ref={entry.ref}
                        aria-label="Remove audio attachment"
                        class="btn btn-ghost btn-xs btn-square"
                      >
                        <.icon name="hero-x-mark-micro" class="size-3" />
                      </button>
                      <span :for={err <- upload_errors(@uploads.audio, entry)} class="text-error">
                        {audio_upload_error(err)}
                      </span>
                    </div>
                    <p :for={err <- upload_errors(@uploads.audio)} class="text-error">
                      {audio_upload_error(err)}
                    </p>
                  </div>
                </div>

                <div class="flex items-end gap-2">
                  <label
                    for={@uploads.images.ref}
                    title="Attach up to 4 images"
                    class="btn btn-ghost btn-sm btn-square shrink-0"
                  >
                    <.icon name="hero-photo" class="size-5" />
                    <.live_file_input upload={@uploads.images} class="hidden" />
                  </label>
                  <textarea
                    id="playground-input"
                    name={@composer_form[:text].name}
                    rows="2"
                    placeholder="Ask something…"
                    class="textarea textarea-sm flex-1 resize-y"
                    disabled={@sending?}
                  >{@composer_form[:text].value}</textarea>
                  <button
                    type="submit"
                    id="playground-send"
                    disabled={@sending?}
                    class="btn btn-primary btn-sm gap-1.5 shrink-0"
                  >
                    <%= if @sending? do %>
                      <span class="loading loading-spinner loading-xs"></span> Sending
                    <% else %>
                      <.icon name="hero-paper-airplane" class="size-4" /> Send
                    <% end %>
                  </button>
                </div>
              </.form>
            </div>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :router, :map, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :protocol, :atom, required: true
  attr :playground_id, :string, required: true
  attr :instructions, :string, required: true

  defp voice_controls(assigns) do
    model = String.trim(assigns.form[:model].value)
    key_id = assigns.form[:provider_key_id].value

    params = [
      router_id: assigns.router.id,
      provider_key_id: key_id,
      model: model,
      playground_id: assigns.playground_id
    ]

    assigns =
      assign(assigns,
        id: "voice-#{assigns.router.id}-#{key_id}-#{model}",
        model: model,
        url: ~p"/playground/voice?#{params}"
      )

    ~H"""
    <div
      id={@id}
      phx-hook="PlaygroundVoice"
      phx-update="ignore"
      data-url={@url}
      data-protocol={@protocol}
      data-instructions={@instructions}
      class="space-y-4 p-5 sm:p-6"
    >
      <div class="flex items-center gap-3">
        <span class="grid size-11 place-items-center rounded-xl bg-accent/10 text-accent">
          <.icon name="hero-microphone" class="size-6" />
        </span>
        <div class="min-w-0">
          <h2 class="text-base font-semibold">Live voice</h2>
          <p class="break-all font-mono text-xs text-base-content/60">{@model}</p>
        </div>
      </div>
      <p :if={@model == "gemini-live-duplex-1"} class="text-sm">
        Gemini can speak and listen at the same time. Google charges for connected time, including silence.
        End the conversation when finished. Turn boundaries are estimated.
      </p>
      <p :if={@model == "gpt-live-1.2"} class="text-sm">
        OpenAI charges for connected time, including silence. Disconnect when finished. Turn boundaries are inferred from output pauses.
      </p>
      <div :if={@protocol == :gemini}>
        <.input
          type="select"
          id="voice-capture"
          name="capture_audio"
          data-voice-capture
          autocomplete="off"
          label="Save audio for this conversation"
          value="off"
          options={[
            {"Off", "off"},
            {"Microphone only", "input"},
            {if(@model == "gpt-live-1.2", do: "GPT-Live only", else: "Gemini only"), "output"},
            {"Both", "both"}
          ]}
        />
        <p class="text-xs text-base-content/65">
          Record only with permission. Saved clips stay with the turn log. The owner and agents granted audio access can listen.
        </p>
      </div>
      <p data-voice-status role="status" aria-live="polite" class="text-sm text-base-content/70">
        Start a conversation to speak through your microphone.
      </p>
      <p
        data-voice-transcript
        aria-label="Assistant transcript"
        class="empty:hidden whitespace-pre-wrap break-words border-l-2 border-accent/50 pl-3 text-sm"
      >
      </p>
      <div class="flex flex-wrap gap-2">
        <button
          type="button"
          data-voice-start
          id="playground-start-voice"
          class="btn btn-primary btn-sm gap-1.5"
        >
          <.icon name="hero-microphone" class="size-4" /> Start conversation
        </button>
        <button
          type="button"
          data-voice-stop
          id="playground-stop-voice"
          disabled
          class="btn btn-outline btn-sm gap-1.5"
        >
          <.icon name="hero-stop" class="size-4" /> End conversation
        </button>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :on, :boolean, required: true
  attr :label, :string, required: true

  defp capability(assigns) do
    ~H"""
    <span
      id={@id}
      data-on={to_string(@on)}
      class={[
        "badge badge-sm gap-1",
        @on && "badge-success badge-outline",
        !@on && "badge-ghost text-base-content/40 line-through"
      ]}
    >
      <.icon name={if(@on, do: "hero-check-micro", else: "hero-x-mark-micro")} class="size-3" />
      {@label}
    </span>
    """
  end

  attr :turn, :map, required: true

  defp turn(%{turn: %{role: :user}} = assigns) do
    ~H"""
    <div class="flex justify-end" data-role="user">
      <div class="playground-turn playground-turn-user max-w-[85%] rounded-2xl rounded-br-md bg-accent/10 px-4 py-2.5">
        <div :if={@turn.images != []} class="flex flex-wrap gap-2 mb-2">
          <img
            :for={image <- @turn.images}
            src={image.data_url}
            alt={image.name}
            title={image.name}
            class="h-32 max-w-56 rounded-lg object-cover border border-base-300/60"
          />
        </div>
        <div :if={@turn[:audio]} class="mb-2">
          <span class="text-xs">{@turn.audio.name}</span>
          <audio
            controls
            preload="none"
            src={Audio.source(@turn.audio)}
            aria-label={@turn.audio.name}
            class="max-w-full"
          />
        </div>
        <p :if={@turn.text != ""} class="text-sm whitespace-pre-wrap break-words">{@turn.text}</p>
      </div>
    </div>
    """
  end

  defp turn(%{turn: %{role: :assistant}} = assigns) do
    ~H"""
    <div class="flex justify-start" data-role="assistant" data-status={@turn.status}>
      <div class={[
        "playground-turn playground-turn-assistant max-w-[85%] rounded-2xl rounded-bl-md border px-4 py-2.5",
        @turn.status == :error && "playground-turn-error border-error/40 bg-error/5",
        @turn.status != :error && "border-base-300/60 bg-base-200/40"
      ]}>
        <div class="flex items-center gap-2 mb-1.5 text-xs">
          <.provider_logo slug={@turn.provider || "unknown"} class="w-3.5 h-3.5" />
          <span class="font-semibold font-mono">{@turn.model}</span>
          <span :if={@turn.status == :streaming} class="flex items-center gap-1 text-base-content/50">
            <span class="loading loading-dots loading-xs"></span>
          </span>
        </div>

        <details :if={@turn.reasoning != ""} class="mb-2 group">
          <summary class="cursor-pointer text-xs text-base-content/50 hover:text-base-content select-none">
            Reasoning
            <span class="font-mono">({format_compact(String.length(@turn.reasoning))} chars)</span>
          </summary>
          <p class="mt-1 text-xs text-base-content/60 whitespace-pre-wrap break-words border-l-2 border-base-300 pl-2">
            {@turn.reasoning}
          </p>
        </details>

        <audio
          :if={get_in(@turn, [:audio, :data])}
          controls
          preload="none"
          src={Audio.source(@turn.audio)}
          aria-label="Spoken reply"
          class="mb-2 max-w-full"
        />
        <p :if={@turn[:audio_notice]} class="mb-1 text-xs text-base-content/60">
          {@turn.audio_notice}
        </p>
        <p :if={@turn.status == :error} class="text-sm text-error">{@turn.error}</p>
        <p
          :if={@turn.status != :error and @turn.text != ""}
          class="text-sm whitespace-pre-wrap break-words"
        >
          {@turn.text}
        </p>
        <p
          :if={@turn.status == :done and @turn.text == "" and (@turn[:tool_calls] || []) != []}
          class="text-sm text-base-content/60 italic"
        >
          The model answered with {pluralize(length(@turn.tool_calls), "tool call")} instead of text.
        </p>
        <p
          :if={
            @turn.status == :done and @turn.text == "" and !@turn[:audio] and
              (@turn[:tool_calls] || []) == []
          }
          class="text-sm text-base-content/40 italic"
        >
          Empty answer.
        </p>

        <div
          :if={@turn.status in [:done, :error]}
          class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1 text-[11px] text-base-content/50 font-mono"
        >
          <span :if={@turn[:latency_ms]} title="Total latency">
            {format_ms(@turn.latency_ms)}
          </span>
          <span :if={@turn[:ttfb_ms]} title="Time to first byte">
            ttfb {format_ms(@turn.ttfb_ms)}
          </span>
          <span :if={@turn[:prompt_tokens]} title="Prompt → completion tokens">
            {format_tokens(@turn.prompt_tokens)} → {format_tokens(@turn[:completion_tokens])} tok
          </span>
          <span
            :if={@turn[:cache_read_tokens] && @turn.cache_read_tokens > 0}
            title="Read from prompt cache"
          >
            {format_tokens(@turn.cache_read_tokens)} cached
          </span>
          <span :if={@turn[:cost_usd]} title="Estimated cost at this key's pricing">
            {format_usd(@turn.cost_usd)}
          </span>
          <.link
            :if={@turn[:log_id]}
            navigate={~p"/logs/#{@turn.log_id}"}
            class="playground-log-link text-accent hover:underline"
          >
            View log
          </.link>
        </div>
      </div>
    </div>
    """
  end
end
