import Config

config :cympho, CymphoWeb.Endpoint,
  cache_static_manifest: "priv/static/cache_manifest.json",
  # Phoenix inserts this guard before socket dispatch. The exclusion callback
  # only permits HTTPS asserted by an explicitly trusted immediate proxy (or
  # an operator's deliberate CYMPHO_FORCE_SSL=false override). The endpoint's
  # TransportSecurity plug then rewrites that trusted request and adds HSTS.
  force_ssl: [
    host: {CymphoWeb.Plugs.TransportSecurity, :configured_host, []},
    exclude: [conn: {CymphoWeb.Plugs.TransportSecurity, :exclude_from_builtin_ssl?, []}]
  ]

# Releases are compiled with Secure browser cookies. The endpoint reads these
# options at compile time so LiveView/channel handshakes and Plug.Session use
# exactly the same cookie contract.
config :cympho, :session_options, secure: true

config :logger, level: :info

config :phoenix, :json_library, Jason

# A web-only release (deploy/build-native.sh <revision> 1) serves the app with
# local agents switched off, for hosts without bubblewrap. The mode is fixed
# when the release is built; runtime environment cannot switch it on or off.
web_only? =
  case System.get_env("CYMPHO_WEB_ONLY") do
    value when value in [nil, "", "0"] -> false
    "1" -> true
    _value -> raise "CYMPHO_WEB_ONLY must be 0 or 1"
  end

config :cympho, :web_only?, web_only?

if web_only? do
  config :cympho, :orchestrator, enabled: false
  # Delegated heartbeats never start an orchestrator themselves.
  config :cympho, :agent_heartbeat, delegate_to_dispatcher: true

  config :cympho,
    dispatcher_recover_on_boot?: false,
    start_health_checker?: false,
    start_heartbeat_watchdog?: false,
    start_backlog_planner?: false,
    start_oversight_patrol?: false,
    start_scheduler?: false,
    schedule_routine_triggers?: false,
    llm_router_enabled?: false
end
