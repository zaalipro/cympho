defmodule Cympho.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Optional and fail-open: absent configuration is a no-op, while malformed
    # exporter configuration is contained and never blocks Cympho startup.
    _ = Cympho.OpenTelemetry.setup()

    # Register the Sentry :logger handler before children start so early-boot
    # crashes are captured. The handler is a no-op when SENTRY_DSN is unset
    # (default in dev/test), so registration is unconditional.
    _ =
      :logger.add_handler(
        :sentry_handler,
        Sentry.LoggerHandler,
        %{config: %{metadata: [:file, :line], level: :error}}
      )

    children = [
      Cympho.Repo,
      {Phoenix.PubSub, name: Cympho.PubSub},
      {Task.Supervisor, name: Cympho.TaskSupervisor},
      # Native agent processes (sagents). After PubSub and before the
      # Endpoint, so agents stop and save before Repo and PubSub stop.
      Sagents.Supervisor,
      # Native AgentSupervisor trees, started :temporary so a forced
      # stop is never restarted (Cympho.Native.Server).
      Cympho.Native.Supervisor,
      Cympho.Readiness.Cache,
      Cympho.Companies.ImportDecodeAdmission,
      import_transfer_sweeper_child(),
      {Registry, keys: :unique, name: Cympho.OrchestratorRegistry},
      {Registry, keys: :unique, name: Cympho.AdapterSessions.Registry},
      Cympho.AdapterSessions,
      Cympho.RuntimeAdmission,
      {Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry},
      Cympho.AgentHeartbeat.Supervisor,
      Cympho.Issues.AutoAssignmentReassigner,
      # Layer 2: NotificationSupervisor
      {Cympho.Notifications.NotificationSupervisor, []},
      heartbeat_watchdog_child(),
      board_approval_executor_child(),
      scheduler_child(),
      # HTTP client for adapters and notifications
      {Finch, [name: Cympho.Finch] ++ Application.fetch_env!(:cympho, Cympho.Finch)},
      # Adapter system
      Cympho.Adapters.Registry,
      health_checker_child(),
      # Plugin system
      Cympho.Plugins.Registry,
      {Registry, keys: :unique, name: Cympho.Plugins.ProcessRegistry},
      {Cympho.Plugins.Supervisor, []},
      Cympho.Skills.Loader,
      Cympho.Skills.Resolver,
      # Skill hot-reload for development
      {Cympho.Skills.HotReloader, []},
      # Rate limiting (must precede Dispatcher: orphan recovery broadcasts
      # via BroadcastDedup, which owns an ETS table created in init/1).
      Cympho.RateLimiting.BroadcastDedup,
      Cympho.RateLimiting.IpRateLimiter,
      Cympho.RateLimiting.LoginRateLimiter,
      Cympho.RateLimiting.AgentActionLimiter,
      Cympho.WebhookDedup,
      Cympho.EventStore,
      # Operator-only memory of recent Monitor cleanup receipts (no DB).
      Cympho.Monitor.Storage,
      # Poller-backed VM and runtime measurements. DB-free and defensive, so it
      # runs in every environment.
      Cympho.Telemetry.Metrics,
      monitor_sampler_child(),
      Cympho.Orchestrator.Dispatcher,
      chat_dispatcher_child(),
      backlog_planner_child(),
      oversight_patrol_child(),
      decisions_executor_child(),
      execution_policy_advancer_child(),
      CymphoWeb.Endpoint
    ]

    children = Enum.reject(children, &is_nil/1)

    opts = [
      strategy: :one_for_one,
      max_restarts: 10,
      max_seconds: 10,
      name: Cympho.Supervisor
    ]

    :ok = Cympho.Native.LogFilter.install()

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        # Adapters.Registry now registers builtins from its own init/1, so the
        # late-binding call here was a redundant double-registration.
        # Routine triggers are scheduled in a task so a transient failure
        # doesn't take down boot.
        schedule_routine_triggers()
        restore_catalog_plugins()

        {:ok, pid}

      error ->
        error
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    CymphoWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # The executor subscribes to PubSub and queries the DB on every approval
  # event. In tests it has no sandbox connection, so any approval created by
  # an async test (most of them) would crash it; the supervisor would restart
  # it; eventually max-restarts would take down the whole tree (including
  # the Repo). Tests that exercise the executor opt in via `start_supervised`.
  defp board_approval_executor_child do
    if Application.get_env(:cympho, :start_board_approval_executor?, true) do
      Cympho.BoardApprovals.BoardApprovalActionExecutor
    end
  end

  defp import_transfer_sweeper_child do
    if Application.get_env(:cympho, :start_import_transfer_sweeper?, true) do
      Cympho.Companies.ImportTransferSweeper
    end
  end

  # The watchdog runs DB queries on a timer and on `check_now/0`. Same problem
  # as the executor: no sandbox in test env. Watchdog tests opt in.
  defp heartbeat_watchdog_child do
    if Application.get_env(:cympho, :start_heartbeat_watchdog?, true) do
      Cympho.HeartbeatEngine.Watchdog
    end
  end

  # The health checker runs DB queries on a timer (`:check_all`). Same problem
  # as the executor and watchdog: in test env it has no sandbox connection, and
  # repeated crashes blow up the supervisor restart budget and take down Repo.
  defp health_checker_child do
    if Application.get_env(:cympho, :start_health_checker?, true) do
      {Cympho.Adapters.HealthChecker, []}
    end
  end

  # Host readings for the operator Monitor, web-only releases included. Off
  # until an operator is configured; never started in test (tests opt in), and
  # the test check comes first so test builds never consult the allowlist.
  defp monitor_sampler_child do
    if Application.get_env(:cympho, :env) != :test and Cympho.Monitor.Access.enabled?() do
      Cympho.Monitor.Sampler
    end
  end

  defp scheduler_child do
    if Application.get_env(:cympho, :start_scheduler?, true) do
      Cympho.Scheduler
    end
  end

  # The chat dispatcher fails stale `reading` chat rows at boot and runs chat
  # turns. Same DB-query / sandbox constraint as the others; tests opt in via
  # `start_supervised`.
  defp chat_dispatcher_child do
    if Application.get_env(:cympho, :start_chat_dispatcher?, true) do
      Cympho.Chat.Dispatcher
    end
  end

  # The backlog planner runs periodic DB queries (Companies.list_companies,
  # active issue counts, mission goal counts) and writes wakes. Same test
  # constraint as the watchdog/executor: no Ecto sandbox connection in test
  # env. Tests opt in via Application.put_env or start_supervised.
  defp backlog_planner_child do
    if Application.get_env(:cympho, :start_backlog_planner?, true) do
      Cympho.Orchestrator.BacklogPlanner
    end
  end

  # The oversight patrol watches for stalled issues and wakes their
  # supervisor. Same DB-query / sandbox constraint as the others.
  defp oversight_patrol_child do
    if Application.get_env(:cympho, :start_oversight_patrol?, true) do
      Cympho.Oversight.Patrol
    end
  end

  # The decisions executor subscribes to a global PubSub topic and applies
  # side-effects on every Decision created. It writes to the DB and starts
  # tasks; tests opt in via `start_supervised` to control sandboxing.
  defp decisions_executor_child do
    if Application.get_env(:cympho, :start_decisions_executor?, true) do
      Cympho.Decisions.Executor
    end
  end

  # Auto-advances execution-policy stages flagged `auto_advance: true`.
  # Subscribes to `system:execution_policies` PubSub and uses the Repo via
  # `Issues.execution_policy_decision/3`, so it has the same sandbox-in-test
  # gating story as the other background GenServers above.
  defp execution_policy_advancer_child do
    if Application.get_env(:cympho, :start_execution_policy_advancer?, true) do
      Cympho.ExecutionPolicies.Advancer
    end
  end

  defp schedule_routine_triggers do
    if Application.get_env(:cympho, :schedule_routine_triggers?, true) do
      Task.Supervisor.start_child(
        Cympho.TaskSupervisor,
        fn -> Cympho.RoutineTriggers.schedule_all_triggers() end,
        restart: :temporary
      )
    end
  end

  defp restore_catalog_plugins do
    if Application.get_env(:cympho, :restore_catalog_plugins?, true) do
      Task.Supervisor.start_child(
        Cympho.TaskSupervisor,
        fn -> Cympho.Plugins.Runtime.restore_enabled_plugins() end,
        restart: :temporary
      )
    end
  end
end
