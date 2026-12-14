defmodule Cympho.Adapters.NativeRedactionTest do
  # Refusals and redaction of the Native adapter (Task 47c): a run never starts
  # without a prepared runtime or a company key, and no run secret leaves the
  # run through tool results, the answer, helper results, stored state or logs.
  # Provider HTTP is answered by a Req.Test stub.
  use Cympho.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Cympho.{Agents, Companies, Issues, Runtime, RuntimeProfiles, Secrets}
  alias Cympho.Adapters.NativeAdapter
  alias Cympho.Native.{Broker, NativeAgentSession}

  @moduletag :capture_log

  @stub Cympho.NativeProviderStub
  @key "sk-ant-SENTINEL-1"
  @env_secret "SENTINEL-ENV-2"
  @sentinels [@key, @env_secret]
  @echo "invalid key #{@key} with #{@env_secret}"
  @usage %{
    input_tokens: 100,
    output_tokens: 20,
    cache_creation_input_tokens: 10,
    cache_read_input_tokens: 50
  }

  setup context do
    :ok = Cympho.Native.LogFilter.install()
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Redaction #{n}",
        slug: "native-redaction-#{n}"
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
        value: @key
      })

    {:ok, ctx} = Runtime.preflight(issue, agent)

    # An agent secret as Runtime.preflight/3 would add it.
    ctx = %{
      ctx
      | env: Map.put(ctx.env, "MY_TOKEN", @env_secret),
        secret_keys: ["MY_TOKEN" | ctx.secret_keys || []]
    }

    previous = Application.fetch_env(:cympho, :native_req_options)
    Application.put_env(:cympho, :native_req_options, plug: {Req.Test, @stub})
    Req.Test.set_req_test_to_shared()

    server_id = "native:#{company.id}:#{agent.id}:#{issue.id}"

    on_exit(fn ->
      Broker.force_stop(server_id)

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
      ws: ctx.cwd,
      opts: [runtime_context: ctx, wake_context: nil, usage_report_to: self()]
    }
  end

  # --- stub ---

  # `responder` gets the 1-based call number and the decoded request body and
  # returns `{status, body}`. Every request body is recorded.
  defp stub!(responder) do
    calls = :counters.new(1, [:atomics])
    {:ok, bodies} = Agent.start_link(fn -> [] end)

    Req.Test.stub(@stub, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = Jason.decode!(raw)
      Agent.update(bodies, &(&1 ++ [body]))
      :counters.add(calls, 1, 1)

      {status, resp} = responder.(:counters.get(calls, 1), body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end)

    %{calls: calls, bodies: bodies}
  end

  defp calls(%{calls: calls}), do: :counters.get(calls, 1)
  defp bodies(%{bodies: bodies}), do: Agent.get(bodies, & &1)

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

  defp anthropic_error(status) do
    {status, %{"type" => "error", "error" => %{"type" => "api_error", "message" => @echo}}}
  end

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

  defp saved_json(c) do
    Repo.all(
      from s in NativeAgentSession,
        where:
          s.company_id == ^c.company.id and s.agent_id == ^c.agent.id and
            s.issue_id == ^c.issue.id,
        select: s.state_data
    )
    |> Jason.encode!()
  end

  defp refute_sentinels(text) do
    for sentinel <- @sentinels, do: refute(text =~ sentinel)
  end

  # --- tests ---

  test "a run without a prepared runtime is refused", %{issue: issue, agent: agent} do
    stub = stub!(fn _n, _body -> anthropic_text("never") end)

    NativeAdapter.run(issue, agent.id, self(), [])

    assert_receive {:turn_ended_with_error, _,
                    {:native_failure, :unknown,
                     "Native agent needs a prepared runtime; run it from an issue."}},
                   5_000

    assert calls(stub) == 0
  end

  test "a run without a company key is refused", %{issue: issue, agent: agent} = c do
    stub = stub!(fn _n, _body -> anthropic_text("never") end)
    {:ok, _} = Secrets.delete_secret(c.secret)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

    assert_receive {:turn_ended_with_error, ^sid,
                    {:native_failure, :unknown,
                     "Native agent needs a model API key: add ANTHROPIC_API_KEY in Settings > Secrets."}},
                   5_000

    assert calls(stub) == 0
  end

  test "a tool result never carries a run secret", %{issue: issue, agent: agent} = c do
    File.write!(Path.join(c.ws, "secret.txt"), @env_secret)

    stub =
      stub!(fn
        1, _body -> anthropic_tool_use("read_file", %{"path" => "secret.txt"})
        _n, _body -> anthropic_text("All done.")
      end)

    log =
      capture_log(fn ->
        sid = NativeAdapter.run(issue, agent.id, self(), c.opts)

        assert_receive {:tool_call_completed, ^sid,
                        %{"name" => "read_file", "status" => "success", "result" => result}},
                       10_000

        assert result =~ "[REDACTED]"
        refute_sentinels(result)
        assert_receive {:turn_completed, ^sid, _}, 10_000
      end)

    assert calls(stub) == 2
    [_first, second] = bodies(stub)

    tool_results =
      for %{"role" => "user", "content" => content} when is_list(content) <- second["messages"],
          %{"type" => "tool_result"} = block <- content,
          do: block

    assert [tool_result] = tool_results
    assert Jason.encode!(tool_result) =~ "[REDACTED]"
    refute_sentinels(Jason.encode!(second))
    assert saved_json(c) =~ "All done."
    refute_sentinels(saved_json(c))
    refute_sentinels(log)
  end

  test "a contaminated answer is redacted", %{issue: issue, agent: agent} = c do
    stub!(fn _n, _body -> anthropic_text("Done with #{@env_secret} and #{@key}.") end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:turn_completed, ^sid, %{"result" => result}}, 10_000

    assert result =~ "[REDACTED]"
    refute_sentinels(result)
    refute_sentinels(saved_json(c))
  end

  @tag native: %{"helpers" => 1}
  test "a failed helper's result is redacted before the parent sees it",
       %{issue: issue, agent: agent} = c do
    stub =
      stub!(fn _n, body ->
        cond do
          first_user_text(body) =~ "HELPER-JOB" -> anthropic_error(400)
          after_tool?(body) -> anthropic_text("All done.")
          true -> task_call()
        end
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:turn_completed, ^sid, _}, 20_000

    assert Enum.any?(bodies(stub), &(first_user_text(&1) =~ "HELPER-JOB"))
    parent_next = bodies(stub) |> Enum.filter(&after_tool?/1) |> List.last()
    assert parent_next
    refute first_user_text(parent_next) =~ "HELPER-JOB"
    refute_sentinels(Jason.encode!(parent_next))
  end

  @tag native: %{"helpers" => 1, "summarize_at" => 50_000}
  @tag native_defaults: %{"provider_retries" => 0, "keep_recent_messages" => 2}
  test "helper and summary failures log no secret", %{issue: issue, agent: agent} = c do
    File.write!(Path.join(c.ws, "big.txt"), String.duplicate("abcd ", 50_000))

    stub =
      stub!(fn
        1, _body ->
          anthropic_tool_use("read_file", %{"path" => "big.txt"})

        2, _body ->
          anthropic_text("RUN-ONE-ANSWER")

        _n, body ->
          cond do
            summary_request?(body) -> anthropic_error(500)
            first_user_text(body) =~ "HELPER-JOB" -> anthropic_error(500)
            after_tool?(body) -> anthropic_text("All done.")
            true -> task_call()
          end
      end)

    sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
    assert_receive {:turn_completed, ^sid, _}, 20_000

    log =
      capture_log(fn ->
        sid = NativeAdapter.run(issue, agent.id, self(), c.opts)
        assert_receive {:turn_completed, ^sid, _}, 20_000
      end)

    requests = bodies(stub)
    assert Enum.any?(requests, &summary_request?/1)
    assert Enum.any?(requests, &(first_user_text(&1) =~ "HELPER-JOB"))

    assert log =~ "Summarization failed"
    assert log =~ "failed"
    assert log =~ "[REDACTED]"
    refute_sentinels(log)
    refute log =~ @echo

    assert :cympho_native_redaction in Keyword.keys(:logger.get_primary_config().filters)
  end

  defp task_call do
    anthropic_tool_use("task", %{
      "task_name" => "general-purpose",
      "instructions" => "HELPER-JOB check"
    })
  end
end
