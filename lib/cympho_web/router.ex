defmodule CymphoWeb.Router do
  use CymphoWeb, :router

  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug CymphoWeb.Plugs.FetchTheme
    plug :put_root_layout, html: {CymphoWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug CymphoWeb.Plugs.ContentSecurityPolicy
  end

  # Session-authenticated JSON actions used by first-party browser code. This
  # keeps the user's API JWT out of the DOM while retaining CSRF protection.
  pipeline :browser_json do
    plug :accepts, ["json"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :authenticated_browser do
    plug :require_authenticated_user
  end

  pipeline :company_scoped do
    plug :require_company
    plug CymphoWeb.Plugs.CompanyRBAC
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # Preview responses can be HTML, CSS, images, or arbitrary development-server
  # content. This pipeline intentionally has no session fetch, CSRF plug, or
  # Accept restriction; the endpoint host guard and signed path are its boundary.
  pipeline :preview do
    plug :put_preview_response_headers
  end

  pipeline :api_authenticated do
    plug CymphoWeb.Plugs.UserAuth
    plug CymphoWeb.Plugs.CompanyRBAC
  end

  pipeline :api_agent do
    plug CymphoWeb.Plugs.AgentAuth
  end

  pipeline :api_mcp_auth do
    plug CymphoWeb.Plugs.AgentAuth
  end

  pipeline :board do
    plug CymphoWeb.Plugs.BoardAuth
  end

  pipeline :beam_dashboard do
    plug :require_dashboard_operator
  end

  scope "/", CymphoWeb do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    delete "/logout", SessionController, :delete

    get "/setup", SetupController, :new
    post "/setup", SetupController, :create

    # Compiled only into dev/test builds; production releases never expose this shortcut.
    if Mix.env() in [:dev, :test] do
      get "/dev/login", DevSessionController, :login
    end

    live_session :docs,
      on_mount: [
        {CymphoWeb.UserAuth, :mount_optional_user}
      ] do
      live "/docs", DocsLive.Index, :index
      live "/docs/:topic", DocsLive.Index, :topic
      live "/docs/:topic/:section", DocsLive.Index, :section
    end
  end

  scope "/", CymphoWeb do
    pipe_through [:browser, :authenticated_browser]

    live_session :onboarding, on_mount: [{CymphoWeb.UserAuth, :default}] do
      live "/onboarding", OnboardingLive.Index
    end
  end

  scope "/", CymphoWeb do
    pipe_through [:browser, :authenticated_browser, :company_scoped]

    get "/switch-company/:id", CompanySwitcherController, :switch

    post "/issues/quick-create", QuickIssueController, :create
    post "/runtime-control/low-power", RuntimeControlController, :low_power
    post "/runtime-control/pause", RuntimeControlController, :pause
    post "/runtime-control/stop", RuntimeControlController, :stop
    post "/runtime-control/resume", RuntimeControlController, :resume

    # Private project reference download (context shelf writes are LiveView).
    get "/projects/:project_id/context/:id/download", ProjectResourceController, :download

    live_session :default,
      on_mount: [
        {CymphoWeb.UserAuth, :default},
        {CymphoWeb.UserAuth, :require_company},
        {CymphoWeb.Live.CompanyRBAC, :default}
      ] do
      live "/", DashboardLive.Index, :home
      live "/dashboard", DashboardLive.Index
      live "/operations", OperationsLive.Index
      live "/overview", MultiCompanyOverviewLive.Index
      live "/issues", IssueLive.Index
      live "/issues/new", IssueLive.New
      live "/issues/:id", IssueLive.Show
      live "/launch-items", LaunchItemLive.Index
      live "/my-issues", IssueLive.MyIssues
      live "/reviews", ReviewQueueLive.Index
      live "/inbox", InboxLive.Index
      live "/activity", ActivityLive.Index
      live "/projects", ProjectLive.Index
      live "/projects/new", ProjectLive.New
      live "/projects/:id", ProjectLive.Show
      live "/projects/:id/edit", ProjectLive.Show
      live "/goals", GoalLive.Index
      live "/goals/new", GoalLive.New
      live "/goals/:id", GoalLive.Show
      live "/goals/:id/edit", GoalLive.Edit
      live "/goals/:id/run", GoalLive.Run
      live "/kanban", KanbanLive.Index
      live "/labels", LabelLive.Index
      live "/approvals", ApprovalLive.Index
      live "/approvals/:id", ApprovalLive.Show
      live "/board-approvals/:id", BoardApprovalLive.Show
      live "/agents", AgentLive.Index
      live "/agents/new", AgentLive.New
      live "/agents/remote", AgentLive.Remote
      live "/agents/:id", AgentLive.Show
      live "/org-chart", OrgChartLive
      live "/routines", RoutineLive.Index
      live "/routines/new", RoutineLive.New
      live "/routines/:id", RoutineLive.Show
      live "/routines/:id/edit", RoutineLive.Edit
      # Settings hub — one tabbed shell; each tab is its own LiveView in this
      # session (see CymphoWeb.Components.SettingsLayout). Pre-hub paths
      # (/adapters, /execution-policies, /audit-trail, /companies/:id/secrets,
      # bare /settings) redirect in via LegacyRedirectController below.
      live "/settings/company", SettingsLive.Company
      live "/settings/profile", SettingsLive.Profile
      live "/settings/notifications", SettingsLive.Index
      live "/settings/appearance", SettingsLive.Appearance
      live "/settings/integrations", SettingsLive.Integrations
      live "/settings/adapters", AdapterLive.Index
      live "/settings/adapters/:key", AdapterLive.Show
      live "/settings/secrets", SecretsLive.Index
      live "/settings/proxies", ProxyLive.Index
      live "/settings/policies", ExecutionPolicyLive.Index
      live "/settings/policies/new", ExecutionPolicyLive.New
      live "/settings/policies/:id", ExecutionPolicyLive.Show
      live "/settings/policies/:id/edit", ExecutionPolicyLive.Edit
      live "/settings/audit", AuditTrailLive.Index
      live "/companies", CompanyLive.Index
      live "/companies/new", CompanyLive.Index, :new
      live "/costs", CostLive.Index
      live "/skills", SkillLive.Index
      live "/skills/new", SkillLive.New
      live "/skills/:id", SkillLive.Show
      live "/skills/:id/edit", SkillLive.Edit
      live "/plugins", PluginLive.Index
      live "/plugins/new", PluginLive.New
      live "/plugins/marketplace", PluginMarketplaceLive.Index
      live "/plugins/:id", PluginLive.Show, :show
      live "/plugins/:id/edit", PluginLive.Edit
      live "/plugins/:id/settings", PluginLive.Show, :settings
      live "/search", SearchLive.Index
      live "/workspace/:issue_id", WorkspaceLive.Show
      live "/workspaces", WorkspaceLive.Index
      live "/workspaces/:id", WorkspaceLive.ShowWorkspace
      live "/workspaces/:id/exec/:exec_id", WorkspaceLive.ExecWorkspace
      live "/tool-call-traces", ToolCallTracesLive.Index

      if Mix.env() == :dev do
        live "/dev/prompt-inspector", PromptInspectorLive
      end
    end

    live_session :board_governed,
      on_mount: [
        {CymphoWeb.UserAuth, :default},
        {CymphoWeb.UserAuth, :require_company},
        {CymphoWeb.Live.CompanyRBAC, :default},
        {CymphoWeb.Live.BoardAuth, :default}
      ] do
      live "/budgets", BudgetLive.Index
      live "/budgets/new", BudgetLive.Index, :new
      live "/budgets/:id", BudgetLive.Show
      live "/budgets/:id/edit", BudgetLive.Show, :edit
      live "/companies/:id/edit", CompanyLive.Show, :edit
      live "/companies/:id/export", CompanyExportLive
      live "/companies/import", CompanyImportLive
    end

    live_session :authenticated_company_show,
      on_mount: [
        {CymphoWeb.UserAuth, :default},
        {CymphoWeb.UserAuth, :require_company},
        {CymphoWeb.Live.CompanyRBAC, :default}
      ] do
      live "/companies/:id", CompanyLive.Show
    end

    # Server operators only (Cympho.Monitor.Access): no company role opens it,
    # so CompanyRBAC's role hooks are replaced by MonitorAccess, which rechecks
    # the operator, the membership and the session on every callback.
    live_session :monitor,
      on_mount: [
        {CymphoWeb.UserAuth, :default},
        {CymphoWeb.UserAuth, :require_company},
        CymphoWeb.MonitorAccess
      ] do
      live "/monitor", MonitorLive
    end

    # Legacy URLs → Settings hub (kept so old bookmarks/deep-links resolve).
    get "/settings", LegacyRedirectController, :settings
    get "/adapters", LegacyRedirectController, :adapters
    get "/adapters/:key", LegacyRedirectController, :adapter
    get "/execution-policies", LegacyRedirectController, :policies
    get "/execution-policies/new", LegacyRedirectController, :policy_new
    get "/execution-policies/:id/edit", LegacyRedirectController, :policy_edit
    get "/execution-policies/:id", LegacyRedirectController, :policy
    get "/audit-trail", LegacyRedirectController, :audit
    get "/companies/:id/secrets", LegacyRedirectController, :secrets
  end

  scope "/companies/import", CymphoWeb do
    pipe_through [:browser_json, :authenticated_browser, :company_scoped, :board]

    post "/transfers", CompanyImportTransferController, :declare
    get "/transfers/:id", CompanyImportTransferController, :status
    put "/transfers/:id/parts/:position", CompanyImportTransferController, :put_part
    post "/transfers/:id/preview", CompanyImportTransferController, :preview
    post "/transfers/:id/apply", CompanyImportTransferController, :apply
    delete "/transfers/:id", CompanyImportTransferController, :cancel
  end

  defp require_authenticated_user(conn, opts) do
    CymphoWeb.UserAuth.require_authenticated_user(conn, opts)
  end

  defp require_company(conn, opts) do
    CymphoWeb.UserAuth.require_company(conn, opts)
  end

  defp put_preview_response_headers(conn, _opts) do
    Plug.Conn.put_resp_header(conn, "referrer-policy", "no-referrer")
  end

  # Runtime previews are untrusted agent output. They live on PREVIEW_HOST and
  # authenticate with a short-lived signed capability, never the user's app
  # session cookie. PreviewHost rejects this path on every other origin.
  scope "/api", CymphoWeb do
    pipe_through :preview

    get "/preview/:service_id/:token/proxy/*path", PreviewController, :proxy
  end

  # ── Public API endpoints (no auth) ──
  scope "/api", CymphoWeb do
    pipe_through :api

    get "/health", HealthController, :show
    post "/register", RegistrationController, :create
    post "/login", LoginController, :create
    post "/telegram/webhook", TelegramController, :webhook

    # Public webhook with per-route HMAC secret check inside controller.
    post "/routine-triggers/:public_id/fire", RoutineTriggerController, :fire
  end

  # ── GitHub webhook (HMAC verified inside controller against project secret) ──
  scope "/api", CymphoWeb do
    pipe_through :api

    post "/github/webhook", GithubController, :webhook
  end

  # ── Authenticated API (user JWT) ──
  scope "/api", CymphoWeb do
    pipe_through [:api, :api_authenticated]

    resources "/users", UserController, only: [:index, :show, :create, :update, :delete]
    patch "/users/:id/notification-prefs", UserController, :update_notification_prefs
    post "/invites/:token/accept", CompanyController, :accept_invite

    get "/search", SearchController, :search
    get "/dashboard", DashboardController, :index

    resources "/launch-items", LaunchItemController,
      only: [:index, :create, :show, :update, :delete]

    resources "/goals", GoalController, only: [:index, :show, :create, :update, :delete]

    resources "/labels", LabelController, only: [:index, :show, :create, :update, :delete]
    resources "/approvals", ApprovalController, only: [:index, :show, :create, :update]

    resources "/routines", RoutineController, only: [:index, :show, :create, :update, :delete]
    patch "/routines/:id/pause", RoutineController, :pause
    patch "/routines/:id/resume", RoutineController, :resume
    patch "/routines/:id/archive", RoutineController, :archive
    post "/routines/:id/run", RoutineController, :run
    get "/routines/:id/runs", RoutineController, :runs

    resources "/routines/:routine_id/triggers", RoutineTriggerController,
      only: [:index, :create, :show, :update, :delete],
      name: "routine_trigger"

    post "/routine-triggers/:id/rotate-secret", RoutineTriggerController, :rotate_secret

    resources "/issues", IssueController, only: [:create, :show]

    get "/issues/:issue_id/labels", IssueLabelController, :index
    post "/issues/:issue_id/labels", IssueLabelController, :add
    delete "/issues/:issue_id/labels/:label_id", IssueLabelController, :remove
    put "/issues/:issue_id/labels", IssueLabelController, :set

    get "/issues/:issue_id/read-state", IssueReadStateController, :get_read_state
    post "/issues/:issue_id/mark-read", IssueReadStateController, :mark_read

    post "/inbox/mark-all-read", IssueReadStateController, :mark_all_read

    get "/issues/:issue_id/interactions", IssueInteractionController, :index
    post "/issues/:issue_id/interactions", IssueInteractionController, :create
    get "/issues/:issue_id/interactions/:id", IssueInteractionController, :show
    post "/issues/:issue_id/interactions/:id/resolve", IssueInteractionController, :resolve

    post "/issues/:issue_id/execution-policy/assign", IssueExecutionPolicyController, :assign
    post "/issues/:issue_id/execution-policy/decide", IssueExecutionPolicyController, :decide
    get "/issues/:issue_id/documents", DocumentController, :index
    get "/issues/:issue_id/documents/:key", DocumentController, :show
    put "/issues/:issue_id/documents/:key", DocumentController, :upsert
    delete "/issues/:issue_id/documents/:key", DocumentController, :delete
    get "/issues/:issue_id/documents/:key/revisions", DocumentController, :revisions

    get "/issues/:issue_id/documents/:key/revisions/:revision_id",
        DocumentController,
        :show_with_revision

    get "/issues/:issue_id/documents/:key/revisions/:revision_id/diff", DocumentController, :diff
    post "/issues/:issue_id/documents/:key/rollback/:revision_id", DocumentController, :rollback

    resources "/issues/:issue_id/work-products", WorkProductController,
      only: [:index, :create, :show, :update, :delete],
      name: "issue_work_product"

    get "/issues/:issue_id/activities", ActivityController, :index
    get "/issues/:issue_id/activities/statistics", ActivityController, :statistics
    get "/activities/:id", ActivityController, :show
    get "/companies/:company_id/activities/timeline", ActivityController, :company_timeline

    # Company portability & multi-tenancy
    resources "/companies", CompanyController, only: [:index, :show, :create, :update, :delete]
    get "/companies/:company_id/members", CompanyController, :list_members
    post "/companies/:company_id/members", CompanyController, :add_member
    delete "/companies/:company_id/members/:user_id", CompanyController, :remove_member
    get "/companies/:company_id/invites", CompanyController, :list_invites
    post "/companies/:company_id/invites", CompanyController, :create_invite
    delete "/companies/:company_id/invites/:invite_id", CompanyController, :revoke_invite
    get "/companies/:company_id/join-requests", CompanyController, :list_join_requests
    post "/companies/:company_id/join-requests", CompanyController, :create_join_request

    post "/companies/:company_id/join-requests/:request_id/approve",
         CompanyController,
         :approve_join_request

    post "/companies/:company_id/join-requests/:request_id/reject",
         CompanyController,
         :reject_join_request

    get "/companies/:company_id/export", CompanyController, :export

    # Workspace & Runtime Services
    resources "/workspaces", WorkspaceController, only: [:index, :show, :create, :update, :delete]
    get "/workspaces/:id/exec-workspaces", WorkspaceController, :list_exec_workspaces
    post "/workspaces/:id/exec-workspaces", WorkspaceController, :create_exec_workspace
    get "/exec-workspaces/:id", WorkspaceController, :show_exec_workspace
    patch "/exec-workspaces/:id", WorkspaceController, :update_exec_workspace
    delete "/exec-workspaces/:id", WorkspaceController, :destroy_exec_workspace
    get "/exec-workspaces/:id/default-branch", WorkspaceController, :detect_default_branch
    patch "/workspaces/:id/worktree-config", WorkspaceController, :update_worktree_config
    post "/exec-workspaces/:id/seed", WorkspaceController, :seed_worktree
    post "/exec-workspaces/:id/secrets", WorkspaceController, :inject_secrets
    get "/exec-workspaces/:id/services", WorkspaceController, :list_services
    post "/exec-workspaces/:id/services", WorkspaceController, :create_service
    get "/services/:id", WorkspaceController, :show_runtime_service
    patch "/services/:id/start", WorkspaceController, :start_service
    patch "/services/:id/stop", WorkspaceController, :stop_service
    patch "/services/:id/restart", WorkspaceController, :restart_service
    get "/exec-workspaces/:id/operations", WorkspaceController, :list_operations
    post "/exec-workspaces/:id/leases", WorkspaceController, :create_lease
    delete "/leases/:id", WorkspaceController, :revoke_lease

    # Preview URLs for runtime services
    get "/preview/:service_id", PreviewController, :show
    get "/exec-workspaces/:id/previews", PreviewController, :index
  end

  # ── Agent-token API ──
  scope "/api", CymphoWeb do
    pipe_through [:api, :api_agent]

    get "/agents/:id/inbox", AgentController, :inbox
    patch "/agents/:id/status", AgentController, :update_status
    get "/agents/:id/health", AgentController, :health_status
    get "/agents/health", AgentController, :all_health_statuses

    get "/issues/:issue_id/attachments", AttachmentController, :index
    post "/issues/:issue_id/attachments", AttachmentController, :create
    get "/attachments/:id", AttachmentController, :show
    get "/attachments/:id/download", AttachmentController, :download
    delete "/attachments/:id", AttachmentController, :delete
  end

  # ── MCP server endpoints (agent API key) ──
  scope "/api", CymphoWeb do
    pipe_through [:api, :api_mcp_auth]

    get "/mcp/tools", McpController, :tools
    post "/mcp/call", McpController, :invoke
  end

  # ── Board-governed governance mutations ──
  scope "/api", CymphoWeb do
    pipe_through [:api, :api_authenticated, :board]

    post "/agents", AgentController, :create
    patch "/agents/:id/role", AgentController, :update_role
    resources "/budgets", BudgetController, only: [:create, :update, :delete]
    patch "/companies/:id/governance-config", CompanyController, :update_governance_config

    # Legacy whole-body import remains for API compatibility, but company
    # creation through portability is board-governed just like chunked import.
    post "/companies/import", CompanyController, :import_company

    post "/companies/import/transfers", CompanyImportTransferController, :declare
    get "/companies/import/transfers/:id", CompanyImportTransferController, :status

    put "/companies/import/transfers/:id/parts/:position",
        CompanyImportTransferController,
        :put_part

    post "/companies/import/transfers/:id/preview", CompanyImportTransferController, :preview
    post "/companies/import/transfers/:id/apply", CompanyImportTransferController, :apply
    delete "/companies/import/transfers/:id", CompanyImportTransferController, :cancel
  end

  # ── BEAM introspection (instance operator) ──
  #
  # Live process list, mailbox depths, memory, ETS, sockets, request logging,
  # and the metrics defined in Cympho.Telemetry.Metrics. This is a node-wide
  # view that crosses every tenant, so it is deliberately *not* gated by company
  # role — a company owner is not an instance operator. It needs separately
  # configured credentials and 404s when they are absent, so an install that
  # never sets them does not advertise the route.
  scope "/" do
    pipe_through [:browser, :beam_dashboard]

    live_dashboard "/beam",
      metrics: Cympho.Telemetry.Metrics,
      ecto_repos: [Cympho.Repo],
      csp_nonce_assign_key: :csp_nonce
  end

  defp require_dashboard_operator(conn, _opts) do
    config = Application.get_env(:cympho, :beam_dashboard, [])
    username = config[:username]
    password = config[:password]

    if present?(username) and present?(password) do
      Plug.BasicAuth.basic_auth(conn, username: username, password: password)
    else
      conn
      |> send_resp(404, "Not Found")
      |> halt()
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
