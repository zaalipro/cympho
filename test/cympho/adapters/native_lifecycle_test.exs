defmodule Cympho.Adapters.NativeLifecycleTest do
  # Lifecycle runs of the Native adapter (Task 47b): helpers, summaries, warm
  # and cold resume, generation reuse and idle release, what the idle server
  # holds, key rotation and the to-do sync at the chunk boundary. Provider HTTP
  # is answered by a Req.Test stub.
  use Cympho.DataCase, async: false

  import Ecto.Query

  alias Cympho.{Agents, Companies, Issues, Runtime, RuntimeProfiles, Secrets}
  alias Cympho.Adapters.NativeAdapter
  alias Cympho.Native.{Broker, NativeAgentSession, Run, Server}

  @moduletag :capture_log

  @stub Cympho.NativeProviderStub
  @usage %{
    input_tokens: 100,
    output_tokens: 20,
    cache_creation_input_tokens: 10,
    cache_read_input_tokens: 50
  }
  @busy "All 1 helpers are busy; wait for a running helper to finish, then call task again."

  setup context do
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Lifecycle #{n}",
        slug: "native-lifecycle-#{n}"
      })

    {:ok, company} = Companies.update_native_defaults(company, context[:native_defaults] || %{})

    native =
      Map.merge(
        %{"tools" => ["files"], "helpers" => 0, "max_steps" => 20},
        context[:native] || %{}
      )

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Agent #{n}",
        role: :product_manager,
        status: :idle,
        adapter: :native,
        config: Map.put(RuntimeProfiles.get("native-claude-sonnet").config, "native", native)
      })

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Native issue #{n}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "product_manager"
      })

    {:ok, secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "ANTHROPIC_API_KEY",
        value: "sk-ant-SENTINEL-1"
      })

    {:ok, ctx} = Runtime.preflight(issue, agent)

    previous = Application.fetch_env(:cympho, :native_req_options)
    Application.put_env(:cympho, :native_req_options, plug: {Req.Test, @stub})
    Req.Test.set_req_test_to_shared()

    server_id = "native:#{company.id}:#{agent.id}:#{issue.id}"

    on_exit(fn ->
      Broker.force_stop(server_id)

      # Only this fixture's own issue workspace is removed.
      if ctx.cwd == Cympho.Workspace.workspace_path(issue.id),
        do: Cympho.Workspace.remove_workspace(ctx.cwd)

      case previous do
        {:ok, value} -> Application.put_env(:cympho, :native_req_options, value)
        :error -> Application.delete_env(:cympho, :native_req_options)
      end
    end)

    %{
      company: company,
      agent: agent,
      issue: issue,
      secret: secret,
      id: server_id,
      ws: ctx.cwd,
      opts: [runtime_context: ctx, wake_context: nil, usage_report_to: self()]
    }
  end

  # --- stub ---

  # `responder` gets the 1-based call number and the decoded request body and
  # returns `{status, body}`. Every request's body and x-api-key are recorded.
  defp stub!(responder) do
    calls = :counters.new(1, [:atomics])
    {:ok, log} = Agent.start_link(fn -> [] end)

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)
      key = conn |> Plug.Conn.get_req_header("x-api-key") |> List.first()
      Agent.update(log, &(&1 ++ [%{body: body, key: key}]))
      :counters.add(calls, 1, 1)

      {status, resp} = responder.(:counters.get(calls, 1), body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)

    %{calls: calls, log: log}
  end

  defp calls(%{calls: calls}), do: :counters.get(calls, 1)
  defp requests(%{log: log}), do: Agent.get(log, & &1)

  defp anthropic_tool_uses(uses) do
    {200,
     message(
       for {name, input} <- uses do
         %{
           "type" => "tool_use",
           "id" => "toolu_#{System.unique_integer([:positive])}",
           "name" => name,
           "input" => input
         }
       end,
       "tool_use"
     )}
  end

  defp anthropic_tool_use(name, input), do: anthropic_tool_uses([{name, input}])

  defp anthropic_text(text), do: {200, message([%{"type" => "text", "text" => text}], "end_turn")}

  defp message(content, stop_reason) do
    %{
      "id" => "msg_#{System.unique_integer([:positive])}",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-5-5",
      "content" => content,
      "stop_reason" => stop_reason,
      "usage" => @usage
    }
  end

  # --- request inspection ---

  defp summary_request?(body), do: Jason.encode!(body) =~ "Context Extraction Assistant"

  defp first_user_text(body) do
    body["messages"]
    |> Enum.find(&(&1["role"] == "user"))
    |> Jason.encode!()
  end

  defp after_tool?(body) do
    case List.last(body["messages"]) do
      %{"role" => "user", "content" => content} when is_list(content) ->
        Enum.any?(content, &(&1["type"] == "tool_result"))

      _ ->
        false
    end
  end

  defp system_text(body), do: Jason.encode!(body["system"])
  defp tool_names(body), do: Enum.map(body["tools"] || [], & &1["name"])

  defp blocks(body, role, type) do
    for %{"role" => ^role, "content" => content} when is_list(content) <- body["messages"],
        %{"type" => ^type} = block <- content,
        do: block
  end

  # --- runs ---

  defp run!(c, opts \\ []) do
    sid = NativeAdapter.run(c.issue, c.agent.id, self(), Keyword.merge(c.opts, opts))
    assert_receive {:native_usage_reports, ^sid, reports}, 20_000
    assert_receive {:turn_completed, ^sid, payload}, 20_000
    {payload, reports}
  end

  defp reconfigure(c, native) do
    config = Map.update!(c.agent.config, "native", &Map.merge(&1, native))
    {:ok, agent} = Agents.update_agent(c.agent, %{config: config})
    {:ok, ctx} = Runtime.preflight(c.issue, agent)
    %{c | agent: agent, opts: Keyword.put(c.opts, :runtime_context, ctx)}
  end

  defp session_row(c) do
    Repo.one(
      from s in NativeAgentSession,
        where:
          s.company_id == ^c.company.id and s.agent_id == ^c.agent.id and
            s.issue_id == ^c.issue.id
    )
  end

  defp server_pid(c), do: Broker.generation(c.id).server

  # Reports every native_agent_sessions query made by any process to the test,
  # with the stub's call count at that moment.
  defp watch_session_queries(stub) do
    test = self()
    handler = "native-lifecycle-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cympho, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if meta[:source] == "native_agent_sessions",
          do: send(test, {:session_query, meta.query, calls(stub)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp session_queries(handler) do
    :telemetry.detach(handler)
    collect_session_queries([])
  end

  defp collect_session_queries(acc) do
    receive do
      {:session_query, query, n} -> collect_session_queries([{query, n} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Every api_key field anywhere in a term (maps, structs, lists, tuples).
  defp api_keys(%{} = map) do
    map = if is_struct(map), do: Map.from_struct(map), else: map

    Enum.flat_map(map, fn
      {:api_key, value} -> [value | api_keys(value)]
      {_key, value} -> api_keys(value)
    end)
  end

  defp api_keys(list) when is_list(list), do: Enum.flat_map(list, &api_keys/1)
  defp api_keys(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> api_keys()
  defp api_keys(_other), do: []

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  # --- tests ---

  @tag native: %{"helpers" => 1}
  test "one helper runs, the second is refused and its usage is billed", c do
    stub =
      stub!(fn _n, body ->
        cond do
          first_user_text(body) =~ "HELPER-JOB" ->
            anthropic_text("helper finished")

          after_tool?(body) ->
            anthropic_text("All done.")

          true ->
            anthropic_tool_uses([
              {"task", %{"task_name" => "general-purpose", "instructions" => "HELPER-JOB one"}},
              {"task", %{"task_name" => "general-purpose", "instructions" => "HELPER-JOB two"}}
            ])
        end
      end)

    {%{"usage" => usage}, reports} = run!(c)

    helper_requests = Enum.filter(requests(stub), &(first_user_text(&1.body) =~ "HELPER-JOB"))
    assert length(helper_requests) == 1
    assert calls(stub) == 3

    last_main = requests(stub) |> Enum.reject(&(&1 in helper_requests)) |> List.last()
    assert Jason.encode!(last_main.body) =~ @busy

    assert usage["input_tokens"] == 300
    assert usage["output_tokens"] == 60
    assert reports == usage
  end

  @tag native: %{"summarize_at" => 50_000}
  @tag native_defaults: %{"keep_recent_messages" => 2}
  test "a warm run summarises first and bills the summary", c do
    File.write!(Path.join(c.ws, "big.txt"), String.duplicate("abcd ", 50_000))
    test_pid = self()
    id = c.id

    stub =
      stub!(fn
        1, _body ->
          anthropic_tool_use("read_file", %{"path" => "big.txt"})

        2, _body ->
          anthropic_text("RUN-ONE-ANSWER")

        _n, body ->
          if summary_request?(body) do
            anthropic_text("SUMMARY-TEXT")
          else
            send(
              test_pid,
              {:summary_response, :ets.lookup(:cympho_native_responses, {id, :summary})}
            )

            anthropic_text("RUN-TWO-ANSWER")
          end
      end)

    {_payload, _reports} = run!(c)
    {%{"usage" => usage}, reports} = run!(c)

    assert_receive {:summary_response, recorded}
    assert recorded != []

    [_r1, _r2, summary, main] = requests(stub)
    assert summary_request?(summary.body)
    refute summary_request?(main.body)
    assert Jason.encode!(main.body) =~ "SUMMARY-TEXT"

    assert usage["input_tokens"] == 200
    assert reports == usage

    uses = MapSet.new(blocks(main.body, "assistant", "tool_use"), & &1["id"])

    for result <- blocks(main.body, "user", "tool_result") do
      assert MapSet.member?(uses, result["tool_use_id"])
    end
  end

  test "warm and cold resume, and a comment wake starts fresh", c do
    agents_md = Path.join(c.ws, "AGENTS.md")
    File.write!(agents_md, "RULE-ALPHA")

    stub = stub!(fn n, _body -> anthropic_text("RUN-ANSWER-#{n}") end)

    run!(c)
    pid1 = server_pid(c)

    File.write!(agents_md, "RULE-BETA")
    run!(c)
    assert server_pid(c) == pid1

    [_r1, r2] = requests(stub)
    assert Jason.encode!(r2.body["messages"]) =~ "RUN-ANSWER-1"
    assert system_text(r2.body) =~ "RULE-BETA"
    refute system_text(r2.body) =~ "RULE-ALPHA"

    Broker.force_stop(c.id)
    run!(c)
    assert server_pid(c) != pid1

    r3 = Enum.at(requests(stub), 2)
    assert Jason.encode!(r3.body["messages"]) =~ "RUN-ANSWER-1"
    assert Jason.encode!(r3.body["messages"]) =~ "RUN-ANSWER-2"

    assert session_row(c)
    handler = watch_session_queries(stub)
    run!(c, wake_context: {"issue_commented", %{}})

    deletes_before_request =
      for {"DELETE" <> _, 3} <- session_queries(handler), do: :delete

    assert deletes_before_request == [:delete]

    r4 = Enum.at(requests(stub), 3)
    refute Jason.encode!(r4.body["messages"]) =~ "RUN-ANSWER-"
  end

  # Request bodies over 8 MB are refused by Req.Test's body parser, so the
  # huge tool results land in the last step of run 2: sagents saves them when
  # the execution stops at its step limit, without another model request.
  defp oversized_save(c) do
    File.write!(Path.join(c.ws, "huge.txt"), String.duplicate("a", 2_000_000))

    stub =
      stub!(fn
        n, _body when n in 2..20 ->
          anthropic_tool_use("list_files", %{})

        21, _body ->
          anthropic_tool_uses(for _ <- 1..9, do: {"read_file", %{"path" => "huge.txt"}})

        1, _body ->
          anthropic_text("RUN-ONE-ANSWER")

        _n, _body ->
          anthropic_text("LATER-ANSWER")
      end)

    run!(c)
    assert session_row(c)

    sid = NativeAdapter.run(c.issue, c.agent.id, self(), c.opts)
    assert_receive {:turn_ended_with_error, ^sid, {:native_failure, :timeout, _}, _}, 30_000
    assert calls(stub) == 21
    assert session_row(c) == nil
    stub
  end

  test "an oversized save after a completed run drops the warm conversation", c do
    test_pid = self()
    huge = String.duplicate("a", 17_000_000)

    stub =
      stub!(fn
        1, _body ->
          anthropic_text("RUN-ONE-ANSWER")

        2, _body ->
          send(test_pid, {:run_two_server, server_pid(c)})
          anthropic_text(huge)

        _n, _body ->
          anthropic_text("LATER-ANSWER")
      end)

    run!(c)
    pid1 = server_pid(c)
    assert session_row(c)

    run!(c)
    assert_receive {:run_two_server, ^pid1}
    assert session_row(c) == nil

    run!(c)
    assert server_pid(c) != pid1
    first = List.last(requests(stub))
    refute Jason.encode!(first.body["messages"]) =~ "RUN-ONE-ANSWER"
  end

  test "an oversized save makes the next run start fresh (explicit stop)", c do
    stub = oversized_save(c)
    Broker.force_stop(c.id)
    run!(c)

    first = List.last(requests(stub))
    refute Jason.encode!(first.body["messages"]) =~ "RUN-ONE-ANSWER"
  end

  @tag native: %{"resume" => false}
  test "with resume off no row is read, written or deleted", c do
    {:ok, row} =
      %NativeAgentSession{}
      |> NativeAgentSession.changeset(%{
        company_id: c.company.id,
        agent_id: c.agent.id,
        issue_id: c.issue.id,
        provider: "anthropic",
        model: "claude-sonnet-5-5",
        fingerprint: "x",
        state_data: %{"marker" => "ROW-SENTINEL"},
        state_version: 1,
        state_bytes: 10
      })
      |> Repo.insert()

    stub = stub!(fn n, _body -> anthropic_text("RUN-ANSWER-#{n}") end)
    handler = watch_session_queries(stub)

    run!(c)
    run!(c, wake_context: {"issue_commented", %{}})

    assert session_queries(handler) == []
    for r <- requests(stub), do: refute(Jason.encode!(r.body) =~ "ROW-SENTINEL")

    saved = session_row(c)
    assert saved.id == row.id
    assert saved.state_data == row.state_data
    assert saved.updated_at == row.updated_at
  end

  @tag native_defaults: %{"idle_release_sec" => 60}
  test "changed options start a new generation; the idle timer releases it", c do
    stub = stub!(fn n, _body -> anthropic_text("RUN-ANSWER-#{n}") end)

    run!(c)
    pid = server_pid(c)

    c = reconfigure(c, %{"tools" => ["files", "web"]})
    run!(c)
    assert server_pid(c) != pid
    pid = server_pid(c)
    assert "fetch_url" in tool_names(List.last(requests(stub)).body)

    c = reconfigure(c, %{"thinking" => "high"})
    run!(c)
    assert server_pid(c) != pid
    pid = server_pid(c)

    c = reconfigure(c, %{"helpers" => 1})
    run!(c)
    assert server_pid(c) != pid
    pid = server_pid(c)
    assert "task" in tool_names(List.last(requests(stub)).body)

    {:ok, company} = Companies.update_native_defaults(c.company, %{"idle_release_sec" => 120})
    run!(c)
    assert server_pid(c) != pid

    {:ok, _company} = Companies.update_native_defaults(company, %{"idle_release_sec" => 60})
    run!(c)

    %{server: server_pid, sup: sup_pid} = Broker.generation(c.id)
    assert :sys.get_state(server_pid).inactivity_timeout == 60_000

    server_ref = Process.monitor(server_pid)
    sup_ref = Process.monitor(sup_pid)
    send(server_pid, :inactivity_timeout)

    assert_receive {:DOWN, ^server_ref, :process, _, _}, 2_000
    assert_receive {:DOWN, ^sup_ref, :process, _, _}, 2_000
    assert eventually(fn -> Broker.generation(c.id) == nil end)
  end

  test "the idle server holds no secret or workspace, and a rotated key is used", c do
    test_pid = self()
    id = c.id

    stub =
      stub!(fn n, _body ->
        if n == 1, do: send(test_pid, {:live_run, Broker.run(id)})
        anthropic_text("RUN-ANSWER-#{n}")
      end)

    run!(c)
    assert_receive {:live_run, %Run{worker: worker} = run}
    assert is_pid(worker) and worker != self()

    {:ok, idle} = Server.build_agent(run, nil)
    spec = Server.child_spec(run, idle)
    idle_agent = :sys.get_state(server_pid(c)).agent

    for term <- [spec, idle_agent] do
      # The main, helper and summary models carry no key.
      keys = api_keys(term)
      assert keys != []
      assert Enum.all?(keys, &is_nil/1)

      text = inspect(term, limit: :infinity, printable_limit: :infinity)

      for forbidden <- ["sk-ant-SENTINEL-1", c.ws, inspect(worker)] do
        refute text =~ forbidden
      end
    end

    {:ok, _secret} = Secrets.update_secret(c.secret, %{value: "sk-ant-ROTATED-2"})
    run!(c)

    assert Enum.map(requests(stub), & &1.key) == ["sk-ant-SENTINEL-1", "sk-ant-ROTATED-2"]
  end

  defp todo_sync(c, last_todos) do
    stub!(fn
      1, _body ->
        anthropic_tool_use("write_todos", %{
          "merge" => false,
          "todos" => [%{"id" => 1, "content" => "Plan", "status" => "in_progress"}]
        })

      11, _body ->
        anthropic_tool_use("write_todos", %{"merge" => false, "todos" => last_todos})

      _n, _body ->
        anthropic_tool_use("list_files", %{})
    end)

    sid = NativeAdapter.run(c.issue, c.agent.id, self(), c.opts)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :timeout,
                     "Native agent reached its step limit before producing a final answer. Run it again to continue from the saved conversation."},
                    _usage},
                   30_000

    expected =
      Enum.map(last_todos, fn t ->
        Sagents.Todo.to_map(
          Sagents.Todo.new!(%{id: t["id"], content: t["content"], status: t["status"]})
        )
      end)

    assert session_row(c).state_data["state"]["todos"] == expected
    {:ok, doc} = Cympho.Documents.get_document_by_key(c.issue.id, "native-todos")
    doc.body
  end

  @tag native: %{"todos" => true, "max_steps" => 20}
  test "to-dos stay in step with the saved state across chunks", c do
    body =
      todo_sync(c, [
        %{"id" => 1, "content" => "Plan", "status" => "completed"},
        %{"id" => 2, "content" => "Ship", "status" => "pending"}
      ])

    assert body == "- [x] Plan\n- [ ] Ship"
  end

  @tag native: %{"todos" => true, "max_steps" => 20}
  test "an emptied to-do list is saved and published", c do
    assert todo_sync(c, []) == "No open to-dos."
  end
end
