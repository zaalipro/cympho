import Config

config :cympho,
  ecto_repos: [Cympho.Repo]

config :cympho, Cympho.Repo,
  database: "cympho_repo",
  pool_size: 10,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true

config :cympho, CymphoWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: CymphoWeb.ErrorHTML, json: CymphoWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Cympho.PubSub,
  live_view: [signing_salt: "cympho_secret"]

# Browser sessions are deliberately finite and HttpOnly in every environment.
# Production adds `secure: true` in prod.exs; keeping it false here preserves
# plain-HTTP localhost development and ConnCase tests.
config :cympho, :session_options,
  store: :cookie,
  key: "_cympho_key",
  signing_salt: "cympho_signing_salt",
  path: "/",
  http_only: true,
  same_site: "Lax",
  max_age: 60 * 60 * 24 * 7,
  secure: false

# Runtime production configuration enables the transport guard and the
# first-owner bootstrap secret. Dev/test remain frictionless by default.
config :cympho, :transport_security, force_ssl: false, trusted_proxy_ips: []
config :cympho, :bootstrap_protection, required: false, secret: nil

# Raw bytes are retained only for signed routine webhook verification and are
# rejected before JSON decoding once this strict per-request bound is crossed.
config :cympho, :routine_webhook_max_body_bytes, 1_000_000

config :esbuild,
  version: "0.17.11",
  cympho: [
    args:
      ~w(js/app.js --bundle --target=es2016 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ]

config :tailwind,
  version: "3.4.0",
  cympho: [
    args: ~w(
      --config=tailwind.config.js
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../assets", __DIR__)
  ]

# Cympho attaches structured metadata to log entries (see AGENTS.md), but
# Logger only renders keys that are both in the format string and allowlisted
# here — everything else is dropped. This list is an allowlist on purpose:
# correlation identifiers and classified diagnostics only, never free-form
# payloads like stderr or request bodies that could carry tenant data.
config :logger, :default_formatter,
  format: "[$level] $message $metadata\n",
  metadata: [
    # correlation
    :component,
    :company_id,
    :issue_id,
    :agent_id,
    :run_id,
    :project_id,
    :goal_id,
    :goal_run_id,
    :user_id,
    :plugin_id,
    :policy_id,
    :wake_id,
    :lease_id,
    :decision_id,
    :request_id,
    :trace_id,
    :span_id,
    :execution_workspace_id,
    :workspace_company_id,
    :environment_id,
    :current_assignee_id,
    :budget_id,
    :budget_policy_id,
    :budget_incident_id,
    :provider_ref,
    :identifier,
    # classified diagnostics
    :reason,
    :kind,
    :error,
    :error_kind,
    :failure,
    :provider,
    :adapter,
    :status,
    :exit_status,
    :host,
    :port,
    :repo,
    :path,
    :count,
    :rehomed,
    :role,
    :action_type,
    :interaction_kind,
    :event,
    :tool,
    :tool_name,
    :from_agent_id,
    :action_index,
    :current_status,
    :scope,
    :resolution,
    :persistence_error,
    :budget_remaining,
    :cancelled_wakes,
    :batch_size,
    :checkout_run_id,
    :compensation_error,
    :scope_id,
    :step
  ]

config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["password", "secret", "token", "api_key"]

# Sentry SDK base config. DSN is loaded from SENTRY_DSN in runtime.exs and
# is `nil` by default, which makes Sentry a no-op (no events are sent).
config :sentry,
  environment_name: config_env(),
  enable_source_code_context: true,
  root_source_code_paths: [File.cwd!()],
  # Finch, not Sentry's default hackney client (hackney is not a dependency).
  client: Cympho.SentryFinchClient

config :cympho, Cympho.Scheduler,
  jobs: [
    # Daily retention sweep at 03:17 UTC. `:overlap, false` ensures concurrent
    # runs are skipped if a previous sweep is still running.
    retention: [
      schedule: "17 3 * * *",
      task: {Cympho.Retention, :run_all, []},
      overlap: false
    ],
    # Every 5 minutes, re-emit / escalate any review nudges that have gone
    # stale. The scanner is idempotent and cheap when there are no nudges,
    # so it can run frequently without cost. Overlap-guarded so a slow
    # sweep doesn't pile up.
    review_nudge_stale_scan: [
      schedule: "*/5 * * * *",
      task: {Cympho.ReviewNudges.StaleScanner, :sweep, [[]]},
      overlap: false
    ],
    # Expire active environment leases past expires_at and best-effort
    # release their provider refs (Fake/etc.). Overlap-guarded so a slow
    # provider release cannot stack concurrent sweeps.
    expire_stale_leases: [
      schedule: "*/5 * * * *",
      task: {Cympho.Workspaces, :expire_stale_leases, []},
      overlap: false
    ]
  ],
  timezone: "Etc/UTC"

config :cympho, :review_nudges,
  stale_t1_seconds: 120,
  stale_t2_seconds: 600,
  max_re_emits: 3

config :swoosh, :api_client, Swoosh.ApiClient.Finch

# ExAws defaults to hackney, which is not a dependency; S3 requests go through Req.
config :ex_aws, http_client: ExAws.Request.Req

config :cympho, Cympho.Mailer, finch_name: Cympho.Finch

config :cympho,
  uploads_dir: "priv/static/uploads",
  storage_backend: Cympho.Attachments.Storage.LocalStorage

config :cympho, Cympho.Finch,
  pools: [
    default: [
      size: 5
    ]
  ]

# Autonomy polish (spec 01) — defaults
config :cympho, :llm_router_enabled?, true
config :cympho, :llm_classifier_timeout_ms, 1_500
config :cympho, :start_execution_policy_advancer?, true

# Prompt input size budget in UTF-8 bytes (independent from output limits)
config :cympho, :prompt_input_budget_bytes, 100_000

# JWT signing secrets. Dev/test use these fixed, non-secret defaults; production
# requires CYMPHO_USER_JWT_SECRET / CYMPHO_AGENT_JWT_SECRET (set in runtime.exs),
# whose absence fails the boot. There is no hardcoded production fallback.
config :cympho,
  user_jwt_secret: "dev-only-user-jwt-secret-not-for-production",
  agent_jwt_secret: "dev-only-agent-jwt-secret-not-for-production"

import_config "#{config_env()}.exs"
