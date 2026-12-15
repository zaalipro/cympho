defmodule Cympho.RuntimeConfigurationTest do
  use ExUnit.Case, async: false

  @runtime_env %{
    "APP_HOST" => "cympho.example.test",
    "PREVIEW_HOST" => "preview.example.test",
    "DATABASE_URL" => "ecto://cympho:secret@localhost/cympho_test",
    "CYMPHO_ENCRYPTION_KEY" => String.duplicate("e", 32),
    "CYMPHO_USER_JWT_SECRET" => String.duplicate("u", 32),
    "CYMPHO_AGENT_JWT_SECRET" => String.duplicate("a", 32),
    "CYMPHO_IMPORT_SPOOL_DIR" => "/var/lib/cympho/import-transfers"
  }

  @profile_env ~w(CYMPHO_RESOURCE_PROFILE CYMPHO_MAX_CONCURRENT_AGENTS CYMPHO_MAX_LOCAL_AGENT_RUNS CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB CYMPHO_FINCH_POOL_SIZE POOL_SIZE CYMPHO_UPLOADS_DIR CYMPHO_LOCAL_SANDBOX_TOOL_ROOTS CYMPHO_GOAL_RUN_ACTIVATION_ENABLED S3_BUCKET S3_HOST S3_SCHEME S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION)

  @tag :goal_activation_gate
  test "goal run activation defaults off and accepts only explicit opt-ins in every environment" do
    key = "CYMPHO_GOAL_RUN_ACTIVATION_ENABLED"

    for env <- [:prod, :dev, :test] do
      assert read_runtime_config(%{}, env)[:cympho][:goal_run_activation_enabled?] == false

      for value <- ["", "false", "0", "on", "True", "YES", "true "] do
        config = read_runtime_config(%{key => value}, env)
        assert config[:cympho][:goal_run_activation_enabled?] == false
      end

      for value <- ["1", "true", "TRUE", "yes"] do
        config = read_runtime_config(%{key => value}, env)
        assert config[:cympho][:goal_run_activation_enabled?] == true
      end
    end
  end

  test "web-only production release refuses local launches and verifies effective settings" do
    previous = System.get_env("CYMPHO_WEB_ONLY")

    on_exit(fn ->
      if previous,
        do: System.put_env("CYMPHO_WEB_ONLY", previous),
        else: System.delete_env("CYMPHO_WEB_ONLY")
    end)

    System.put_env("CYMPHO_WEB_ONLY", "0")
    refute Config.Reader.read!("config/prod.exs", env: :prod)[:cympho][:web_only?]
    System.put_env("CYMPHO_WEB_ONLY", "1")
    prod = Config.Reader.read!("config/prod.exs", env: :prod)[:cympho]
    System.delete_env("CYMPHO_WEB_ONLY")

    disabled = ~w(dispatcher_recover_on_boot? start_health_checker? start_heartbeat_watchdog?
                  start_backlog_planner? start_oversight_patrol? start_scheduler?
                  schedule_routine_triggers? llm_router_enabled?)a

    assert prod[:web_only?] == true
    assert prod[:orchestrator][:enabled] == false
    assert prod[:agent_heartbeat][:delegate_to_dispatcher] == true
    for key <- disabled, do: assert(prod[key] == false)

    keys = [:web_only?, :orchestrator, :agent_heartbeat, :goal_run_activation_enabled? | disabled]
    previous_config = Application.get_all_env(:cympho)

    on_exit(fn ->
      for key <- [:codex_bwrap_path | keys] do
        case Keyword.fetch(previous_config, key) do
          {:ok, value} -> Application.put_env(:cympho, key, value)
          :error -> Application.delete_env(:cympho, key)
        end
      end
    end)

    for {key, value} <- Keyword.take(prod, keys), do: Application.put_env(:cympho, key, value)
    runtime = read_runtime_config(%{"CYMPHO_GOAL_RUN_ACTIVATION_ENABLED" => "1"})[:cympho]

    for {key, value} <- Keyword.take(runtime, [:goal_run_activation_enabled?, :web_only?]),
        do: Application.put_env(:cympho, key, value)

    Application.put_env(:cympho, :codex_bwrap_path, "/bin/sh")
    refute Cympho.GoalRuns.activation_enabled?()
    refute Cympho.Orchestrator.Dispatcher.enabled?()
    assert is_nil(Cympho.Adapters.Bubblewrap.binary())
    assert {:error, :local_isolation_unavailable} = Cympho.Adapters.LocalSandbox.prepare(%{})
    check = &Cympho.Release.check_local_cli_isolation!/0
    assert {:ok, "local agents: disabled\n"} = ExUnit.CaptureIO.with_io(check)

    for {key, value} <- [{:orchestrator, [enabled: true]}, {:start_health_checker?, true}] do
      Application.put_env(:cympho, key, value)
      assert_raise RuntimeError, check
      Application.put_env(:cympho, key, prod[key])
    end
  end

  test "local sandbox tool roots accept only absolute entries and retain their order" do
    config =
      read_runtime_config(%{"CYMPHO_LOCAL_SANDBOX_TOOL_ROOTS" => ":/opt/node::/opt/tools:"})

    assert config[:cympho][:local_sandbox_tool_roots] == ["/opt/node", "/opt/tools"]
    refute Keyword.has_key?(read_runtime_config(%{})[:cympho], :local_sandbox_tool_roots)

    assert_raise RuntimeError, ~r/CYMPHO_LOCAL_SANDBOX_TOOL_ROOTS.*absolute/, fn ->
      read_runtime_config(%{"CYMPHO_LOCAL_SANDBOX_TOOL_ROOTS" => "/opt/node:relative"})
    end
  end

  test "low resource profile bounds DB, HTTP, and agent concurrency together" do
    config = read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "low"})
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :resource_profile) == "low"
    assert Keyword.fetch!(cympho, :orchestrator)[:max_concurrent_agents] == 1

    assert Keyword.fetch!(cympho, :runtime_admission) == [
             max_total_runs: 1,
             max_local_runs: 1,
             memory_reserve_bytes: 384 * 1024 * 1024,
             memory_check?: true
           ]

    assert Keyword.fetch!(cympho, Cympho.Repo)[:pool_size] == 5

    assert Keyword.fetch!(cympho, Cympho.Finch)[:pools] == [
             default: [size: 2]
           ]
  end

  test "explicit positive limits override the named profile" do
    config =
      read_runtime_config(%{
        "CYMPHO_RESOURCE_PROFILE" => "low",
        "CYMPHO_MAX_CONCURRENT_AGENTS" => "4",
        "CYMPHO_MAX_LOCAL_AGENT_RUNS" => "3",
        "CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB" => "512",
        "CYMPHO_FINCH_POOL_SIZE" => "7",
        "POOL_SIZE" => "9"
      })

    cympho = Keyword.fetch!(config, :cympho)
    assert Keyword.fetch!(cympho, :orchestrator)[:max_concurrent_agents] == 4

    assert Keyword.fetch!(cympho, :runtime_admission) == [
             max_total_runs: 4,
             max_local_runs: 3,
             memory_reserve_bytes: 512 * 1024 * 1024,
             memory_check?: true
           ]

    assert Keyword.fetch!(cympho, Cympho.Repo)[:pool_size] == 9
    assert Keyword.fetch!(cympho, Cympho.Finch)[:pools] == [default: [size: 7]]
  end

  test "a smaller total override clamps the profile local default without hiding explicit errors" do
    config =
      read_runtime_config(%{
        "CYMPHO_RESOURCE_PROFILE" => "balanced",
        "CYMPHO_MAX_CONCURRENT_AGENTS" => "1"
      })

    cympho = Keyword.fetch!(config, :cympho)
    assert Keyword.fetch!(cympho, :runtime_admission)[:max_local_runs] == 1

    assert_raise RuntimeError, ~r/CYMPHO_MAX_LOCAL_AGENT_RUNS must not exceed/, fn ->
      read_runtime_config(%{
        "CYMPHO_RESOURCE_PROFILE" => "balanced",
        "CYMPHO_MAX_CONCURRENT_AGENTS" => "1",
        "CYMPHO_MAX_LOCAL_AGENT_RUNS" => "2"
      })
    end
  end

  test "production can place local uploads outside the release payload" do
    config = read_runtime_config(%{"CYMPHO_UPLOADS_DIR" => "/var/lib/cympho/uploads"})
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :uploads_dir) == "/var/lib/cympho/uploads"
  end

  test "production requires an absolute import transfer spool" do
    config = read_runtime_config(%{"CYMPHO_IMPORT_SPOOL_DIR" => "/srv/cympho/imports"})
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :company_import_transfer_spool_root) ==
             "/srv/cympho/imports"

    assert_raise RuntimeError, ~r/CYMPHO_IMPORT_SPOOL_DIR must be set/, fn ->
      read_runtime_config(%{"CYMPHO_IMPORT_SPOOL_DIR" => nil})
    end

    assert_raise RuntimeError, ~r/CYMPHO_IMPORT_SPOOL_DIR must be an absolute path/, fn ->
      read_runtime_config(%{"CYMPHO_IMPORT_SPOOL_DIR" => "tmp/imports"})
    end

    assert_raise RuntimeError, ~r/CYMPHO_IMPORT_SPOOL_DIR must be an absolute path/, fn ->
      read_runtime_config(%{"CYMPHO_IMPORT_SPOOL_DIR" => "  "})
    end

    for unsafe_path <- [
          "/tmp/cympho-imports",
          "/opt/cympho/current/import-transfers",
          "/opt/cympho/releases/20260826/import-transfers"
        ] do
      assert_raise RuntimeError,
                   ~r/CYMPHO_IMPORT_SPOOL_DIR must stay outside temporary and release payload paths/,
                   fn -> read_runtime_config(%{"CYMPHO_IMPORT_SPOOL_DIR" => unsafe_path}) end
    end
  end

  test "invalid profile and non-positive overrides fail fast" do
    assert_raise RuntimeError, ~r/CYMPHO_RESOURCE_PROFILE must be/, fn ->
      read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "tiny"})
    end

    assert_raise RuntimeError, ~r/CYMPHO_MAX_CONCURRENT_AGENTS must be a positive integer/, fn ->
      read_runtime_config(%{
        "CYMPHO_RESOURCE_PROFILE" => "low",
        "CYMPHO_MAX_CONCURRENT_AGENTS" => "0"
      })
    end

    for {name, message} <- [
          {"CYMPHO_MAX_LOCAL_AGENT_RUNS", "CYMPHO_MAX_LOCAL_AGENT_RUNS"},
          {"CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB", "CYMPHO_LOCAL_AGENT_MEMORY_RESERVE_MB"}
        ] do
      assert_raise RuntimeError, ~r/#{message} must be a positive integer/, fn ->
        read_runtime_config(%{name => "0"})
      end
    end

    assert_raise RuntimeError, ~r/CYMPHO_MAX_LOCAL_AGENT_RUNS must not exceed/, fn ->
      read_runtime_config(%{
        "CYMPHO_MAX_CONCURRENT_AGENTS" => "2",
        "CYMPHO_MAX_LOCAL_AGENT_RUNS" => "3"
      })
    end
  end

  test "throughput derives the same effective total used by the dispatcher" do
    config = read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "throughput"})
    cympho = Keyword.fetch!(config, :cympho)

    admission = Keyword.fetch!(cympho, :runtime_admission)
    expected_total = min(max(:erlang.system_info(:schedulers_online) * 2, 4), 32)

    assert Keyword.fetch!(cympho, :orchestrator)[:max_concurrent_agents] == expected_total
    assert admission[:max_total_runs] == expected_total

    assert Keyword.delete(admission, :max_total_runs) == [
             max_local_runs: 4,
             memory_reserve_bytes: 1_536 * 1024 * 1024,
             memory_check?: true
           ]
  end

  test "balanced profile carries the local slot and memory reserve defaults" do
    config = read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "balanced"})
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :runtime_admission) == [
             max_total_runs: 3,
             max_local_runs: 2,
             memory_reserve_bytes: 768 * 1024 * 1024,
             memory_check?: true
           ]
  end

  test "test runtime uses deterministic slot-only admission" do
    config = read_runtime_config(%{}, :test)
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :runtime_admission) == [
             max_total_runs: 3,
             max_local_runs: 3,
             memory_reserve_bytes: 1,
             memory_check?: false
           ]
  end

  test "test runtime keeps its deterministic local cap coherent with a low total profile" do
    config = read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "low"}, :test)
    cympho = Keyword.fetch!(config, :cympho)

    assert Keyword.fetch!(cympho, :runtime_admission) == [
             max_total_runs: 1,
             max_local_runs: 1,
             memory_reserve_bytes: 1,
             memory_check?: false
           ]
  end

  test "test throughput keeps dispatcher and admission totals coherent" do
    config = read_runtime_config(%{"CYMPHO_RESOURCE_PROFILE" => "throughput"}, :test)
    cympho = Keyword.fetch!(config, :cympho)
    expected_total = min(max(:erlang.system_info(:schedulers_online) * 2, 4), 32)

    assert Keyword.fetch!(cympho, :orchestrator)[:max_concurrent_agents] == expected_total
    assert Keyword.fetch!(cympho, :runtime_admission)[:max_total_runs] == expected_total
  end

  test "production config succeeds when PREVIEW_HOST is unset and disables previews" do
    config = read_runtime_config(%{"PREVIEW_HOST" => nil})
    cympho = Keyword.fetch!(config, :cympho)
    assert Keyword.fetch!(cympho, :preview_host) == nil
  end

  test "production config treats empty PREVIEW_HOST as disabled" do
    config = read_runtime_config(%{"PREVIEW_HOST" => ""})
    cympho = Keyword.fetch!(config, :cympho)
    assert Keyword.fetch!(cympho, :preview_host) == nil
  end

  test "production config rejects PREVIEW_HOST matching APP_HOST when set" do
    assert_raise RuntimeError, ~r/PREVIEW_HOST must use a different origin from APP_HOST/, fn ->
      read_runtime_config(%{"PREVIEW_HOST" => "cympho.example.test"})
    end
  end

  test "S3 config from S3_BUCKET downloads through ExAws' Req client" do
    config =
      read_runtime_config(%{
        "S3_BUCKET" => "runtime-bucket",
        "AWS_ACCESS_KEY_ID" => "AKIDTEST",
        "AWS_SECRET_ACCESS_KEY" => "test-secret"
      })

    cympho = Keyword.take(config[:cympho], [:s3_bucket, :s3_host, :s3_scheme])
    ex_aws = Keyword.put(config[:ex_aws], :req_opts, plug: {Req.Test, __MODULE__})

    saved =
      for {app, kv} <- [cympho: cympho, ex_aws: ex_aws],
          {key, _} <- kv,
          do: {app, key, Application.fetch_env(app, key)}

    on_exit(fn ->
      for {app, key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(app, key, v)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    for {app, kv} <- [cympho: cympho, ex_aws: ex_aws],
        {key, value} <- kv,
        do: Application.put_env(app, key, value)

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:s3, conn.scheme, conn.host, conn.request_path})
      Plug.Conn.send_resp(conn, 200, "hello")
    end)

    assert Cympho.Attachments.Storage.S3Storage.read_file("issue/k.txt") == {:ok, "hello"}
    assert_received {:s3, :https, "s3.amazonaws.com", "/runtime-bucket/issue/k.txt"}
  end

  defp read_runtime_config(overrides, environment \\ :prod) do
    names = Map.keys(@runtime_env) ++ @profile_env
    previous = Map.new(names, &{&1, System.get_env(&1)})

    try do
      Enum.each(names, &System.delete_env/1)

      Enum.each(Map.merge(@runtime_env, overrides), fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      Config.Reader.read!("config/runtime.exs", env: environment)
    after
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end
  end
end
