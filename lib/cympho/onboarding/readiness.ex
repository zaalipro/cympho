defmodule Cympho.Onboarding.Readiness do
  @moduledoc """
  The three checks setup runs before a new company may launch.

    * Installed: the runtime's program is found on this server.
    * Signed in: the program answers a one-line test prompt.
    * Can be priced: the spending limit can put a cost on every run, because
      the runtime reports its cost or prices were entered for its model. This
      is the hard stop's own rule (`Cympho.Finances.Pricing`).

  The first two touch the server, so they go through the prober set by
  `config :cympho, :readiness_prober` (default `Readiness.Shell`) and run only
  when the owner asks, never on mount. A result is kept for the runtime it was
  taken on (`key/2`): another program or model needs a new check. Pricing is
  decided from the form every time, so typing a price needs no new check.
  """

  require Logger

  alias Cympho.Adapters.Registry
  alias Cympho.Finances.Pricing

  @doc "True when `program` is found on this server."
  @callback installed?(adapter :: String.t(), program :: String.t(), source :: :agent | :server) ::
              boolean()

  @doc "True when `program` answers a one-line test prompt."
  @callback answers?(
              adapter :: String.t(),
              program :: String.t(),
              model :: String.t() | nil,
              source :: :agent | :server
            ) :: boolean()

  @probed ~w(claude_code codex)

  @doc """
  Runs the two server checks for `adapter` with the onboarding runtime
  `config` (`"command"`, `"model"`, `"pricing"`) and returns the result to keep
  in the draft. A runtime setup does not offer is never probed.
  """
  @spec check(String.t(), map()) :: map()
  def check(adapter, config) when adapter in @probed do
    prober = prober()
    program = program(adapter, config)
    source = if adapter == "claude_code" and present(config["command"]), do: :agent, else: :server
    installed = prober.installed?(adapter, program, source)
    signed_in = installed and prober.answers?(adapter, program, present(config["model"]), source)

    Logger.info("onboarding readiness checked",
      component: "onboarding",
      adapter: adapter,
      installed: installed,
      signed_in: signed_in
    )

    result(adapter, config, installed, signed_in)
  end

  def check(adapter, config), do: result(adapter, config, false, false)

  defp result(adapter, config, installed, signed_in) do
    %{"checked" => key(adapter, config), "installed" => installed, "signed_in" => signed_in}
  end

  @doc "The runtime a result belongs to: provider, command and model."
  @spec key(String.t(), map()) :: String.t()
  def key(adapter, config) do
    Enum.join([adapter, present(config["command"]) || "", present(config["model"]) || ""], "|")
  end

  @doc "True when `result` was taken on this runtime."
  def current?(%{"checked" => checked}, adapter, config), do: checked == key(adapter, config)
  def current?(_result, _adapter, _config), do: false

  @doc "True when every check passes for this runtime; Continue and launch need it."
  def ready?(%{"installed" => true, "signed_in" => true} = result, adapter, config) do
    current?(result, adapter, config) and priceable?(adapter, config)
  end

  def ready?(_result, _adapter, _config), do: false

  @doc "True when the spending limit can price every run of this runtime."
  @spec priceable?(String.t(), map()) :: boolean()
  def priceable?(adapter, config) do
    case module(adapter) do
      {:ok, module} ->
        Pricing.priceable?(module, config, Pricing.snapshot(config, adapter, config["model"]))

      :error ->
        false
    end
  end

  @doc """
  The program a run starts: Claude Code's configured command (the adapter's
  own order of sources), always `codex` for Codex.
  """
  def program("claude_code", config) do
    present(config["command"]) || Application.get_env(:cympho, :claude_code_command) ||
      present(System.get_env("CYMPHO_CLAUDE_COMMAND")) || "claude"
  end

  def program("codex", _config), do: "codex"
  def program(_adapter, _config), do: nil

  defp module(adapter) do
    Registry.lookup(String.to_existing_atom(adapter))
  rescue
    ArgumentError -> :error
  end

  defp prober, do: Application.get_env(:cympho, :readiness_prober, __MODULE__.Shell)

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil

  defmodule Shell do
    @moduledoc """
    Looks up commands without a shell on Linux and runs sign-in probes inside
    the runtime's sandbox. Other systems keep the original login shell probes.
    The signed-in probe sends one short prompt and gives up after 90 seconds.
    """
    @behaviour Cympho.Onboarding.Readiness

    alias Cympho.Adapters.{CodexAdapter, LocalSandbox}
    alias Cympho.RuntimePreflight

    @prompt "Reply with the single word: ready"
    @find_timeout_ms 5_000
    @answer_timeout_ms 90_000
    @output_limit 65_536

    @impl true
    def installed?(adapter, program, source) do
      if LocalSandbox.required?() do
        case adapter do
          "claude_code" -> RuntimePreflight.sandbox_command_found?(adapter, program, source)
          "codex" -> System.find_executable("codex") != nil
        end
      else
        shell_installed?(program)
      end
    end

    defp shell_installed?(program) do
      match?(
        {_output, 0},
        run("command -v -- #{shell_quote(program)} >/dev/null 2>&1", [], @find_timeout_ms)
      )
    end

    @impl true
    def answers?("claude_code" = adapter, program, model, source) do
      if LocalSandbox.required?(),
        do: claude_probe(program, model, source, @answer_timeout_ms),
        else: shell_answers?(adapter, program, model)
    end

    def answers?("codex" = adapter, program, model, _source) do
      if LocalSandbox.required?() do
        probe_result(CodexAdapter.probe(@prompt, model, timeout_ms: @answer_timeout_ms), adapter)
      else
        shell_answers?(adapter, program, model)
      end
    end

    def answers?(_adapter, _program, _model, _source), do: false

    @doc false
    def claude_probe(program, model, source, timeout) do
      deadline = System.monotonic_time(:millisecond) + timeout

      CodexAdapter.with_probe_worker(deadline, fn workspace, deadline, owner ->
        env =
          %{
            "ANTHROPIC_MODEL" => present(model),
            "ANTHROPIC_API_KEY" => present(Application.get_env(:cympho, :anthropic_api_key))
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        request = %{
          command: sandbox_command(program, source),
          operator_command?: source == :server,
          args: ["-p", "--bare", "--output-format", "json"],
          workspace: workspace,
          read_only?: true,
          env: env,
          stdin: {:prompt, @prompt <> "\n"},
          provider_file?: true,
          home: :disposable,
          output_limit: @output_limit
        }

        with {:ok, launch} <- LocalSandbox.prepare(request) do
          try do
            with {:ok, output, status} <-
                   CodexAdapter.probe_port(launch, deadline, owner, @output_limit) do
              claude_answer(output, status)
            end
          after
            LocalSandbox.cleanup(launch)
          end
        end
      end)
      |> probe_result("claude_code")
    end

    defp sandbox_command(program, :server) when is_binary(program) do
      if program != "" and not String.contains?(program, ["/", <<0>>]) do
        case System.find_executable(program) do
          nil -> program
          path -> Path.absname(path)
        end
      else
        program
      end
    end

    defp sandbox_command(program, _source), do: program

    defp claude_answer(output, status) do
      cond do
        LocalSandbox.setup_failure?(output, status) -> {:error, :sandbox_setup_failed}
        status != 0 -> {:error, :exited_nonzero}
        match?({:ok, %{"is_error" => true}}, last_json(output)) -> {:error, :answer_failed}
        true -> :ok
      end
    end

    defp probe_result(:ok, _adapter), do: true

    defp probe_result({:error, reason}, _adapter)
         when reason in [:answer_failed, :no_answer, :exited_nonzero],
         do: false

    defp probe_result({:error, reason}, adapter) when is_atom(reason) do
      Logger.warning("onboarding sign-in probe failed",
        component: "onboarding",
        adapter: adapter,
        reason: reason
      )

      false
    end

    defp shell_answers?("claude_code", program, model) do
      env = [
        {"ANTHROPIC_MODEL", model},
        {"ANTHROPIC_API_KEY", Application.get_env(:cympho, :anthropic_api_key)}
      ]

      script =
        "exec #{shell_quote(program)} -p --bare --output-format json #{shell_quote(@prompt)}"

      case run(script, env, @answer_timeout_ms) do
        {output, 0} -> not match?({:ok, %{"is_error" => true}}, last_json(output))
        _failed -> false
      end
    end

    defp shell_answers?("codex", program, model) do
      env = [
        {"OPENAI_API_KEY",
         Application.get_env(:cympho, :openai_api_key) || System.get_env("OPENAI_API_KEY")}
      ]

      model_args = if model, do: " --model #{shell_quote(model)}", else: ""

      script =
        "exec #{shell_quote(program)} exec --skip-git-repo-check --sandbox read-only --color never" <>
          model_args <> " #{shell_quote(@prompt)}"

      match?({_output, 0}, run(script, env, @answer_timeout_ms))
    end

    defp run(script, env, timeout) do
      env =
        Cympho.Adapters.ProcessAdapter.health_check_env()
        |> Map.new()
        |> Map.merge(Map.new(env, fn {key, value} -> {key, present(value)} end))
        |> Enum.to_list()

      task =
        Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn ->
          System.cmd("bash", ["-lc", ~s(source "$HOME/.cld" 2>/dev/null || true; ) <> script],
            cd: System.tmp_dir!(),
            env: env,
            stderr_to_stdout: true
          )
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _timeout_or_crash -> :failed
      end
    end

    defp last_json(output) do
      output |> String.split("\n", trim: true) |> List.last("") |> Jason.decode()
    end

    defp shell_quote(value), do: "'" <> String.replace(value, "'", ~S('\'')) <> "'"

    defp present(value) when is_binary(value) and value != "", do: value
    defp present(_value), do: nil
  end

  defmodule Fake do
    @moduledoc """
    The test prober (`config/test.exs`). It runs nothing and answers from the
    program name: "missing" is not installed, "refused" does not answer. Each
    call is reported to the calling process and its `$callers`, so a test can
    prove when a check ran.
    """
    @behaviour Cympho.Onboarding.Readiness

    @impl true
    def installed?(_adapter, program, _source) do
      notify({:readiness_prober, :installed?, program})
      not String.contains?(program, "missing")
    end

    @impl true
    def answers?(adapter, program, _model, _source) do
      notify({:readiness_prober, :answers?, adapter})
      not String.contains?(program, "refused")
    end

    defp notify(message) do
      Enum.each([self() | Process.get(:"$callers", [])], &send(&1, message))
    end
  end
end
