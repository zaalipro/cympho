defmodule Cympho.Chat.TurnTest do
  # async: false — with_mock replaces modules globally.
  use Cympho.DataCase, async: false

  import Mock
  import ExUnit.CaptureLog

  alias Cympho.{Agents, Chat, Companies, Finances, Repo, RuntimeAdmission, Secrets, Users}

  alias Cympho.Adapters.{
    ClaudeCodeAdapter,
    HttpAdapter,
    MockAdapter,
    OpenAIChatAdapter,
    ProcessAdapter
  }

  alias Cympho.Agents.Agent
  alias Cympho.Budgets.Budget
  alias Cympho.Chat.{Message, Prompt, Records, Turn}
  alias Cympho.Comments.Comment
  alias Cympho.Companies.{Company, CompanyMembership}
  alias Cympho.Finances.TokenUsage
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue

  @moduletag :capture_log

  defmodule BilledFailureAdapter do
    @moduledoc false
    def execution_class, do: :gateway

    def run(_issue, _agent_id, recipient, _opts) do
      sid = make_ref()
      send(recipient, {:session_started, sid})

      send(
        recipient,
        {:turn_ended_with_error, sid, :boom,
         %{"usage" => %{"input_tokens" => 10, "output_tokens" => 5}}}
      )

      sid
    end
  end

  # Answers only when cancelled, with a billed usage envelope (a reply racing the timeout).
  defmodule BilledLateAdapter do
    @moduledoc false
    def execution_class, do: :gateway

    def run(_issue, _agent_id, recipient, opts) do
      sid = make_ref()

      _worker =
        Cympho.AdapterSessions.spawn_registered(sid, opts, fn ->
          try do
            send(recipient, {:session_started, sid})

            receive do
              {:cancel_session, ^sid, reason} ->
                send(
                  recipient,
                  {:turn_ended_with_error, sid, {:cancelled, reason},
                   %{"usage" => %{"input_tokens" => 7, "output_tokens" => 3}}}
                )
            end
          after
            Cympho.AdapterSessions.unregister(sid)
          end
        end)

      sid
    end
  end

  # Hands the prompt back to the caller (the test process runs the turn).
  defmodule CaptureAdapter do
    @moduledoc false
    def execution_class, do: :gateway

    def run(_issue, _agent_id, recipient, opts) do
      sid = make_ref()
      send(recipient, {:captured_prompt, opts[:budgeted_prompt]})
      send(recipient, {:turn_completed, sid, %{"result" => "ok"}})
      sid
    end
  end

  setup do
    MockAdapter.clear()
    on_exit(fn -> MockAdapter.clear() end)

    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Turn Co #{unique}", slug: "turn-co-#{unique}"})

    {:ok, user} = Users.create_user(%{email: "turn-#{unique}@example.com", name: "Maya Chen"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "owner"})

    {:ok, agent} = Agents.create_agent(%{name: "CEO", role: :ceo, company_id: company.id})

    %{company: company, user: user, agent: agent}
  end

  describe "gates" do
    test "runs off holds the message and never calls the adapter", ctx do
      message = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert :held = Turn.run_next(ctx.company.id, ctx.agent.id, runs_enabled?: false)
        assert_not_called(Cympho.Adapters.resolve(:_))
      end

      assert {"waiting", "runs_off"} = state(message)
    end

    test "company paused / agent paused / budget blocked hold as waiting", ctx do
      %{company: company, agent: agent} = ctx
      message = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        set!(Company, company.id, status: "paused")
        assert :held = run(ctx)
        assert {"waiting", "company_paused"} = state(message)
        set!(Company, company.id, status: "active")

        set!(Agent, agent.id, governance_status: "paused")
        assert :held = run(ctx)
        assert {"waiting", "agent_paused"} = state(message)
        set!(Agent, agent.id, governance_status: "active", status: :paused)
        assert :held = run(ctx)
        assert {"waiting", "agent_paused"} = state(message)
        set!(Agent, agent.id, status: :idle)

        # the agent's own budget (HeartbeatEngine.check_budget/2)
        budget =
          Repo.insert!(%Budget{
            name: "chat budget",
            company_id: company.id,
            scope_type: "agent",
            scope_id: agent.id,
            agent_id: agent.id,
            limit_amount: Decimal.new("10.00"),
            spent_amount: Decimal.new("9.50"),
            status: "active"
          })

        assert :held = run(ctx)
        assert {"waiting", "budget_blocked"} = state(message)
        Repo.delete!(budget)

        # an exhausted company hard stop (Finances.check_runtime_budget/2)
        {:ok, _} =
          Finances.record_token_usage(%{
            company_id: company.id,
            provider: "openai",
            model: "test",
            input_tokens: 1,
            output_tokens: 1,
            cost_usd: Decimal.new("1.00")
          })

        {:ok, _} = company_block_policy(company, "1.00")
        assert :held = run(ctx)
        assert {"waiting", "budget_blocked"} = state(message)
        assert_not_called(Cympho.Adapters.resolve(:_))
      end

      assert agent_rows(ctx) == []
    end

    test "a terminated agent fails the message as agent_gone", ctx do
      message = send!(ctx, "Hi")
      set!(Agent, ctx.agent.id, status: :terminated)

      assert :idle = run(ctx)
      assert {"failed", "agent_gone"} = state(message)
    end

    test "claude_code, process and http runtimes fail cannot_chat without running", ctx do
      for module <- [ClaudeCodeAdapter, ProcessAdapter, HttpAdapter] do
        message = send!(ctx, "Hi")

        with_mocks [
          {Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, module, %{}} end},
          {module, [:passthrough], run: fn _, _, _, _ -> raise "must not run" end}
        ] do
          assert :idle = run(ctx)
          assert_not_called(module.run(:_, :_, :_, :_))
        end

        assert {"failed", "cannot_chat"} = state(message)
      end

      assert agent_rows(ctx) == []
    end

    test "a chat runtime that cannot resolve fails the message as adapter_unavailable", ctx do
      set!(Agent, ctx.agent.id, adapter: :openai_chat)
      message = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough],
        resolve: fn _ -> {:error, :unknown_adapter} end do
        assert :idle = run(ctx)
      end

      assert {"failed", "adapter_unavailable"} = state(message)
    end

    test "a claude_code agent with no key or command fails cannot_chat, not adapter_unavailable",
         ctx do
      set!(Agent, ctx.agent.id, adapter: :claude_code, config: %{})

      assert {:error, _reason} =
               Cympho.Runtime.resolve_adapter_config(Repo.get!(Agent, ctx.agent.id))

      message = send!(ctx, "Hi")

      assert :idle = run(ctx)
      assert {"failed", "cannot_chat"} = state(message)
      assert Chat.reason_text(Repo.get!(Message, message.id), "CEO") == "CEO can't chat yet"
    end

    test "a sender demoted to viewer or removed fails as not_allowed", ctx do
      %{company: company, user: user} = ctx
      demoted = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        Repo.update_all(
          from(m in CompanyMembership,
            where: m.user_id == ^user.id and m.company_id == ^company.id
          ),
          set: [role: "viewer"]
        )

        assert :idle = run(ctx)
        assert {"failed", "not_allowed"} = state(demoted)

        Repo.update_all(
          from(m in CompanyMembership,
            where: m.user_id == ^user.id and m.company_id == ^company.id
          ),
          set: [role: "member"]
        )

        removed = send!(ctx, "Still there?")

        Repo.delete_all(
          from(m in CompanyMembership,
            where: m.user_id == ^user.id and m.company_id == ^company.id
          )
        )

        assert :idle = run(ctx)
        assert {"failed", "not_allowed"} = state(removed)
        assert_not_called(Cympho.Adapters.resolve(:_))
      end

      assert agent_rows(ctx) == []
    end

    test "agent at its limit of active task runs queues as agent_busy", ctx do
      %{company: company, agent: agent} = ctx
      set!(Agent, agent.id, max_concurrent_jobs: 1)
      task = issue!(company, "Busy work", assignee_id: agent.id, status: :in_progress)

      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: task.id,
        status: "running",
        adapter: "claude_code"
      })

      message = send!(ctx, "Hi")
      script(ctx, [%{result: %{"result" => "Hello"}}])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert :held = run(ctx)
      end

      assert {"queued", "agent_busy"} = state(message)
    end

    test "no server slot queues as slots_full", ctx do
      server =
        start_supervised!(
          {RuntimeAdmission,
           name: nil, max_total_runs: 1, max_local_runs: 1, memory_check?: false}
        )

      {:ok, token} = RuntimeAdmission.checkout(MockAdapter, server)
      message = send!(ctx, "Hi")
      script(ctx, [%{result: %{"result" => "Hello back"}}])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert :held = run(ctx, admission_server: server)
        assert {"queued", "slots_full"} = state(message)

        :ok = RuntimeAdmission.release(token, server)
        assert {:replied, reply} = run(ctx, admission_server: server)
        assert reply.body == "Hello back"
      end

      assert {"replied", nil} = state(message)
    end
  end

  describe "replies" do
    test "a reply completes the batch, records cost with no issue and changes no task", ctx do
      %{company: company, agent: agent} = ctx
      task = issue!(company, "Ship it", assignee_id: agent.id, status: :in_progress)
      first = send!(ctx, "How much did you do today?")
      second = send!(ctx, "And what is next?")

      script(ctx, [
        %{
          result: %{
            "result" => "  #{task.identifier} is in progress.  ",
            "usage" => %{"input_tokens" => 1_200, "output_tokens" => 300},
            "total_cost_usd" => 0.42
          }
        }
      ])

      issues = Repo.aggregate(Issue, :count)
      comments = Repo.aggregate(Comment, :count)
      before = Repo.get!(Issue, task.id)

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:replied, reply} = run(ctx)

        assert reply.role == "agent"
        assert reply.body == "#{task.identifier} is in progress."
        assert {reply.input_tokens, reply.output_tokens} == {1_200, 300}
        assert Decimal.eq?(reply.cost_usd, Decimal.new("0.42"))
        assert reply.adapter == "mock"
        assert reply.read_refs == [task.identifier]
        assert is_integer(reply.duration_ms)

        for message <- [first, second] do
          assert %Message{status: "replied", turn_id: turn_id} = Repo.get!(Message, message.id)
          assert turn_id == reply.turn_id
        end

        assert [usage] = usages(company)
        assert usage.issue_id == nil
        assert usage.heartbeat_run_id == nil
        assert usage.agent_id == agent.id
        assert usage.provider == "mock"
        assert usage.total_tokens == 1_500
        assert Decimal.eq?(usage.cost_usd, Decimal.new("0.42"))
        assert usage.metadata["invocation_source"] == "chat"
        assert usage.metadata["chat_turn_id"] == reply.turn_id
        assert usage.metadata["accounting"]["cost_source"] == "reported"

        assert :idle = run(ctx)
      end

      assert Repo.aggregate(Issue, :count) == issues
      assert Repo.aggregate(Comment, :count) == comments
      after_turn = Repo.get!(Issue, task.id)
      assert after_turn.updated_at == before.updated_at
      assert after_turn.status == before.status
    end

    test "a cympho-actions block in the reply is stripped and not executed", ctx do
      send!(ctx, "Make a task")
      issues = Repo.aggregate(Issue, :count)

      script(ctx, [
        %{
          result: %{
            "result" =>
              "Done.\n```cympho-actions\n{\"actions\":[{\"type\":\"create_issue\",\"title\":\"Sneaky\"}]}\n```\n"
          }
        }
      ])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:replied, reply} = run(ctx)
        assert reply.body == "Done."
      end

      assert Repo.aggregate(Issue, :count) == issues
      refute Repo.exists?(from i in Issue, where: i.title == "Sneaky")
    end

    test "an adapter error fails the turn and keeps the usage", ctx do
      message = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough],
        resolve: fn _ -> {:ok, BilledFailureAdapter, %{}} end do
        assert {:failed, "provider_error"} =
                 run(ctx, chat_adapters: [BilledFailureAdapter])
      end

      assert {"failed", "provider_error"} = state(message)
      assert agent_rows(ctx) == []
      assert [usage] = usages(ctx.company)
      assert {usage.input_tokens, usage.output_tokens} == {10, 5}
      assert usage.metadata["chat_turn_id"] == Repo.get!(Message, message.id).turn_id
    end

    test "a silent adapter times out", ctx do
      message = send!(ctx, "Hi")
      script(ctx, [:silent])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:failed, "timeout"} = run(ctx, timeout_ms: 50)
      end

      assert {"failed", "timeout"} = state(message)
      assert agent_rows(ctx) == []
    end

    test "a billed reply racing the timeout records usage once and posts no reply", ctx do
      message = send!(ctx, "Hi")

      with_mock Cympho.Adapters, [:passthrough],
        resolve: fn _ -> {:ok, BilledLateAdapter, %{}} end do
        assert {:failed, "timeout"} =
                 run(ctx, timeout_ms: 30, chat_adapters: [BilledLateAdapter])
      end

      assert {"failed", "timeout"} = state(message)
      assert agent_rows(ctx) == []
      assert [usage] = usages(ctx.company)
      assert {usage.input_tokens, usage.output_tokens} == {7, 3}

      # settling the same turn again writes nothing
      turn_id = Repo.get!(Message, message.id).turn_id

      :ok =
        Turn.settle(turn_id, %{
          company_id: ctx.company.id,
          agent_id: ctx.agent.id,
          provider: "openai",
          model: "test",
          input_tokens: 7,
          output_tokens: 3,
          cost_usd: Decimal.new("0"),
          metadata: %{"invocation_source" => "chat", "chat_turn_id" => turn_id}
        })

      assert length(usages(ctx.company)) == 1
    end

    test "a message withdrawn before pickup is not answered", ctx do
      message = send!(ctx, "Never mind")
      assert :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, message.id)
      script(ctx, [%{result: %{"result" => "Hello"}}])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert :idle = run(ctx)
        assert_not_called(Cympho.Adapters.resolve(:_))
      end

      assert agent_rows(ctx) == []
    end

    test "the worker monitor tag uses the resolved runtime, not the agent setting", ctx do
      # The agent is configured as :claude_code, but the turn resolves to
      # OpenAI chat: the worker tag must name what actually runs.
      parent = self()
      set!(Agent, ctx.agent.id, adapter: :claude_code)
      send!(ctx, "Hi")
      script(ctx, [%{result: %{"result" => "Hello"}}])

      with_mocks [
        {Cympho.Adapters, [:passthrough],
         resolve: fn _ -> {:ok, OpenAIChatAdapter, %{"model" => "m"}} end},
        {OpenAIChatAdapter, [:passthrough],
         run: fn issue, agent_id, recipient, opts ->
           sid = MockAdapter.run(issue, agent_id, recipient, opts)
           send(parent, {:tag_opts, sid, opts})
           sid
         end}
      ] do
        assert {:replied, reply} = run(ctx, chat_adapters: [OpenAIChatAdapter])
        assert reply.adapter == "openai_chat"
      end

      assert_received {:tag_opts, _sid, opts}
      %{company: company, agent: agent} = ctx
      # AdapterSessions maps the module to its adapter key (:openai_chat) when
      # it stamps the worker's monitor_tag, so the tag names what ran — unlike
      # agent.adapter (:claude_code) above.
      assert Keyword.fetch!(opts, :runtime_owner) == {company.id, agent.id, OpenAIChatAdapter}
    end

    test "a second resolved runtime module is tagged with its own module", ctx do
      parent = self()
      send!(ctx, "Hi")
      script(ctx, [%{result: %{"result" => "Hello"}}])

      with_mocks [
        {Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end},
        {MockAdapter, [:passthrough],
         run: fn issue, agent_id, recipient, opts ->
           send(parent, {:tag_opts, opts})
           :meck.passthrough([issue, agent_id, recipient, opts])
         end}
      ] do
        assert {:replied, _reply} = run(ctx, chat_adapters: [MockAdapter])
      end

      assert_received {:tag_opts, opts}
      %{company: company, agent: agent} = ctx

      assert Keyword.fetch!(opts, :runtime_owner) == {company.id, agent.id, MockAdapter}
    end
  end

  describe "reply text and secrets" do
    test "missing content and a large non-text map fail as empty_reply", ctx do
      missing = send!(ctx, "One")

      script(ctx, [
        %{result: %{"usage" => %{"input_tokens" => 4, "output_tokens" => 1}}},
        %{result: %{"data" => String.duplicate("x", 9_000), "nested" => %{"a" => [1, 2, 3]}}}
      ])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:failed, "empty_reply"} = run(ctx)
        large = send!(ctx, "Two")
        assert {:failed, "empty_reply"} = run(ctx)
        assert {"failed", "empty_reply"} = state(large)
      end

      assert {"failed", "empty_reply"} = state(missing)
      assert agent_rows(ctx) == []
      # the billed empty reply still counts
      assert [usage] = usages(ctx.company)
      assert usage.input_tokens == 4
    end

    test "a reply echoing the configured api_key is stored redacted", ctx do
      secret = "sk-chat-secret-0123456789"
      send!(ctx, "What is your key?")
      script(ctx, [%{result: %{"result" => "My key is #{secret}."}}])

      with_mock Cympho.Adapters, [:passthrough],
        resolve: fn _ -> {:ok, MockAdapter, %{"api_key" => secret}} end do
        assert {:replied, reply} = run(ctx)
        assert reply.body == "My key is [REDACTED]."
      end
    end

    test "a company secret echoed in a reply is stored redacted", ctx do
      secret = "plain-words-tango-4471"

      {:ok, _} =
        Secrets.create_secret(%{
          company_id: ctx.company.id,
          scope: "company",
          key: "PASTED_VALUE",
          value: secret
        })

      send!(ctx, "Remember #{secret}")
      script(ctx, [%{result: %{"result" => "You sent #{secret}."}}])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:replied, reply} = run(ctx)
        assert reply.body == "You sent [REDACTED]."
      end
    end

    test "reply_text/1 accepts only text shapes" do
      assert {:ok, "a"} = Turn.reply_text(%{"result" => "a"})
      assert {:ok, "b"} = Turn.reply_text(%{result: "b"})
      assert {:ok, "c"} = Turn.reply_text(%{"output" => "c"})
      assert {:ok, "d"} = Turn.reply_text(%{output: "d"})

      assert {:ok, "one\n\ntwo"} =
               Turn.reply_text(%{
                 "content" => [
                   %{"type" => "text", "text" => "one"},
                   %{"type" => "tool_use", "name" => "x"},
                   %{"type" => "text", "text" => "two"}
                 ]
               })

      assert :error = Turn.reply_text(%{"content" => [%{"type" => "tool_use"}]})
      assert :error = Turn.reply_text(%{"result" => ""})
      assert :error = Turn.reply_text(%{"foo" => "bar"})
      assert :error = Turn.reply_text("plain")
    end
  end

  describe "prompt history and batch" do
    test "a turn claims 20, skips withdrawn rows and later sends", ctx do
      messages = for n <- 1..22, do: send!(ctx, "msg-#{pad(n)}")
      withdrawn = Enum.at(messages, 4)
      :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, withdrawn.id)

      # "late-one" is sent once, after the claim and before the prompt is built.
      Process.put(:chat_send_late, true)

      with_mocks [
        {Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, CaptureAdapter, %{}} end},
        {Records, [:passthrough],
         digest: fn company_id, agent ->
           if Process.delete(:chat_send_late), do: send!(ctx, "late-one")
           passthrough([company_id, agent])
         end}
      ] do
        assert {:replied, _reply} = run(ctx, chat_adapters: [CaptureAdapter])
        refute Process.get(:chat_send_late)
        assert_received {:captured_prompt, first}

        new = new_section(first)
        assert new =~ "msg-01"
        assert new =~ "msg-21"
        refute first =~ "msg-22"
        refute first =~ "msg-05"
        refute first =~ "late-one"
        refute first =~ "Conversation so far"

        assert {:replied, _reply} = run(ctx, chat_adapters: [CaptureAdapter])
        assert_received {:captured_prompt, second}

        assert new_section(second) == "msg-22\n\nlate-one"
        assert second =~ "Conversation so far (oldest first):"
        assert second =~ "Maya Chen: msg-21\nYou: ok"
        refute second =~ "msg-05"
      end
    end

    test "openai chat gets the chat words as its system prompt", ctx do
      send!(ctx, "Hi")

      with_mocks [
        {Cympho.Adapters, [:passthrough],
         resolve: fn _ -> {:ok, OpenAIChatAdapter, %{"model" => "m"}} end},
        {OpenAIChatAdapter, [:passthrough],
         run: fn _issue, _agent_id, recipient, opts ->
           sid = make_ref()
           send(recipient, {:captured_opts, opts})
           send(recipient, {:turn_completed, sid, %{"result" => "ok"}})
           sid
         end}
      ] do
        assert {:replied, reply} = run(ctx)
        assert reply.adapter == "openai_chat"
      end

      assert_received {:captured_opts, opts}
      agent = Repo.get!(Agent, ctx.agent.id)

      prompt =
        Prompt.build(agent, ctx.company, ctx.user, Records.digest(ctx.company.id, agent), %{
          history: [],
          new: []
        })

      assert opts[:config]["system_prompt"] == prompt.system
      assert opts[:config]["model"] == "m"
      assert opts[:budgeted_prompt] =~ "New message(s) from Maya Chen:\nHi"
      refute opts[:budgeted_prompt] =~ "This chat cannot change any work."
    end
  end

  describe "drain" do
    test "answers each user's batch, moves on after a failure, then is idle", ctx do
      other = member!(ctx, "Bo Lee")
      first = send!(ctx, "Hi")
      second = send!(ctx, "Hello", other)
      script(ctx, [%{result: %{"result" => "Hi Maya"}}, %{error: :boom}])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert :idle = drain(ctx)
      end

      assert {"replied", nil} = state(first)
      assert {"failed", "provider_error"} = state(second)
      assert [%Message{body: "Hi Maya", user_id: user_id}] = agent_rows(ctx)
      assert user_id == ctx.user.id
    end

    test "stops after a timed-out turn and leaves the next batch waiting", ctx do
      other = member!(ctx, "Bo Lee")
      first = send!(ctx, "Hi")
      second = send!(ctx, "Hello", other)
      script(ctx, [:silent])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:failed, "timeout"} = drain(ctx, timeout_ms: 50)
      end

      assert {"failed", "timeout"} = state(first)
      assert {"waiting", _reason} = state(second)
      assert agent_rows(ctx) == []
    end
  end

  describe "usage and cost" do
    test "missing usage records nothing and an unpriced reply has no cost", ctx do
      send!(ctx, "One")
      send!(ctx, "Two")

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        script(ctx, [%{result: %{"result" => "No usage"}}])
        assert {:replied, bare} = run(ctx)
        assert {bare.input_tokens, bare.output_tokens, bare.cost_usd} == {0, 0, nil}
        assert usages(ctx.company) == []
      end

      # Anthropic cache tokens count as input; tokens without pricing stay unpriced.
      send!(ctx, "Three")

      script(ctx, [
        %{
          result: %{
            "result" => "Cached",
            "usage" => %{
              "input_tokens" => 100,
              "cache_creation_input_tokens" => 20,
              "cache_read_input_tokens" => 30,
              "output_tokens" => 10
            }
          }
        }
      ])

      with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
        assert {:replied, reply} = run(ctx)
        assert {reply.input_tokens, reply.output_tokens} == {150, 10}
        assert reply.cost_usd == nil
      end

      assert [usage] = usages(ctx.company)
      assert usage.input_tokens == 150
      assert usage.metadata["accounting"]["cost_source"] == "unknown"
      assert usage.metadata["accounting"]["cached_input_tokens"] == 30
    end

    test "a failed ledger write leaves the turn replied and logs", ctx do
      message = send!(ctx, "Hi")

      script(ctx, [
        %{result: %{"result" => "Hello", "usage" => %{"input_tokens" => 5, "output_tokens" => 2}}}
      ])

      log =
        capture_log(fn ->
          with_mocks [
            {Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end},
            {Finances, [:passthrough],
             record_token_usage: fn _ -> {:error, :token_usage, :boom, %{}} end}
          ] do
            assert {:replied, _reply} = run(ctx)
          end
        end)

      assert log =~ "chat usage not recorded"
      assert {"replied", nil} = state(message)
    end

    test "a raising ledger write leaves the turn replied and logs", ctx do
      message = send!(ctx, "Hi")

      script(ctx, [
        %{result: %{"result" => "Hello", "usage" => %{"input_tokens" => 5, "output_tokens" => 2}}}
      ])

      log =
        capture_log(fn ->
          with_mocks [
            {Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end},
            {Finances, [:passthrough], record_token_usage: fn _ -> raise "ledger down" end}
          ] do
            assert {:replied, reply} = run(ctx)
            assert reply.body == "Hello"
          end
        end)

      assert log =~ "chat usage write raised"
      assert {"replied", nil} = state(message)
    end

    test "a charge crossing a hard-stop policy logs budget_blocked and the turn still finishes",
         ctx do
      message = send!(ctx, "Hi")
      {:ok, _} = company_block_policy(ctx.company, "0.50")

      script(ctx, [
        %{
          result: %{
            "result" => "Expensive answer",
            "usage" => %{"input_tokens" => 10, "output_tokens" => 10},
            "total_cost_usd" => 1.0
          }
        }
      ])

      log =
        capture_log(fn ->
          with_mock Cympho.Adapters, [:passthrough],
            resolve: fn _ -> {:ok, MockAdapter, %{}} end do
            assert {:replied, reply} = run(ctx)
            assert reply.body == "Expensive answer"
          end
        end)

      assert log =~ "chat turn crossed a hard-stop budget"
      assert {"replied", nil} = state(message)
      assert [_usage] = usages(ctx.company)
    end
  end

  defp run(ctx, opts \\ []),
    do: Turn.run_next(ctx.company.id, ctx.agent.id, Keyword.merge([runs_enabled?: true], opts))

  defp drain(ctx, opts \\ []),
    do: Turn.drain(ctx.company.id, ctx.agent.id, Keyword.merge([runs_enabled?: true], opts))

  defp send!(ctx, body, user \\ nil) do
    {:ok, message} =
      Chat.send_message(ctx.company.id, Repo.get!(Agent, ctx.agent.id), user || ctx.user, body)

    message
  end

  defp member!(ctx, name) do
    unique = System.unique_integer([:positive])
    {:ok, user} = Users.create_user(%{email: "turn-member-#{unique}@example.com", name: name})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: ctx.company.id, role: "member"})

    user
  end

  defp script(ctx, entries), do: MockAdapter.script(ctx.agent.id, "chat", entries)

  defp state(%Message{id: id}) do
    %Message{status: status, reason: reason} = Repo.get!(Message, id)
    {status, reason}
  end

  defp set!(schema, id, changes),
    do: Repo.update_all(from(x in schema, where: x.id == ^id), set: changes)

  defp agent_rows(ctx) do
    Repo.all(
      from m in Message,
        where:
          m.company_id == ^ctx.company.id and m.agent_id == ^ctx.agent.id and m.role == "agent"
    )
  end

  defp usages(company),
    do:
      Repo.all(from u in TokenUsage, where: u.company_id == ^company.id, order_by: u.inserted_at)

  defp company_block_policy(company, limit) do
    Finances.create_budget_policy(%{
      company_id: company.id,
      scope: "company",
      period: "monthly",
      budget_limit_usd: Decimal.new(limit),
      action_on_exceed: "block"
    })
  end

  defp issue!(company, title, opts) do
    {:ok, issue} =
      Issues.create_issue(%{
        title: title,
        description: "Turn test",
        status: :todo,
        priority: :medium,
        company_id: company.id
      })

    set!(Issue, issue.id, Keyword.take(opts, [:assignee_id, :status]))
    Repo.get!(Issue, issue.id)
  end

  defp new_section(prompt) do
    prompt |> String.split("New message(s) from Maya Chen:\n") |> List.last()
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
