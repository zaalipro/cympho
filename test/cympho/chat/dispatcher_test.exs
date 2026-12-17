defmodule Cympho.Chat.DispatcherTest do
  # async: false — the dispatcher is a named process, runs the shared sandbox
  # and flips the global agent-runs switch; with_mock is global too.
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.{Agents, Chat, Companies, Repo, Users}
  alias Cympho.Adapters.MockAdapter
  alias Cympho.Chat.{Dispatcher, Message}

  @moduletag :capture_log

  setup do
    MockAdapter.clear()
    original = Application.get_env(:cympho, :orchestrator)

    on_exit(fn ->
      Application.put_env(:cympho, :orchestrator, original)
      MockAdapter.clear()
    end)

    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Dispatch Co #{unique}", slug: "dispatch-#{unique}"})

    {:ok, user} = Users.create_user(%{email: "dispatch-#{unique}@example.com", name: "Maya"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "owner"})

    {:ok, agent} = Agents.create_agent(%{name: "CEO", role: :ceo, company_id: company.id})

    %{company: company, user: user, agent: agent, orchestrator: original}
  end

  test "boot fails stale reading rows", ctx do
    message = send!(ctx, "Hi")
    [_] = Chat.claim([message.id], Ecto.UUID.generate())

    start!()

    assert %Message{status: "failed", reason: "interrupted"} = Repo.get!(Message, message.id)
  end

  test "a boot while runs are off holds earlier holds as runs_off", ctx do
    busy = send!(ctx, "Busy")
    :ok = Chat.set_hold([busy.id], "queued", "agent_busy")
    paused = send!(ctx, "Paused")
    :ok = Chat.set_hold([paused.id], "waiting", "agent_paused")
    plain = send!(ctx, "Plain")
    Repo.update_all(from(m in Message, where: m.id == ^plain.id), set: [reason: nil])
    :ok = Chat.subscribe(ctx.company.id, ctx.user.id)

    start!()

    for message <- [busy, paused, plain] do
      assert %Message{status: "waiting", reason: "runs_off"} = Repo.get!(Message, message.id)
    end

    assert_receive {:agent_chat, %{agent_id: agent_id, event: :updated}}
    assert agent_id == ctx.agent.id
  end

  test "a tick fails reading rows older than any live turn", ctx do
    start!()
    old = send!(ctx, "Old")
    fresh = send!(ctx, "Fresh")
    [_] = Chat.claim([old.id], Ecto.UUID.generate())
    [_] = Chat.claim([fresh.id], Ecto.UUID.generate())
    long_ago = DateTime.utc_now() |> DateTime.add(-301, :second) |> DateTime.truncate(:second)
    Repo.update_all(from(m in Message, where: m.id == ^old.id), set: [picked_up_at: long_ago])

    send(Dispatcher, :tick)
    _ = :sys.get_state(Dispatcher)

    assert %Message{status: "failed", reason: "interrupted"} = Repo.get!(Message, old.id)
    assert %Message{status: "reading"} = Repo.get!(Message, fresh.id)
  end

  test "kick runs at most one worker per agent", ctx do
    runs_on(ctx)
    MockAdapter.script(ctx.agent.id, "chat", [:silent])

    with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
      start_supervised!(Dispatcher)
      first = send!(ctx, "First")
      wait_until(fn -> assert Repo.get!(Message, first.id).status == "reading" end)

      second = send!(ctx, "Second")
      :ok = Dispatcher.kick(ctx.company.id, ctx.agent.id)
      :ok = Dispatcher.kick(ctx.company.id, ctx.agent.id)

      assert [{_ref, {company_id, agent_id}}] = Map.to_list(:sys.get_state(Dispatcher).workers)
      assert {company_id, agent_id} == {ctx.company.id, ctx.agent.id}
      assert Repo.get!(Message, second.id).status == "waiting"

      stop_supervised!(Dispatcher)
    end
  end

  test "a restart fails the reading row and fences the late reply", ctx do
    runs_on(ctx)
    MockAdapter.script(ctx.agent.id, "chat", [:silent])

    with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
      start_supervised!(Dispatcher)
      message = send!(ctx, "Hi")
      wait_until(fn -> assert Repo.get!(Message, message.id).status == "reading" end)
      turn_id = Repo.get!(Message, message.id).turn_id

      stop_supervised!(Dispatcher)
      start!()

      assert %Message{status: "failed", reason: "interrupted"} = Repo.get!(Message, message.id)
      assert {:error, :stale_turn} = Chat.complete_turn(turn_id, %{body: "Late reply"})
      refute Repo.exists?(from m in Message, where: m.turn_id == ^turn_id and m.role == "agent")

      stop_supervised!(Dispatcher)
    end
  end

  test "a worker that dies while reading fails its row and frees the agent", ctx do
    runs_on(ctx)
    MockAdapter.script(ctx.agent.id, "chat", [:silent])

    with_mock Cympho.Adapters, [:passthrough], resolve: fn _ -> {:ok, MockAdapter, %{}} end do
      dispatcher = start!()
      message = send!(ctx, "Hi")
      wait_until(fn -> assert Repo.get!(Message, message.id).status == "reading" end)

      # the worker is the dispatcher's one link under Cympho.TaskSupervisor
      {:links, links} = Process.info(dispatcher, :links)
      [worker] = Enum.filter(Task.Supervisor.children(Cympho.TaskSupervisor), &(&1 in links))
      Process.exit(worker, :kill)

      wait_until(fn ->
        assert %Message{status: "failed", reason: "interrupted"} = Repo.get!(Message, message.id)
      end)

      assert Process.alive?(dispatcher)
      assert :sys.get_state(Dispatcher).workers == %{}

      stop_supervised!(Dispatcher)
    end
  end

  test "while runs are off a kick starts no worker", ctx do
    start_supervised!(Dispatcher)
    message = send!(ctx, "Hi")
    :ok = Dispatcher.kick(ctx.company.id, ctx.agent.id)

    assert :sys.get_state(Dispatcher).workers == %{}
    assert %Message{status: "waiting", reason: "runs_off"} = Repo.get!(Message, message.id)
  end

  test "kick is a no-op when the dispatcher is not running", ctx do
    assert :ok = Dispatcher.kick(ctx.company.id, ctx.agent.id)
  end

  # Waits for the boot sweep (handle_continue) before the test reads rows.
  defp start! do
    pid = start_supervised!(Dispatcher)
    _ = :sys.get_state(Dispatcher)
    pid
  end

  defp runs_on(ctx) do
    Application.put_env(:cympho, :orchestrator, Keyword.put(ctx.orchestrator, :enabled, true))
  end

  defp send!(ctx, body) do
    {:ok, message} = Chat.send_message(ctx.company.id, ctx.agent, ctx.user, body)
    message
  end
end
