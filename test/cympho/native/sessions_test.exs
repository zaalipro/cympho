defmodule Cympho.Native.SessionsTest do
  use Cympho.DataCase, async: false

  import ExUnit.CaptureLog

  alias Cympho.{Agents, Companies, Issues}
  alias Cympho.Native.{Broker, NativeAgentSession, Run, Sessions, Usage}

  @state %{"version" => 2, "state" => %{"messages" => []}}

  setup do
    %{company: c1, agent: a1, issue: i1} = fixture("one")
    %{company: c2} = fixture("two")

    run = %Run{
      company_id: c1.id,
      agent_id: a1.id,
      issue_id: i1.id,
      session_id: make_ref(),
      secrets: ["SENTINEL-SECRET-1"],
      usage: Usage.new(),
      run_id: nil
    }

    server_id = "native:#{c1.id}:#{a1.id}:#{i1.id}"
    {:ok, owner} = Broker.open(run, self())
    on_exit(fn -> Broker.close(server_id, owner) end)

    scope = %{
      server_id: server_id,
      company_id: c1.id,
      agent_id: a1.id,
      issue_id: i1.id,
      provider: "anthropic",
      model: "claude-sonnet-5-5",
      fingerprint: "f1"
    }

    %{scope: scope, server_id: server_id, owner: owner, c1: c1, a1: a1, i1: i1, c2: c2}
  end

  test "saves, replaces, loads and isolates by company and fingerprint", ctx do
    %{scope: scope} = ctx

    assert Sessions.persist_state(scope, @state, nil) == :ok
    assert [%NativeAgentSession{state_version: 2}] = rows(ctx)
    assert Sessions.load_state(scope, nil) == {:ok, @state}

    second = %{"version" => 2, "state" => %{"messages" => [%{"content" => "second"}]}}
    assert Sessions.persist_state(scope, second, nil) == :ok
    assert length(rows(ctx)) == 1
    assert Sessions.load_state(scope, nil) == {:ok, second}

    assert Sessions.load_state(%{scope | company_id: ctx.c2.id}, nil) == {:error, :not_found}

    assert Sessions.load_state(%{scope | fingerprint: "f2"}, nil) == {:error, :not_found}
    assert rows(ctx) == []
  end

  test "a nil scope never queries" do
    test_pid = self()
    handler = "native-sessions-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cympho, :repo, :query],
      fn _event, _measurements, _metadata, pid ->
        if self() == pid, do: send(pid, :repo_query)
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert Sessions.persist_state(nil, %{}, nil) == :ok
    assert Sessions.load_state(nil, nil) == {:error, :not_found}
    refute_received :repo_query
  end

  test "after the run is closed nothing is saved", ctx do
    assert Broker.close(ctx.server_id, ctx.owner) == :ok
    assert Sessions.persist_state(ctx.scope, @state, nil) == :ok
    assert rows(ctx) == []
  end

  test "a second row for the same company, agent and issue is refused", ctx do
    assert Sessions.persist_state(ctx.scope, @state, nil) == :ok

    attrs = %{
      company_id: ctx.c1.id,
      agent_id: ctx.a1.id,
      issue_id: ctx.i1.id,
      provider: "anthropic",
      model: "claude-sonnet-5-5",
      fingerprint: "f1",
      state_data: @state,
      state_version: 2,
      state_bytes: 10
    }

    assert {:error, changeset} =
             Repo.insert(NativeAgentSession.changeset(%NativeAgentSession{}, attrs))

    assert Enum.any?(changeset.errors, fn {_field, {_msg, opts}} ->
             opts[:constraint_name] == "native_agent_sessions_company_agent_issue_index"
           end)
  end

  test "a new company has empty native defaults" do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Native Defaults #{unique}", slug: "nd-#{unique}"})

    assert Repo.reload!(company).native_defaults == %{}
  end

  test "a state over 16 MiB is refused, the prior row deleted and the server marked stale",
       ctx do
    put_generation(ctx)
    assert Sessions.persist_state(ctx.scope, @state, nil) == :ok
    assert length(rows(ctx)) == 1

    big = %{"version" => 2, "big" => String.duplicate("a", 16_777_300)}

    log =
      capture_log(fn ->
        assert Sessions.persist_state(ctx.scope, big, nil) == :ok
      end)

    assert rows(ctx) == []
    assert Broker.generation(ctx.server_id).stale?
    assert log =~ "native session too large to save"
  end

  test "a state containing a secret is refused and the server marked stale", ctx do
    put_generation(ctx)
    assert Sessions.persist_state(ctx.scope, @state, nil) == :ok

    secret_state = %{"version" => 2, "state" => %{"messages" => ["key SENTINEL-SECRET-1"]}}

    log =
      capture_log(fn ->
        assert Sessions.persist_state(ctx.scope, secret_state, nil) == :ok
      end)

    assert rows(ctx) == []
    assert Broker.generation(ctx.server_id).stale?
    assert log =~ "native session not saved: it contains a secret"
  end

  defp put_generation(ctx) do
    s = spawn(fn -> Process.sleep(:infinity) end)
    s2 = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      Process.exit(s, :kill)
      Process.exit(s2, :kill)
    end)

    assert Broker.put_generation(ctx.server_id, ctx.owner, %{
             sup: s,
             server: s2,
             server_fingerprint: "x"
           }) == :ok
  end

  defp rows(ctx) do
    Repo.all(
      from s in NativeAgentSession,
        where:
          s.company_id == ^ctx.c1.id and s.agent_id == ^ctx.a1.id and s.issue_id == ^ctx.i1.id
    )
  end

  defp fixture(suffix) do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Native Sessions #{suffix} #{unique}",
        slug: "native-sessions-#{suffix}-#{unique}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Agent #{suffix} #{unique}",
        role: :engineer,
        status: :idle,
        adapter: :openai_chat,
        config: %{"provider" => "openai", "model" => "gpt-5.4-mini"}
      })

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Native issue #{suffix} #{unique}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    %{company: company, agent: agent, issue: issue}
  end
end
