defmodule SynapsisServer.Router do
  use SynapsisServer, :router

  # LiveView modules live in synapsis_web which compiles after synapsis_server.
  # These are available at runtime but not at compile time.
  @compile {:no_warn_undefined,
            [
              SynapsisWeb.DashboardLive,
              SynapsisWeb.AgentLive.Daemon,
              SynapsisWeb.AgentLive.Agents,
              SynapsisWeb.AgentLive.Sessions,
              SynapsisWeb.AgentLive.Toolsets,
              SynapsisWeb.SettingsLive,
              SynapsisWeb.TitleSettingsLive,
              SynapsisWeb.PluginMarketplaceLive,
              SynapsisWeb.CredentialLive.Index,
              SynapsisWeb.ProviderLive.Index,
              SynapsisWeb.ProviderLive.Show,
              SynapsisWeb.MemorySettingsLive.Index,
              SynapsisWeb.MemoryLive.Index,
              SynapsisWeb.MemoryLive.Show,
              SynapsisWeb.SkillLive.Index,
              SynapsisWeb.SkillLive.Show,
              SynapsisWeb.ToolSettingsLive.BuiltIn,
              SynapsisWeb.MCPLive.Index,
              SynapsisWeb.MCPLive.Show,
              SynapsisWeb.ModelTierLive.Index,
              SynapsisWeb.WorkspaceLive.Explorer,
              SynapsisWeb.SamgitaLive.Index,
              SynapsisWeb.LocalAgentLive.Index
            ]}

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {SynapsisWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/api", SynapsisServer do
    get "/agent/events", SSEController, :agent_events
    get "/sessions/:id/events", SSEController, :events
    get "/voice/images/:turn/:part/:message_id", VoiceImageController, :show
  end

  scope "/api", SynapsisServer do
    pipe_through :api

    get "/health", HealthController, :show

    resources "/sessions", SessionController, only: [:index, :show, :create, :delete]
    patch "/sessions/:id/title", SessionController, :rename
    post "/sessions/:id/messages", SessionController, :send_message
    post "/sessions/:id/steer", SessionController, :steer
    post "/sessions/:id/fork", SessionController, :fork
    get "/sessions/:id/export", SessionController, :export_session
    post "/sessions/:id/compact", SessionController, :compact
    resources "/providers", ProviderController, only: [:index, :show, :create, :update, :delete]
    get "/providers/:id/models", ProviderController, :models
    post "/providers/:id/test", ProviderController, :test_connection
    get "/providers/by-name/:name/models", ProviderController, :models_by_name

    post "/auth/:provider", ProviderController, :authenticate

    post "/providers/:id/oauth/device/start", ProviderController, :oauth_device_start
    post "/providers/:id/oauth/device/poll", ProviderController, :oauth_device_poll
    post "/providers/:id/oauth/refresh", ProviderController, :oauth_refresh

    get "/config", ConfigController, :show

    get "/agent/daemon/status", AgentController, :status
    get "/agent/runs", AgentController, :runs
    get "/agent/runs/:id", AgentController, :show_run
    post "/agent/runs", AgentController, :run
    post "/agent/runs/:id/cancel", AgentController, :cancel
    get "/agent/routines", AgentController, :routines
    post "/agent/routines", AgentController, :create_routine
    patch "/agent/routines/:id", AgentController, :update_routine
    post "/agent/routines/:id/trigger", AgentController, :trigger_routine
    post "/agent/heartbeat/trigger", AgentController, :trigger_heartbeat
    post "/agent/dream/trigger", AgentController, :trigger_dream
    get "/agent/routines/:kind", AgentController, :routines

    resources "/backplane/connections", BackplaneConnectionController,
      only: [:index, :create, :update, :delete]

    get "/backplane/connections/:id/status", BackplaneConnectionController, :status
    post "/backplane/connections/:id/test", BackplaneConnectionController, :test_connection
    post "/backplane/connections/:id/refresh", BackplaneConnectionController, :refresh
  end

  scope "/", SynapsisServer do
    pipe_through :browser

    get "/agent", RedirectController, :agent
    get "/agent/tools", RedirectController, :toolsets
    get "/agent/tools/new", RedirectController, :new_toolset
    get "/agent/tools/:id/edit", RedirectController, :edit_toolset
    get "/agent/skills", RedirectController, :skills
    get "/agent/skills/:id/edit", RedirectController, :skill
    get "/agent/memory", RedirectController, :memory_records
    get "/agent/memory/new", RedirectController, :new_memory_record
    get "/agent/memory/:id", RedirectController, :memory_record
  end

  scope "/", SynapsisWeb do
    pipe_through :browser

    live "/", DashboardLive, :index

    live "/agent/daemon", AgentLive.Daemon, :index
    live "/agent/agents", AgentLive.Agents, :index
    live "/agent/agents/new", AgentLive.Agents, :select_type
    live "/agent/agents/new/type/:kind", AgentLive.Agents, :new
    live "/agent/agents/:id/config", AgentLive.Agents, :config
    live "/agent/agents/:id/config/:tab", AgentLive.Agents, :config
    live "/agent/toolsets", AgentLive.Toolsets, :index
    live "/agent/toolsets/new", AgentLive.Toolsets, :new
    live "/agent/toolsets/:id/edit", AgentLive.Toolsets, :edit
    live "/agent/agents/:agent_id/sessions", AgentLive.Sessions, :sessions
    live "/agent/agents/:agent_id/sessions/:session_id", AgentLive.Sessions, :session

    # TODO: add authentication guard (on_mount hook or pipeline plug) before production
    live "/workspace", WorkspaceLive.Explorer, :index

    live "/samgita", SamgitaLive.Index, :index

    live "/local-agents", LocalAgentLive.Index, :index
    live "/local-agents/:agent_id", LocalAgentLive.Index, :agent
    live "/local-agents/:agent_id/threads/:thread_id", LocalAgentLive.Index, :thread

    live "/settings", SettingsLive, :index
    live "/settings/session-titles", TitleSettingsLive, :index
    live "/settings/plugins", PluginMarketplaceLive, :plugins
    live "/settings/marketplaces", PluginMarketplaceLive, :marketplaces

    live "/settings/credentials", CredentialLive.Index, :index

    live "/settings/providers", ProviderLive.Index, :index
    live "/settings/providers/new", ProviderLive.Index, :new
    live "/settings/providers/:id", ProviderLive.Show, :show

    live "/settings/models", ModelTierLive.Index, :index

    live "/settings/memory", MemorySettingsLive.Index, :index
    live "/settings/memory/records", MemoryLive.Index, :index
    live "/settings/memory/records/new", MemoryLive.Index, :new
    live "/settings/memory/records/:id", MemoryLive.Show, :show

    live "/settings/skills", SkillLive.Index, :index
    live "/settings/skills/:id", SkillLive.Show, :show

    live "/settings/tools", AgentLive.Toolsets, :index
    live "/settings/tools/new", AgentLive.Toolsets, :new
    live "/settings/tools/built-in", ToolSettingsLive.BuiltIn, :index
    live "/settings/tools/built-in/:name", ToolSettingsLive.BuiltIn, :show
    live "/settings/tools/:id/edit", AgentLive.Toolsets, :edit

    live "/settings/mcp", MCPLive.Index, :index
    live "/settings/mcp/new", MCPLive.Index, :new
    live "/settings/mcp/:id", MCPLive.Show, :show
  end
end
