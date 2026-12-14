defmodule Cympho.Native.OrchestratorTraceTest do
  # Task 48b: the orchestrator's trace rows for completed tool calls, a real
  # Native run finalized like any other run, and a Native prompt overflow.
  use Cympho.DataCase, async: false

  import Mock
  import Ecto.Query

  alias Cympho.{
    Agents,
    Comments,
    Companies,
    HeartbeatEngine,
    Issues,
    Orchestrator,
    Repo,
    RuntimeProfiles,
    Secrets,
    ToolCallTraces,
    Wakes,
    WorkProducts
  }

  alias Cympho.Adapters.MockAdapter
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Native.Broker
  alias Cympho.ToolCallTraces.ToolCallTrace

  @moduletag :capture_log

  @stub Cympho.NativeProviderStub
  @usage %{
    input_tokens: 100,
    output_tokens: 20,
    cache_creation_input_tokens: 10,
    cache_read_input_tokens: 50
  }

  setup do
    unless Process.whereis(Cympho.OrchestratorRegistry) do
      start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
    end

    MockAdapter.clear()
    on_exit(fn -> MockAdapter.clear() end)
    :ok
  end

  describe "trace rows from a mock run" do
    test "one row per completed call; stale sessions are ignored" do
      %{agent: agent, issue: issue} = runtime_fixture("traces")

      MockAdapter.script(agent.id, issue.id, [
        %{
          stale_tool_calls: [
            %{
              "id" => "s1",
              "name" => "read_file",
              "input" => %{},
              "status" => "success",
              "result" => "stale"
            }
          ],
          tool_calls_completed: [
            %{
              "id" => "t1",
              "name" => "read_file",
              "input" => %{"path" => "a"},
              "status" => "success",
              "result" => "hello"
            },
            %{
              "id" => "t2",
              "name" => "run_command",
              "input" => %{"command" => "false"},
              "status" => "error",
              "result" => "Exit code: 1"
            }
          ],
          result: %{"result" => "Done.", "usage" => %{"input_tokens" => 10, "output_tokens" => 5}}
        }
      ])

      run_mock(issue, agent)

      rows = traces(issue.id)

      assert Enum.map(rows, &{&1.tool_name, &1.status, &1.tool_result}) == [
               {"read_file", "success", "hello"},
               {"run_command", "error", "Exit code: 1"}
             ]

      refute Enum.any?(rows, &(&1.tool_result == "stale"))
    end

    test "replays are dropped, equal calls are kept and blank results are nil" do
      %{company: company, agent: agent, issue: issue} = runtime_fixture("replays")

      call = fn id, result ->
        %{
          "id" => id,
          "name" => "read_file",
          "input" => %{"path" => "a"},
          "status" => "success",
          "result" => result
        }
      end

      MockAdapter.script(agent.id, issue.id, [
        %{
          tool_calls_completed: [
            call.("u1", "same"),
            call.("u2", "same"),
            call.("u1", "same"),
            call.("u3", ""),
            call.("u4", "   ")
          ],
          result: %{"result" => "Done.", "usage" => %{"input_tokens" => 10, "output_tokens" => 5}}
        }
      ])

      run_mock(issue, agent)

      rows = traces(issue.id)

      assert Enum.map(rows, & &1.tool_arguments["_native_call_id"]) == ["u1", "u2", "u3", "u4"]
      assert Enum.map(rows, & &1.tool_result) == ["same", "same", nil, nil]
      assert Enum.all?(rows, &is_binary(&1.tool_arguments["_native_run_id"]))
      assert ToolCallTraces.verify_chain_integrity(company.id) == :ok
    end
  end

  describe "a real Native run" do
    setup :native_ceo

    test "reads a file, approves and is finalized", %{ceo: ceo, issue: issue} = c do
      File.mkdir_p!(c.ws)
      File.write!(Path.join(c.ws, "notes.md"), "Release notes: all checks passed.\n")

      stub =
        stub!(fn
          1, _body -> anthropic_tool_use("read_file", %{"path" => "notes.md"})
          _n, _body -> anthropic_text(approve_response())
        end)

      {:ok, pid} = Orchestrator.start_and_run(issue, ceo.id, [])
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000

      assert calls(stub) == 2
      assert Issues.get_issue!(issue.id).status == :done

      assert [run] =
               issue.id
               |> HeartbeatEngine.list_runs_for_issue()
               |> Enum.reject(&(&1.id == c.evidence_run.id))

      assert run.status == "completed"
      assert run.input_tokens == 320
      assert run.output_tokens == 40

      assert [%ToolCallTrace{tool_name: "read_file", status: "success", tool_result: result}] =
               traces(issue.id)

      assert is_binary(result) and result != ""

      assert Enum.any?(
               Comments.list_comments(issue.id),
               &(&1.author_id == ceo.id and
                   &1.body =~ "Reviewed the delivery artifact and the completed run.")
             )

      assert ToolCallTraces.verify_chain_integrity(issue.company_id) == :ok
    end
  end

  describe "a Native prompt overflow" do
    setup :native_ceo

    setup do
      previous = Application.fetch_env(:cympho, :prompt_input_budget_bytes)
      Application.put_env(:cympho, :prompt_input_budget_bytes, 30_000)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:cympho, :prompt_input_budget_bytes, value)
          :error -> Application.delete_env(:cympho, :prompt_input_budget_bytes)
        end
      end)
    end

    test "blocks the task and cancels its wakes", %{ceo: ceo, issue: issue} = c do
      File.mkdir_p!(c.ws)
      File.write!(Path.join(c.ws, "AGENTS.md"), String.duplicate("a", 40_000))
      stub = stub!(fn _n, _body -> anthropic_text("never") end)

      {:ok, _wake} =
        Wakes.do_wake_agent(ceo.id, issue.id, "manager_directive", "system", "test", %{})

      {:ok, pid} = Orchestrator.start_and_run(issue, ceo.id, [])
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000

      blocked = Issues.get_issue!(issue.id)
      assert blocked.status == :blocked
      assert blocked.assignee_id == nil

      assert Enum.any?(
               Comments.list_comments(issue.id),
               &String.starts_with?(&1.body, "Runtime start aborted: Protected prompt content")
             )

      wakes = Wakes.list_issue_wakes(issue.id)
      assert wakes != []
      assert Enum.all?(wakes, &(&1.status == "cancelled"))
      assert calls(stub) == 0
    end
  end

  describe "a Native no-output failure" do
    test "is not retried as no work" do
      %{agent: agent, issue: issue} = runtime_fixture("no-output")

      MockAdapter.script(agent.id, issue.id, [
        %{
          error:
            {:native_failure, :no_output, "The Native agent finished without a final answer."}
        }
      ])

      run_mock(issue, agent)

      assert [run] = HeartbeatEngine.list_runs_for_issue(issue.id)
      assert run.status == "failed"

      assert %Cympho.Adapters.Error{
               category: :no_output,
               message: "The Native agent finished without a final answer."
             } = Cympho.Adapters.Error.from_run(run)
    end
  end

  # --- helpers ---

  defp run_mock(issue, agent) do
    with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
      {:ok, pid} =
        Orchestrator.start_and_run(issue, agent.id, adapter: :mock, adapter_config: %{})

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end
  end

  defp traces(issue_id) do
    Repo.all(from t in ToolCallTrace, where: t.issue_id == ^issue_id, order_by: t.sequence_number)
  end

  defp native_ceo(_context) do
    %{ceo: ceo, issue: issue} = closing_issue_fixture()

    evidence_run =
      Repo.insert!(%Run{
        agent_id: ceo.id,
        issue_id: issue.id,
        status: "completed",
        adapter: "process",
        continuation_summary: "Verification passed."
      })

    config =
      RuntimeProfiles.get("native-claude-sonnet").config
      |> Map.put("native", %{"tools" => ["files"], "helpers" => 0})

    {:ok, ceo} = Agents.update_agent(ceo, %{adapter: :native, config: config})

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: ceo.company_id,
        scope: "company",
        key: "ANTHROPIC_API_KEY",
        value: "sk-ant-ORCH-1"
      })

    refute Cympho.Orchestrator.Dispatcher.Router.infer_role(issue) in [:engineer, "engineer"]

    previous = Application.fetch_env(:cympho, :native_req_options)
    Application.put_env(:cympho, :native_req_options, plug: {Req.Test, @stub})
    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Broker.force_stop("native:#{ceo.company_id}:#{ceo.id}:#{issue.id}")

      case previous do
        {:ok, value} -> Application.put_env(:cympho, :native_req_options, value)
        :error -> Application.delete_env(:cympho, :native_req_options)
      end
    end)

    %{
      ceo: ceo,
      issue: issue,
      evidence_run: evidence_run,
      ws: Cympho.Workspace.workspace_path(issue.id)
    }
  end

  defp stub!(responder) do
    calls = :counters.new(1, [:atomics])

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)
      :counters.add(calls, 1, 1)
      {status, resp} = responder.(:counters.get(calls, 1), body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)

    %{calls: calls}
  end

  defp calls(%{calls: calls}), do: :counters.get(calls, 1)

  defp anthropic_tool_use(name, input) do
    {200,
     message(
       [
         %{
           "type" => "tool_use",
           "id" => "toolu_#{System.unique_integer([:positive])}",
           "name" => name,
           "input" => input
         }
       ],
       "tool_use"
     )}
  end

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

  defp runtime_fixture(suffix) do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Orchestrator #{suffix} #{unique}",
        slug: "native-orchestrator-#{suffix}-#{unique}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Trace Agent #{suffix} #{unique}",
        role: :product_manager,
        status: :idle,
        adapter: :openai_chat,
        config: %{"provider" => "openai", "model" => "gpt-5.4-mini"}
      })

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Trace issue #{suffix} #{unique}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "product_manager"
      })

    {:ok, issue} = Issues.checkout_issue(issue, agent)
    on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(issue.id)) end)

    %{company: company, agent: agent, issue: issue}
  end

  defp closing_issue_fixture do
    {:ok, %{agents: [ceo | _], seed_issues: [issue | _]}} =
      Companies.create_autonomous_company(%{
        name: "Native Orchestrator Co #{System.unique_integer([:positive])}",
        issue_prefix: "NOC",
        engineer_count: 1
      })

    {:ok, issue} = Issues.checkout_issue(issue, ceo, :ceo)
    on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(issue.id)) end)

    {:ok, _work_product} =
      WorkProducts.create_work_product(%{
        issue_id: issue.id,
        created_by_agent_id: ceo.id,
        kind: "document",
        title: "Review evidence",
        description: "Evidence for review gates."
      })

    {:ok, _comment} =
      Comments.create_comment(%{
        body:
          "[delivery] What happened: delivered the owner-approved work. Files changed: delivery artifact. Evidence produced: delivery artifact work product and completed run. Verification: completed run passed. Risks: none known. Current state: ready for approval. Next decision: CEO owner update. Restart packet: CEO should inspect the delivery artifact and completed run before closing.",
        author_type: "agent",
        author_id: ceo.id,
        issue_id: issue.id
      })

    %{ceo: ceo, issue: issue}
  end

  defp approve_response do
    actions = %{
      "actions" => [
        %{
          "type" => "approve_issue",
          "notes" =>
            "[owner_update] What happened: approved this issue. Business status: shipped. Evidence inspected: delivery artifact and completed run. Verification: review gates are clear. Remaining risk: none known. Current state: closed. Next decision: none. Owner decision needed: none. Restart packet: issue is closed; no next runtime turn is needed unless reopened."
        }
      ]
    }

    """
    Reviewed the delivery artifact and the completed run.

    ```cympho-actions
    #{Jason.encode!(actions)}
    ```
    """
  end
end
