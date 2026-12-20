defmodule DodoRouterWeb.Router do
  use DodoRouterWeb, :router

  import DodoRouterWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {DodoRouterWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :proxy_api do
    plug DodoRouterWeb.Plugs.ApiAuth
    plug DodoRouterWeb.Plugs.EndUserIdentity
  end

  pipeline :gemini_live_credentials do
    plug DodoRouterWeb.Plugs.GeminiLiveCredentials
  end

  # The authorization endpoint runs OUR login and consent UI, so it needs a
  # session — but deliberately not the generic :browser pipeline. attesto warns
  # about exactly this: CSRF protection would reject the externally-submitted
  # OAuth POSTs that are supposed to arrive without our token.
  # attesto's controllers read their config from conn.private, so every one of
  # its routes needs this — including the unauthenticated discovery documents.
  pipeline :attesto_config do
    plug DodoRouterWeb.Plugs.AttestoConfig
  end

  pipeline :oauth_interactive do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {DodoRouterWeb.Layouts, :root}
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  # The only way in. Bearer agent tokens were the interim credential while the
  # decision was open (dodo_router-5m5.5); once Claude Code completed the OAuth
  # flow end to end they were deleted rather than kept as a second door — one
  # credential mechanism means one place where scope and revocation are decided.
  #
  # `Authenticate` rather than `ProtectResource`: the latter also enforces a
  # route-level scope, and ours are per-tool — one scope guarding the whole
  # endpoint would be too strict for tools/list and meaningless for tools/call.
  # Tools.call/3 stays the single place scope is enforced.
  pipeline :mcp_api do
    plug :accepts, ["json"]
    plug DodoRouterWeb.Plugs.AgentAudit, interface: "mcp"

    # `origin` pins the WWW-Authenticate resource_metadata URL to the
    # configured audience origin. Without it the URL derives from conn.scheme,
    # which is http behind the TLS-terminating edge — and MCP SDKs refuse a
    # non-TLS metadata URL before ever reaching registration.
    plug AttestoMCP.Plug.Authenticate,
      config: &DodoRouter.AuthZ.resource_config/0,
      resource_path: "/mcp",
      allowed_origins: Application.compile_env(:dodo_router, :mcp_allowed_origins, []),
      send_error: {DodoRouterWeb.MCPController, :auth_error},
      resource_audience: {DodoRouter.AuthZ, :resource_audience},
      origin: {DodoRouter.AuthZ, :resource_origin}

    plug DodoRouterWeb.Plugs.OAuthPrincipal
  end

  # Both URL shapes share controllers and the same per-router authorization.
  for prefix <- ["/r/:router_slug", "/a/:application_id"] do
    scope prefix, DodoRouterWeb do
      scope "/v1" do
        pipe_through :proxy_api

        get "/models", ProxyController, :models
        post "/events", TraceEventsController, :create
        post "/audio/speech", SpeechController, :create
        post "/audio/speech/cancel", SpeechController, :cancel
        post "/traces", TraceEventsController, :traces
        post "/chat/completions", ProxyController, :create
        post "/messages", AnthropicProxyController, :create
        post "/messages/count_tokens", AnthropicProxyController, :count_tokens
        post "/responses", ResponsesProxyController, :create
        get "/realtime", RealtimeProxyController, :connect
      end

      # Google SDKs send their router key as a query parameter or Google header.
      # Normalize it here, then apply the ordinary proxy authorization pipeline.
      scope "/ws" do
        pipe_through [:gemini_live_credentials, :proxy_api]

        get "/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
            RealtimeProxyController,
            :gemini
      end

      # Recordings API - start/stop server-side request capture
      scope "/recordings" do
        pipe_through :proxy_api

        post "/start", RecordingsController, :start
        get "/active", RecordingsController, :active
        post "/active/stop", RecordingsController, :stop
      end
    end
  end

  # MCP endpoint, revision 2026-07-28. Router-unscoped: the protocol is
  # stateless and every tool takes its router as an argument, resolved against
  # what the token reaches.
  scope "/", DodoRouterWeb do
    pipe_through :mcp_api

    post "/mcp", MCPController, :create
    # The 2026-07-28 revision removed the GET stream and the DELETE session
    # teardown; answering 405 tells an older client that rather than 404,
    # which it would read as "no MCP here at all".
    get "/mcp", MCPController, :not_allowed
    delete "/mcp", MCPController, :not_allowed
  end

  # Legacy endpoint (backwards compatibility)
  scope "/v1", DodoRouterWeb do
    pipe_through :proxy_api

    post "/chat/completions", ProxyController, :create_legacy
  end

  # Health check (no auth, no session)
  scope "/", DodoRouterWeb do
    pipe_through :api
    get "/health", HealthController, :index
    get "/api/version", VersionController, :index
  end

  # Public routes
  scope "/", DodoRouterWeb do
    pipe_through :browser

    get "/", PageController, :home
    get "/terms", TermsController, :index
  end

  # Dashboard (requires auth + active subscription; unpaid users are
  # redirected to /billing, which lives in the auth-only scope below)
  scope "/", DodoRouterWeb do
    pipe_through [:browser, :require_authenticated_user, :require_subscribed_user]

    get "/sessions/:session_id/trace", ConversationExportController, :show
    get "/experiments/pipelines/:id/audio/:run_id", VoiceClipController, :pipeline
    get "/logs/:id/audio/:side", VoiceClipController, :show
    get "/playground/voice", RealtimeProxyController, :playground

    get "/routers/:router_id/sessions", LegacyNavigationController, :route_conversations
    get "/routers/:router_id/sessions/:session_id", LegacyNavigationController, :timeline
    get "/routers/:router_id/recordings", LegacyNavigationController, :route_captures
    get "/routers/:router_id/recordings/:recording_id", LegacyNavigationController, :capture
    get "/evals", LegacyNavigationController, :experiments
    get "/dashboard", LegacyNavigationController, :overview
    get "/recordings", LegacyNavigationController, :recordings
    get "/sessions", LegacyNavigationController, :sessions
    get "/conversations", LegacyNavigationController, :conversations

    live_session :authenticated,
      on_mount: [
        {DodoRouterWeb.UserAuth, :ensure_authenticated},
        {DodoRouterWeb.UserAuth, :ensure_subscribed},
        {DodoRouterWeb.NavHooks, :load_routers},
        {DodoRouterWeb.NavHooks, :load_providers}
      ] do
      live "/applications", ApplicationLive, :index
      live "/applications/new", ApplicationLive, :new
      live "/applications/:id", ApplicationLive, :overview
      live "/applications/:id/keys", ApplicationKeysLive, :index
      live "/applications/:id/flow", FlowLive, :show
      live "/applications/:id/collections", ApplicationCollectionsLive, :index
      live "/applications/:id/edit", ApplicationLive, :edit
      live "/applications/:id/conversations", ApplicationLive, :conversations
      live "/applications/:id/experiments", ApplicationLive, :experiments
      live "/applications/:id/changes", RoutingChangeLive, :index
      live "/applications/:id/changes/new", RoutingChangeLive, :proposal
      live "/applications/:id/changes/:change_id", RoutingChangeLive, :show
      live "/applications/:id/routing", ApplicationLive, :routing
      live "/applications/:id/costs/details", RoutePerformanceLive, :index
      live "/applications/:id/costs", ApplicationLive, :costs
      live "/setup", RouterLive.Setup, :new
      live "/routers", RouterLive.Index, :index
      live "/routers/new", RouterLive.Index, :new
      live "/routers/:id", RouterLive.Show, :show
      live "/routers/:id/edit", RouterLive.Show, :edit
      live "/routers/:id/routing", RouterLive.Show, :routing
      live "/routers/:id/routing/:step_id/edit", RouterLive.Show, :edit_step

      live "/providers", ProvidersLive.Index, :index
      live "/api-keys", ApiKeysLive.Index, :index
      live "/agent-activity", AgentActivityLive.Index, :index

      live "/logs", LogLive.Index, :index
      live "/logs/:id", LogLive.Show, :show
      live "/logs/:id/replay", LogLive.Replay, :show
      live "/logs/:id/evals/new", EvalLive.New, :new
      live "/evals/:id", EvalLive.Show, :show
      live "/playground", PlaygroundLive, :index

      live "/routers/:router_id/recordings/:recording_id/evals/new", EvalLive.New, :from_recording

      live "/experiments", ExperimentLive, :index
      live "/experiments/pipelines", PipelineLive, :index
      live "/experiments/pipelines/from-traffic", PipelineLive, :traffic
      live "/experiments/pipelines/:id", PipelineLive, :show
      live "/experiments/:id", ExperimentLive, :show
      live "/sessions/:session_id/timeline", ConversationLive, :show
    end
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:dodo_router, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: DodoRouterWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  ## Authentication routes

  scope "/", DodoRouterWeb do
    pipe_through [:browser, :redirect_if_user_is_authenticated]

    get "/users/register", UserRegistrationController, :new
    post "/users/register", UserRegistrationController, :create
  end

  scope "/", DodoRouterWeb do
    pipe_through [:browser, :require_authenticated_user]

    put "/preferences", PreferencesController, :update

    # Billing stays outside the subscribed scope: unpaid users need it to
    # subscribe, and Stripe redirects land here after checkout.
    get "/billing", BillingController, :show
    post "/billing/checkout", BillingController, :checkout
    post "/billing/portal", BillingController, :portal

    get "/users/settings", UserSettingsController, :edit
    put "/users/settings", UserSettingsController, :update
    get "/users/settings/confirm-email/:token", UserSettingsController, :confirm_email
  end

  scope "/", DodoRouterWeb do
    pipe_through [:browser]

    get "/users/log-in", UserSessionController, :new
    get "/users/log-in/:token", UserSessionController, :confirm
    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end

  use AttestoPhoenix.Router

  # registration: true mounts RFC 7591 dynamic client registration, which is
  # what lets an assistant connect without being pre-registered by hand.
  scope "/" do
    attesto_routes(
      registration: true,
      # Mounts the RFC 9728 §3.1 resource-specific document at
      # /.well-known/oauth-protected-resource/mcp — the exact URL the /mcp 401
      # challenge advertises. Without it the challenge points at a 404 and a
      # client can discover nothing.
      protected_resource_paths: ["/mcp"],
      pipeline: :attesto_config,
      # A route-class override is the complete ordered list; attesto does not
      # prepend the :pipeline default, so :attesto_config is repeated here.
      route_pipelines: [interactive: [:attesto_config, :oauth_interactive]]
    )
  end

  # Our own consent screen, which the :consent callback halts into and which
  # re-enters /oauth/authorize carrying a single-use grant.
  scope "/oauth", DodoRouterWeb do
    pipe_through :oauth_interactive

    get "/consent", OAuthConsentController, :show
    post "/consent", OAuthConsentController, :create
  end
end
