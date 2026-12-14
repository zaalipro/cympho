defmodule Cympho.Adapters.NativeAdapterTest do
  # End-to-end runs of the Native adapter (Task 47): the real preflight, real
  # sagents middleware and real LangChain response handling, with provider HTTP
  # answered by a Req.Test stub.
  use Cympho.DataCase, async: false

  import Ecto.Query

  alias Cympho.{Agents, Companies, Issues, Runtime, RuntimeProfiles, Secrets}
  alias Cympho.Adapters.NativeAdapter
  alias Cympho.Native.{Broker, NativeAgentSession}

  @moduletag :capture_log

  @stub Cympho.NativeProviderStub
  @usage %{
    input_tokens: 100,
    output_tokens: 20,
    cache_creation_input_tokens: 10,
    cache_read_input_tokens: 50
  }

  setup context do
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Adapter #{n}",
        slug: "native-adapter-#{n}"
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
        config:
          Map.put(
            RuntimeProfiles.get(context[:profile] || "native-claude-sonnet").config,
            "native",
            native
          )
      })

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Native issue #{n}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "product_manager"
      })

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: context[:secret_key] || "ANTHROPIC_API_KEY",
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
      ws: ctx.cwd,
      opts: [runtime_context: ctx, wake_context: nil, usage_report_to: self()]
    }
  end

  # --- stub ---

  # `responder` gets the 1-based call number and the decoded request body and
  # returns `{status, body}` or `{:sleep, ms, {status, body}}`.
  defp stub!(responder) do
    calls = :counters.new(1, [:atomics])
    {:ok, bodies} = Agent.start_link(fn -> [] end)

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)
      Agent.update(bodies, &(&1 ++ [body]))
      :counters.add(calls, 1, 1)

      {status, resp} =
        case responder.(:counters.get(calls, 1), body) do
          {:sleep, ms, answer} ->
            Process.sleep(ms)
            answer

          answer ->
            answer
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)

    %{calls: calls, bodies: bodies}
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

  # --- tests ---

  test "a run writes a file, answers and reports usage", %{issue: issue, agent: agent} = c do
    answer = "All done.\n\n```cympho-actions\n{\"actions\": []}\n```"

    stub =
      stub!(fn
        1, _body ->
          anthropic_tool_use("write_file", %{"path" => "a.txt", "content" => "hi"})

        _n, _body ->
          {200,
           message(
             [
               %{
                 "type" => "thinking",
                 "thinking" => "Wrote the file; reporting back.",
                 "signature" => "sig-1"
               },
               %{"type" => "text", "text" => answer}
             ],
             "end_turn"
           )}
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:session_started, ^sid}, 10_000
    assert_receive {:turn_progress, ^sid, %{bytes: _, chunks: _}}, 10_000

    assert_receive {:tool_call_completed, ^sid, %{"name" => "write_file", "status" => "success"}},
                   10_000

    assert_receive {:native_usage_reports, ^sid, reports}, 10_000

    assert_receive {:turn_completed, ^sid,
                    %{"result" => result, "usage" => usage, "content" => []}},
                   10_000

    assert usage == %{
             "input_tokens" => 200,
             "output_tokens" => 40,
             "cache_creation_input_tokens" => 20,
             "cache_read_input_tokens" => 100
           }

    assert reports == usage
    assert result == answer
    refute result =~ "Wrote the file"
    assert File.read!(Path.join(c.ws, "a.txt")) == "hi"

    assert Repo.exists?(
             from s in NativeAgentSession,
               where:
                 s.company_id == ^c.company.id and s.agent_id == ^agent.id and
                   s.issue_id == ^issue.id
           )

    assert calls(stub) == 2
  end

  test "the step limit ends the run with its usage", %{issue: issue, agent: agent} = c do
    stub = stub!(fn _n, _body -> anthropic_tool_use("list_files", %{}) end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :timeout,
                     "Native agent reached its step limit before producing a final answer. Run it again to continue from the saved conversation."},
                    %{"usage" => %{"output_tokens" => 400}}},
                   20_000

    assert calls(stub) == 20
  end

  @tag native_defaults: %{"provider_retries" => 0}
  test "a provider failure on the first call ends the run", %{issue: issue, agent: agent} = c do
    stub!(fn _n, _body ->
      {529,
       %{"type" => "error", "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}}}
    end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:provider_failure, :provider_unavailable, msg}},
                   20_000

    assert msg =~ ~r/Last error: (overloaded|HTTP 529)\.$/
  end

  @tag native: %{"todos" => true}
  test "to-dos are published to the issue document", %{issue: issue, agent: agent} = c do
    stub!(fn
      1, _body ->
        anthropic_tool_use("write_todos", %{
          "merge" => false,
          "todos" => [%{"id" => "1", "content" => "Plan", "status" => "in_progress"}]
        })

      _n, _body ->
        anthropic_text("All done.")
    end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:turn_completed, ^sid, _}, 10_000

    assert {:ok, doc} = Cympho.Documents.get_document_by_key(issue.id, "native-todos")
    assert doc.body == "- [ ] Plan (in progress)"
  end

  test "cancel stops a run waiting on the provider", %{issue: issue, agent: agent} = c do
    test = self()

    stub!(fn _n, _body ->
      send(test, :provider_sleeping)
      {:sleep, 5_000, anthropic_text("late")}
    end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:session_started, ^sid}, 10_000
    # Cancel only once the main request is in flight.
    assert_receive :provider_sleeping, 10_000

    t0 = System.monotonic_time(:millisecond)
    assert :ok = Cympho.AdapterSessions.cancel_and_wait(sid, :test, 3_000)
    assert System.monotonic_time(:millisecond) - t0 < 2_000

    assert_receive {:turn_ended_with_error, ^sid, {:cancelled, :test}}, 3_000
  end

  @tag profile: "native-openai-responses", secret_key: "OPENAI_API_KEY"
  test "narration is left out of the answer", %{issue: issue, agent: agent} = c do
    answer = "All done.\n\n```cympho-actions\n{\"actions\": []}\n```"

    item = fn id, phase, text ->
      %{
        "type" => "message",
        "id" => id,
        "status" => "completed",
        "role" => "assistant",
        "phase" => phase,
        "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
      }
    end

    stub =
      stub!(fn _n, _body ->
        {200,
         %{
           "id" => "resp_1",
           "object" => "response",
           "status" => "completed",
           "model" => "gpt-5.4-mini",
           "output" => [
             item.("msg_1", "commentary", "Checking the workspace first."),
             item.("msg_2", "final_answer", answer)
           ],
           "usage" => %{
             "input_tokens" => 10,
             "input_tokens_details" => %{"cached_tokens" => 0},
             "output_tokens" => 5,
             "output_tokens_details" => %{"reasoning_tokens" => 0},
             "total_tokens" => 15
           }
         }}
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:turn_completed, ^sid, %{"result" => result}}, 10_000
    assert result == answer
    assert calls(stub) == 1
  end
end
