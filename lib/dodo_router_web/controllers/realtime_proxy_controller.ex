defmodule DodoRouterWeb.RealtimeProxyController do
  use DodoRouterWeb, :controller

  alias DodoRouter.{Playground, Replays, Routers}
  alias DodoRouter.Proxy.{Realtime, RealtimeLog}
  alias DodoRouterWeb.{Endpoint, GeminiLiveSocket, RealtimeSocket, VoiceContinuity}

  def connect(conn, _params), do: websocket(conn, :openai)
  def live(conn, _params), do: websocket(conn, :gemini)

  # This dashboard route uses cookies. GET upgrades bypass Plug's CSRF
  # token check, so require an actual same-origin browser handshake.
  def playground(conn, params) do
    cond do
      get_req_header(conn, "origin") != [dashboard_origin(conn)] ->
        error(conn, 403, "Connect from this Playground's origin.")

      WebSockAdapter.UpgradeValidation.validate_upgrade(conn) != :ok ->
        upgrade_required(conn)

      true ->
        playground_target(conn, params)
    end
  end

  defp dashboard_origin(conn) do
    case Endpoint.struct_url() do
      # Production TLS terminates at the reverse proxy. Its public URL is
      # trusted configuration; the caller's forwarded headers are not.
      %URI{scheme: "https"} = public ->
        URI.to_string(public)

      _ ->
        URI.to_string(%URI{scheme: Atom.to_string(conn.scheme), host: conn.host, port: conn.port})
    end
  end

  defp playground_target(conn, params) do
    user = conn.assigns.current_scope.user
    model = params["model"]

    with {:ok, router_id} <- uuid(params["router_id"]),
         {:ok, key_id} <- uuid(params["provider_key_id"]),
         %{} = router <- Routers.get_router(user, router_id),
         {:ok, step} <- Replays.build_step(user, router.id, key_id, model),
         protocol when protocol in [:openai, :gemini] <-
           Realtime.playground_protocol(step.provider_key.provider_slug, model) || :unsupported do
      context = %{
        router: Map.take(router, [:id, :name, :slug, :user_id]),
        router_id: router.id,
        traffic_type: Playground.traffic_type(),
        playground_id:
          case uuid(params["playground_id"]) do
            {:ok, id} -> id
            :error -> nil
          end
      }

      # The page is the client: none of its browser, dashboard or cookie
      # headers belong on a provider request. Bind Gemini resumption handles
      # to this surface so a Playground turn cannot resume production traffic.
      mode = DodoRouterWeb.Plugs.GeminiLiveCredentials.capture_mode(conn, "capture_audio", [])
      conn = assign(conn, :gemini_audio, mode)

      upgrade_socket(
        conn,
        [step],
        protocol,
        Map.put(context, :gpt_live_backend, router.gpt_live_backend),
        [],
        "playground:" <> router.id
      )
    else
      :error ->
        error(conn, 400, "Choose a router and provider key.")

      :unsupported ->
        error(conn, 400, "Choose a supported realtime voice model for this provider key.")

      _ ->
        error(conn, 404, "The selected router or provider key is unavailable.")
    end
  end

  defp uuid(id) when is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id)
  defp uuid(_), do: :error

  defp websocket(conn, protocol) do
    router = conn.assigns.current_router
    # ApiAuth already consumed these. Keep router credentials out of the
    # socket's setup closure and custom session-header attribution.
    conn = conn |> delete_req_header("authorization") |> delete_req_header("x-api-key")

    cond do
      WebSockAdapter.UpgradeValidation.validate_upgrade(conn) != :ok ->
        upgrade_required(conn)

      get_req_header(conn, "idempotency-key") != [] ->
        error(conn, 400, "Idempotency-Key is unsupported on Realtime connections.")

      protocol == :openai and
          (Map.has_key?(conn.query_params, "call_id") or Map.has_key?(conn.query_params, "intent")) ->
        error(
          conn,
          400,
          "Realtime supports new conversational sessions. Omit call_id and intent."
        )

      true ->
        upgrade(conn, router, Realtime.steps(router, protocol), protocol)
    end
  end

  defp upgrade(conn, _router, [], protocol) do
    family =
      if protocol == :openai,
        do: "OpenAI Realtime",
        else: "Google Gemini Live, GPT-Live or OpenAI Realtime"

    error(
      conn,
      400,
      "Configure a #{family} speech-to-speech model with a matching provider API key on this router."
    )
  end

  defp upgrade(conn, router, steps, protocol) do
    upgrade_socket(conn, steps, protocol, log_context(conn, router), conn.req_headers, router.id)
  end

  defp upgrade_socket(conn, steps, protocol, context, headers, resumption_scope) do
    {conn, socket, state} =
      case protocol do
        :openai ->
          connect = fn -> connect_openai(steps, headers, context) end
          {select_subprotocol(conn), RealtimeSocket, %{connect: connect}}

        :gemini ->
          connect = fn setup, opcode, target ->
            connect_gemini(steps, headers, context, target, setup, opcode)
          end

          audio = DodoRouter.Proxy.GeminiAudio.new(conn.assigns[:gemini_audio])

          {conn, GeminiLiveSocket,
           %{
             connect: connect,
             router_id: resumption_scope,
             bridge_first: bridge_family(hd(steps)) != :gemini,
             audio: audio,
             timing: DodoRouterWeb.GeminiStreamTiming.new(conn.adapter)
           }}
      end

    conn
    |> WebSockAdapter.upgrade(socket, state,
      timeout: 120_000,
      max_frame_size: 24_000_000,
      max_fragmented_message_size: 24_000_000
    )
    |> halt()
  end

  # Connect from the downstream WebSocket owner so both sockets share a lifetime.
  defp connect_openai(steps, headers, context) do
    case Realtime.connect(steps, headers) do
      {:ok, upstream, step, attempts} ->
        context = serving_context(context, step, attempts)
        {:ok, upstream, RealtimeLog.openai_reporter(context)}

      {:error, attempts} ->
        connection_failure(context, attempts)
    end
  end

  # Pick a family before dialing. Never send a Google resumption token to
  # another provider, or transfer a conversation after setup has succeeded.
  defp bridge_family(step) do
    case Realtime.protocol(step.provider, step.model) do
      :gpt_live -> :openai
      family -> family
    end
  end

  defp connect_gemini([first | _] = steps, headers, context, target, setup, opcode) do
    family =
      case target do
        nil -> bridge_family(first)
        %{model: "gemini-live-duplex-1"} -> :duplex
        _ -> :gemini
      end

    steps =
      Enum.filter(steps, fn step ->
        bridge_family(step) == family and
          (is_nil(target) or
             (target.provider_key_id == step.provider_key_id and target.model == step.model))
      end)

    with {:ok, setup, continuity} <- VoiceContinuity.prepare(setup, target, context),
         [_ | _] <- steps do
      history = VoiceContinuity.history(continuity)

      summary =
        cond do
          continuity ->
            VoiceContinuity.ready(continuity)

          target ->
            %{"status" => "native_resumed"}

          family == :duplex and is_map(setup["sessionResumption"] || setup["session_resumption"]) ->
            %{"status" => "fresh"}

          true ->
            nil
        end

      context = Map.put(context, :continuity, summary)

      result =
        if family == :gemini do
          native_google(steps, headers, context, target, setup, opcode, history)
        else
          translated(steps, headers, context, setup, opcode, history, target)
        end

      case result do
        {:ok, conn, frames, reporter, serving} ->
          {:ok, conn, frames, reporter, Map.put(serving, :continuity, continuity)}

        other ->
          other
      end
    else
      [] -> {:error, :resume_failed}
      error -> error
    end
  end

  defp translated(steps, headers, context, setup, opcode, history, resume) do
    alias DodoRouter.Proxy.LiveSetup
    alias DodoRouter.Proxy.VoiceEngine

    config = setup["sessionResumption"] || setup["session_resumption"]
    detach = bridge_family(hd(steps)) == :duplex and is_map(config)
    binding = VoiceContinuity.native_binding(context)

    with true <- is_nil(resume) or (detach and resume[:binding] == binding),
         {:ok, session} <- LiveSetup.convert(setup) do
      dial = fn
        :duplex, url, auth ->
          VoiceEngine.connect_duplex(
            url,
            auth,
            session,
            history,
            if(resume, do: config["handle"]),
            detach
          )

        :openai, url, auth ->
          VoiceEngine.connect(url, auth, session) |> VoiceEngine.seed(:openai, history)

        :gpt_live, url, auth ->
          VoiceEngine.connect_live(url, auth, session, context[:gpt_live_backend])
          |> VoiceEngine.seed(:gpt_live, history)
      end

      case Realtime.connect_bridge(
             steps,
             headers,
             dial
           ) do
        {:ok, {upstream, frames}, step, attempts} ->
          context = serving_context(context, step, attempts)

          target =
            VoiceEngine.target(
              session,
              opcode,
              Realtime.protocol(step.provider, step.model),
              context[:gpt_live_backend]
            )

          target =
            if detach do
              Map.put(target, :duplex_resume, %{
                model: step.model,
                provider_key_id: step.provider_key_id,
                binding: binding
              })
            else
              target
            end

          {:ok, upstream, frames, RealtimeLog.gemini_reporter(context, setup), target}

        {:error, reason} when reason in [:backend_required, :unsupported_setup] ->
          {:error, reason}

        {:error, attempts} ->
          connection_failure(context, attempts)
      end
    else
      false -> {:error, :resume_failed}
      :error -> {:error, :unsupported_setup}
    end
  end

  defp native_google(steps, headers, context, target, setup, opcode, history) do
    config =
      if history == [],
        do: setup,
        else:
          setup
          |> Map.delete("history_config")
          |> Map.put("historyConfig", %{"initialHistoryInClientContent" => true})

    configure = fn conn, model ->
      with {:ok, upstream, frames} <- GeminiLiveSocket.setup(conn, model, config, opcode),
           {:ok, {conn, frames}} <-
             DodoRouter.Proxy.VoiceEngine.seed({:ok, {upstream, frames}}, :gemini, history),
           do: {:ok, conn, frames}
    end

    case Realtime.connect_gemini(steps, headers, target, configure) do
      {:ok, {upstream, frames}, step, attempts} ->
        context = serving_context(context, step, attempts)
        target = %{provider_key_id: step.provider_key_id, model: step.model}
        {:ok, upstream, frames, RealtimeLog.gemini_reporter(context, setup), target}

      {:error, attempts} ->
        result = connection_failure(context, attempts)
        if target, do: {:error, :resume_failed}, else: result
    end
  end

  defp serving_context(context, step, attempts) do
    Map.merge(context, %{
      final_provider: Realtime.serving_provider(step.provider),
      provider_key_slug: step.provider_key.provider_slug,
      final_model: step.model,
      attempted_steps: attempts
    })
    |> tap(&DodoRouter.Activity.voice_connected/1)
  end

  defp connection_failure(context, attempts) do
    if attempts != [], do: RealtimeLog.record_connection_failure(context, attempts)
    {:error, :upstream_unavailable}
  end

  defp select_subprotocol(conn) do
    protocols =
      conn
      |> get_req_header("sec-websocket-protocol")
      |> Enum.flat_map(&Plug.Conn.Utils.list/1)

    if "realtime" in protocols,
      do: put_resp_header(conn, "sec-websocket-protocol", "realtime"),
      else: conn
  end

  defp log_context(conn, router) do
    session_header = router.session_header || "x-session-id"

    name_header =
      if session_header == "x-session-id", do: "x-session-name", else: session_header <> "-name"

    %{
      router: Map.take(router, [:id, :name, :slug, :user_id]),
      router_id: router.id,
      request_headers: DodoRouter.Traces.Headers.encode(conn.req_headers),
      gpt_live_backend: router.gpt_live_backend,
      explicit_session:
        match?(
          [id] when is_binary(id) and byte_size(id) in 1..256,
          get_req_header(conn, session_header)
        ),
      session_id: List.first(get_req_header(conn, session_header)) || Ecto.UUID.generate(),
      session_name: List.first(get_req_header(conn, name_header)),
      end_user_id: conn.assigns.end_user_id
    }
  end

  defp error(conn, status, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{type: "invalid_request_error", message: message}})
  end

  defp upgrade_required(conn) do
    conn
    |> put_resp_header("upgrade", "websocket")
    |> error(426, "Connect to this endpoint with a WebSocket client.")
  end
end
