defmodule Cympho.Native.Loop do
  @moduledoc """
  The Native run worker: turns sagents events into the orchestrator's messages
  and sends exactly one terminal message. Every sagents call and database write
  after `Broker.open/2` runs in a helper step, so cancel, the run deadline and
  monitor `:DOWN`s are read while it runs.
  """

  require Logger

  alias Cympho.Native.{Broker, Failures, Middleware, Run, Server, Todos, Usage}
  alias Cympho.Adapters.RunDeadline
  alias Cympho.HeartbeatEngine
  alias Cympho.Secrets.Redaction
  alias LangChain.{LangChainError, Message}

  @continue "Continue from the current state. Continue the task and preserve completed work."

  @spec run(reference(), map(), String.t(), pid(), keyword()) :: :ok
  def run(session_id, issue, agent_id, recipient, opts) do
    started = opts[:started_at] || System.monotonic_time(:millisecond)
    worker = self()
    send(recipient, {:session_started, session_id})

    case Run.new(session_id, issue, agent_id, recipient, Keyword.put(opts, :started_at, started)) do
      {:ok, run} ->
        prepare(run, issue, agent_id, opts, worker)

      {:error, reason} ->
        send(recipient, {:turn_ended_with_error, session_id, reason})
        :ok
    end
  end

  defp prepare(run, issue, agent_id, opts, worker) do
    parts = Middleware.prompt_parts(run)
    run = %{run | system_prompt: Middleware.render_prompt(parts)}
    deadline = RunDeadline.new(max(Run.remaining_ms(run), 1), max(Run.remaining_ms(run), 1))

    case budget(run, parts, issue, agent_id, opts) do
      {:ok, run, prompt, meta} ->
        Cympho.PromptTelemetry.attach_to_run(opts, prompt, %{
          "adapter" => "native",
          omissions: meta.omissions
        })

        sid = run.session_id

        receive do
          {:cancel_session, ^sid, reason} -> early_end(run, {:cancelled, reason})
        after
          0 ->
            if RunDeadline.expired(deadline),
              do: early_end(run, Failures.timeout(run.defaults.timeout_sec)),
              else: open(run, deadline, prompt, opts, worker)
        end

      {:error, reason} ->
        early_end(run, reason)
    end
  end

  defp budget(run, parts, issue, agent_id, opts) do
    case build_prompt(run, issue, agent_id, opts) do
      {:error, {:prompt_input_budget_exceeded, _}} when parts.notes != "" ->
        run = %{run | system_prompt: Middleware.render_prompt(parts, notes?: false)}
        build_prompt(run, issue, agent_id, opts)

      other ->
        other
    end
  end

  defp build_prompt(run, issue, agent_id, opts) do
    case Server.build_agent(run, nil) do
      {:ok, idle_agent} -> budget_prompt(run, idle_agent, issue, agent_id, opts)
      _error -> {:error, Failures.unexpected("could not start")}
    end
  end

  defp budget_prompt(run, idle_agent, issue, agent_id, opts) do
    additions = byte_size(idle_agent.assembled_system_prompt || "")

    budget_opts =
      opts
      |> Keyword.put(:adapter_additions_bytes, additions)
      |> then(
        &if is_integer(get_in(opts, [:prompt_meta, :budget_bytes])),
          do: Keyword.put(&1, :input_budget_bytes, opts[:prompt_meta].budget_bytes),
          else: &1
      )

    case Cympho.AgentPrompt.build_budgeted(issue, agent_id, budget_opts) do
      {:ok, prompt, meta} -> {:ok, run, prompt, meta}
      {:error, reason} -> {:error, reason}
    end
  end

  defp early_end(run, reason) do
    send(run.recipient, {:turn_ended_with_error, run.session_id, reason})
    Run.debug(run, "native run finished")
  end

  defp open(run, deadline, prompt, opts, worker) do
    case open_entry(run, worker) do
      {:ok, owner} ->
        run = %{run | owner: owner}
        id = Run.server_id(run)

        state = %{
          run: run,
          id: id,
          owner: owner,
          worker: worker,
          monitors: monitor_all([Process.whereis(Broker)]),
          generation: [],
          deadline: deadline,
          seen_running?: false,
          steps_used: 0,
          final_text: nil,
          todos: nil,
          todos_md: nil,
          step: nil,
          side: nil,
          reports: Usage.new(),
          prompt: prompt,
          submitted?: false,
          released?: false,
          limited?: false,
          grace: opts[:cancel_grace_ms] || 1_200,
          report_to: opts[:usage_report_to]
        }

        state
        |> step(:start, fn -> Server.start_run(run, worker, owner) end)
        |> loop()

      {:error, :busy} ->
        early_end(run, Failures.unexpected("busy"))

      {:error, :unavailable} ->
        early_end(run, Failures.unexpected("could not start"))
    end
  end

  # The Broker may be down or restarting; its exit means it could not open the run.
  defp open_entry(run, worker) do
    Broker.open(run, worker)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp monitor_all(pids), do: for(pid <- pids, is_pid(pid), do: Process.monitor(pid))

  # --- Helper steps ---

  defp step(state, :publish, fun),
    do: %{state | side: Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fun)}

  defp step(state, kind, fun),
    do: %{state | step: {kind, Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fun)}}

  defp step_done(state, :start, {:ok, %{server: server, sup: sup}}) do
    state = %{state | generation: monitor_all([server, sup])}
    guarded(state, &submit(&1, state.prompt))
  end

  defp step_done(state, :start, _result), do: fail(state, Failures.unexpected("could not start"))
  defp step_done(state, :submit, :ok), do: loop(%{state | submitted?: true})
  defp step_done(state, :sync, :ok), do: continue(state)

  defp step_done(state, :release, :ok), do: complete(%{state | released?: true})

  defp step_done(state, _kind, _result), do: fail(state, Failures.unexpected(broken(state)))

  # A successful run ends only after the active to-do publication and any newer
  # snapshot have been written, so the issue document matches the conversation.
  defp complete(state) do
    case publish(state) do
      %{side: nil} = state -> completed(state)
      state -> loop(state)
    end
  end

  defp completed(state) do
    quietly(fn -> Broker.close(state.id, state.owner) end)
    report_usage(state)

    send(
      state.run.recipient,
      {:turn_completed, state.run.session_id,
       %{
         "result" => String.trim(state.final_text || ""),
         "usage" => Usage.to_map(state.run.usage),
         "content" => []
       }}
    )

    Run.debug(state.run, "native run finished")
  end

  defp broken(%{submitted?: true}), do: "exit"
  defp broken(_state), do: "could not start"

  defp submit(state, text) do
    id = state.id

    state
    |> step(:submit, fn -> Sagents.AgentServer.add_message(id, Message.new_user!(text)) end)
    |> loop()
  end

  defp guarded(state, fun) do
    sid = state.run.session_id

    receive do
      {:cancel_session, ^sid, reason} -> stop(state, {:cancelled, reason})
    after
      0 ->
        if RunDeadline.expired(state.deadline),
          do: stop(state, Failures.timeout(state.run.defaults.timeout_sec)),
          else: fun.(state)
    end
  end

  defp continue(state) do
    if state.steps_used >= state.run.options.max_steps,
      do: limit(state),
      else: guarded(state, &submit(&1, @continue))
  end

  # Like complete/1: the step-limit failure waits for the newest to-do snapshot.
  defp limit(state) do
    case publish(state) do
      %{side: nil} = state -> fail(state, Failures.step_limit())
      state -> loop(%{state | limited?: true})
    end
  end

  # --- Receive loop ---

  defp loop(state) do
    if RunDeadline.expired(state.deadline) do
      stop(state, Failures.timeout(state.run.defaults.timeout_sec))
    else
      id = state.id
      sid = state.run.session_id

      receive do
        {ref, result} when is_reference(ref) ->
          reply(state, ref, result)

        {:DOWN, ref, :process, _pid, reason} ->
          down(state, ref, reason)

        {:agent, event} ->
          event(state, event)

        {:native_tool_bytes, ^id, n} when is_integer(n) ->
          loop(observe(state, n))

        {:cancel_session, ^sid, reason} ->
          stop(state, {:cancelled, reason})

        _other ->
          loop(state)
      after
        RunDeadline.wait_ms(state.deadline) -> loop(state)
      end
    end
  end

  defp reply(state, ref, result) do
    case state do
      %{step: {kind, %Task{ref: ^ref}}} ->
        Process.demonitor(ref, [:flush])
        step_done(%{state | step: nil}, kind, result)

      %{side: %Task{ref: ^ref}} ->
        Process.demonitor(ref, [:flush])
        side_done(%{state | side: nil}, result)

      _ ->
        loop(state)
    end
  end

  defp down(state, ref, reason) do
    case state do
      %{step: {kind, %Task{ref: ^ref}}} ->
        step_done(%{state | step: nil}, kind, {:exit, reason})

      %{side: %Task{ref: ^ref}} ->
        side_done(%{state | side: nil}, {:error, {:exit, reason}})

      _ ->
        if ref in state.monitors or ref in state.generation,
          do: fail(state, Failures.unexpected("exit")),
          else: loop(state)
    end
  end

  defp side_done(state, result) do
    with {:error, _reason} <- result do
      Logger.warning("native todos not saved",
        component: "native_agent",
        issue_id: state.run.issue_id
      )
    end

    cond do
      state.released? -> complete(state)
      state.limited? -> limit(state)
      true -> loop(publish(state))
    end
  end

  defp event(state, {:status_changed, :running, _}), do: loop(%{state | seen_running?: true})

  defp event(%{seen_running?: true} = state, {:status_changed, :idle, _}) do
    if String.trim(state.final_text || "") == "" do
      fail(state, Failures.no_output())
    else
      run = state.run
      Enum.each(state.generation, &Process.demonitor(&1, [:flush]))

      %{state | seen_running?: false, generation: []}
      |> step(:release, fn -> Server.release_run(run) end)
      |> loop()
    end
  end

  defp event(
         %{seen_running?: true} = state,
         {:status_changed, :error, %LangChainError{type: "exceeded_max_runs"}}
       ) do
    state = %{state | steps_used: state.steps_used + 10, seen_running?: false, final_text: nil}

    case state.todos do
      nil ->
        continue(state)

      todos ->
        run = state.run
        state |> step(:sync, fn -> Todos.sync(run, todos) end) |> loop()
    end
  end

  defp event(%{seen_running?: true} = state, {:status_changed, :error, reason}),
    do: fail(state, Failures.classify(reason, Broker.last_provider_response(state.id)))

  defp event(%{seen_running?: true} = state, {:status_changed, s, _})
       when s in [:interrupted, :paused, :cancelled],
       do: fail(state, Failures.unexpected(Atom.to_string(s)))

  defp event(state, {:llm_message, %Message{role: :assistant} = msg}) do
    text = Redaction.redact_term(Message.answer_content(msg) || "", state.run.secrets)
    loop(observe(%{state | final_text: text}, byte_size(text)))
  end

  defp event(state, {:user_request_completed, %{token_usage: usage}}) do
    Usage.add(state.reports, state.run.provider, usage)
    loop(state)
  end

  defp event(state, {:todos_updated, todos}), do: loop(publish(%{state | todos: todos}))
  defp event(state, {:agent_shutdown, _}), do: fail(state, Failures.unexpected("shutdown"))
  defp event(state, _other), do: loop(state)

  defp observe(state, n) do
    %{
      state
      | deadline:
          RunDeadline.observe_bytes(state.deadline, n, state.run.session_id, state.run.recipient)
    }
  end

  defp publish(%{side: nil, todos: todos, run: %{options: %{todos: true}} = run} = state)
       when is_list(todos) do
    md = Todos.to_markdown(todos)

    if md != state.todos_md do
      %{state | todos_md: md}
      |> step(:publish, fn -> Todos.publish(run.issue_id, todos, run.secrets) end)
    else
      state
    end
  end

  defp publish(state), do: state

  # --- Endings ---

  defp stop(state, reason) do
    quietly(fn -> Broker.revoke(state.id, state.owner) end)
    id = state.id

    task =
      Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn -> Sagents.AgentServer.cancel(id) end)

    Task.yield(task, state.grace) || Task.shutdown(task, :brutal_kill)
    finish(state, reason)
  end

  defp fail(state, reason) do
    quietly(fn -> Broker.revoke(state.id, state.owner) end)
    finish(state, reason)
  end

  # After a Broker restart the id may belong to a new run; stop only this run's tree.
  defp owned?(%{id: id, owner: owner}), do: match?(%Run{owner: ^owner}, Broker.run(id))

  defp finish(state, reason) do
    %{run: run, id: id} = state
    if owned?(state), do: Broker.force_stop(id)
    if state.side, do: Task.shutdown(state.side, :brutal_kill)

    case state.step do
      {:start, task} ->
        Task.yield(task, :infinity)
        if owned?(state), do: Broker.force_stop(id)

      {_kind, task} ->
        Task.shutdown(task, :brutal_kill)

      nil ->
        :ok
    end

    # The worker's own table still lists runners when the Broker died with its list.
    local = :ets.select(run.helpers, [{{{:runner, :"$1"}, :_}, [], [:"$1"]}])
    Enum.each(local, &send(&1, {:native_stop, id}))

    Enum.uniq(local ++ List.wrap(quietly(fn -> Broker.stop_runners(id, state.owner) end)))
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref ->
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end)

    # Hard-stop enforcement inside the write may stop this worker's orchestrator,
    # which waits for this worker, so the write runs in its own task.
    {:ok, _} = Task.Supervisor.start_child(Cympho.TaskSupervisor, fn -> persist_usage(run) end)
    quietly(fn -> Broker.close(id, state.owner) end)
    report_usage(state)

    if Usage.reports(run.usage) > 0 do
      send(
        run.recipient,
        {:turn_ended_with_error, run.session_id, reason, %{"usage" => Usage.to_map(run.usage)}}
      )
    else
      send(run.recipient, {:turn_ended_with_error, run.session_id, reason})
    end

    Run.debug(run, "native run finished")
  end

  defp report_usage(%{report_to: pid} = state) when is_pid(pid),
    do: send(pid, {:native_usage_reports, state.run.session_id, Usage.to_map(state.reports)})

  defp report_usage(_state), do: :ok

  defp persist_usage(%Run{usage: usage, run_id: run_id} = run) do
    if Usage.reports(usage) > 0 and is_binary(run_id) do
      with {:ok, hr} <- HeartbeatEngine.get_run(run_id),
           {:ok, _} <- HeartbeatEngine.record_stopped_turn_usage(hr, Usage.run_attrs(usage)) do
        :ok
      else
        error -> usage_not_saved(run, inspect(error))
      end
    end
  rescue
    error -> usage_not_saved(run, Exception.message(error))
  end

  defp usage_not_saved(run, reason) do
    Logger.warning("native usage of a stopped run was not saved",
      component: "native_agent",
      agent_id: run.agent_id,
      issue_id: run.issue_id,
      company_id: run.company_id,
      reason: reason
    )
  end

  # Broker calls during cleanup: the Broker may itself be the process that died.
  defp quietly(fun) do
    fun.()
  catch
    :exit, _ -> []
  end
end
