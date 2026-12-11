defmodule Cympho.Adapters.ClaudeCodeAdapter do
  @moduledoc """
  Adapter for Anthropic Claude Code CLI.

  Runs agents via the local Claude CLI with JSON output and structured messaging.
  """

  @behaviour Cympho.Adapters.Adapter

  @impl true
  def execution_class, do: :local_process

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.AgentRunner

  @impl true
  def run(issue, agent_id, recipient_pid, opts) when is_pid(recipient_pid) do
    AgentRunner.run(issue, agent_id, recipient_pid, opts)
  end

  @impl true
  def health_check(config) do
    case LocalSandbox.missing_prerequisite() do
      nil -> command_health(config)
      message -> %{status: :degraded, message: message, checked_at: DateTime.utc_now()}
    end
  end

  defp command_health(config) do
    api_key = get_api_key(config)
    command = get_command(config)
    has_claude = command_available?(command)
    command_supplies_env? = configured_command?(config)

    cond do
      missing_api_key?(api_key) and not command_supplies_env? and not has_claude ->
        %{
          status: :unhealthy,
          message: "#{command} CLI not found and API key not configured",
          checked_at: DateTime.utc_now()
        }

      missing_api_key?(api_key) and not command_supplies_env? ->
        %{
          status: :degraded,
          message: "#{command} CLI available but API key not configured",
          checked_at: DateTime.utc_now()
        }

      not has_claude ->
        %{
          status: :degraded,
          message: "API key configured but #{command} CLI not found in PATH",
          checked_at: DateTime.utc_now()
        }

      true ->
        %{status: :healthy, message: "#{command} CLI available", checked_at: DateTime.utc_now()}
    end
  end

  @impl true
  def config_schema do
    [
      %{
        key: :api_key,
        type: :string,
        required: false,
        default: nil,
        description: "ANTHROPIC_API_KEY for Claude CLI (defaults to system env)"
      },
      %{
        key: :stall_timeout,
        type: :integer,
        required: false,
        default: 300_000,
        description: "Milliseconds before killing hung process (default 300000 / 5 min)"
      },
      %{
        key: :cwd,
        type: :string,
        required: false,
        default: nil,
        description: "Working directory for Claude CLI (defaults to workspace path)"
      },
      %{
        key: :command,
        type: :string,
        required: false,
        default: "claude",
        description: "CLI command to run (for example cz or cm)"
      },
      %{
        key: :resume,
        type: :boolean,
        required: false,
        default: false,
        description:
          "Resume a multi-turn session only when the run cwd is scoped to this issue workspace"
      }
    ]
  end

  @impl true
  def name, do: "Claude Code"

  @impl true
  def type, do: :claude_code

  # The CLI's JSON envelope carries `total_cost_usd`.
  @impl true
  def usage_reporting(_config), do: :cost

  @impl true
  def available?(config) do
    is_nil(LocalSandbox.missing_prerequisite()) and available_without_sandbox?(config)
  end

  defp available_without_sandbox?(config) do
    api_key = get_api_key(config)
    command = get_command(config)
    has_key = not is_nil(api_key) and api_key != ""
    has_command = command_available?(command)
    command_supplies_env? = configured_command?(config)
    has_key or (has_command and command_supplies_env?)
  end

  @impl true
  def available? do
    available?(%{})
  end

  @impl true
  def unavailable_reason(_config) do
    LocalSandbox.missing_prerequisite() ||
      "api_key is required unless a Claude-compatible wrapper command is configured and installed"
  end

  @impl true
  def validate_config(config) do
    with :ok <- validate_stall_timeout(config_value(config, :stall_timeout)),
         :ok <- validate_cwd(config_value(config, :cwd)),
         :ok <- validate_resume(config_value(config, :resume)),
         :ok <- validate_command(config_value(config, :command)) do
      :ok
    end
  end

  defp config_value(config, key) when is_map(config) and is_atom(key) do
    case Map.fetch(config, key) do
      {:ok, value} -> value
      :error -> Map.get(config, Atom.to_string(key))
    end
  end

  defp config_value(_config, _key), do: nil

  defp get_api_key(config) do
    config[:api_key] || config["api_key"] ||
      Application.get_env(:cympho, :anthropic_api_key)
  end

  defp get_command(config) do
    config[:command] || config["command"] ||
      Application.get_env(:cympho, :claude_code_command) ||
      System.get_env("CYMPHO_CLAUDE_COMMAND") ||
      "claude"
  end

  defp missing_api_key?(api_key), do: is_nil(api_key) or api_key == ""

  defp configured_command?(config) do
    command =
      config[:command] ||
        config["command"] ||
        Application.get_env(:cympho, :claude_code_command) ||
        System.get_env("CYMPHO_CLAUDE_COMMAND")

    command not in [nil, "", "claude"]
  end

  defp command_available?(command) do
    System.find_executable(command) != nil
  end

  defp validate_command(nil), do: :ok

  defp validate_command(command) when is_binary(command) do
    if command =~ ~r/[\s;|&$`<>(){}\n]/ do
      {:error, "command must be a single executable name without metacharacters"}
    else
      :ok
    end
  end

  defp validate_command(_),
    do: {:error, "command must be a single executable name without metacharacters"}

  defp validate_stall_timeout(nil), do: :ok

  defp validate_stall_timeout(timeout) when is_integer(timeout) and timeout > 0 do
    if timeout > 3_600_000 do
      {:error, "stall_timeout must be less than 1 hour (3600000ms)"}
    else
      :ok
    end
  end

  defp validate_stall_timeout(_), do: {:error, "stall_timeout must be a positive integer"}

  defp validate_cwd(nil), do: :ok

  defp validate_cwd(path) when is_binary(path) do
    if File.dir?(path) do
      :ok
    else
      {:error, "cwd must be a valid directory path"}
    end
  end

  defp validate_cwd(_), do: {:error, "cwd must be a string"}

  defp validate_resume(nil), do: :ok
  defp validate_resume(val) when is_boolean(val), do: :ok
  defp validate_resume(_), do: {:error, "resume must be a boolean"}
end
