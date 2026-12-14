defmodule Cympho.Native.SagentsContractTest do
  # Contract test (Task 1c): the sagents 0.21.8 AgentServer facts Tasks 21-23
  # rely on, proven against a Req.Test stub with no network.
  use ExUnit.Case, async: false

  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message
  alias LangChain.TokenUsage
  alias Sagents.AgentServer

  test "subscribe, add_message and one model call" do
    assert is_pid(Process.whereis(Sagents.Supervisor))
    assert is_pid(Process.whereis(Cympho.Native.AgentSupervisors))

    id = "native-contract-#{System.unique_integer([:positive])}"
    calls = :counters.new(1, [])
    Req.Test.set_req_test_to_shared()

    Req.Test.stub(Cympho.SagentsContractStub, fn conn ->
      :counters.add(calls, 1, 1)

      Req.Test.json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-sonnet-5-5",
        "content" => [%{"type" => "text", "text" => "pong"}],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 10, "output_tokens" => 2}
      })
    end)

    model =
      ChatAnthropic.new!(%{
        model: "claude-sonnet-5-5",
        api_key: "test-key",
        stream: false,
        retry_count: 0,
        req_opts: [plug: {Req.Test, Cympho.SagentsContractStub}]
      })

    {:ok, agent} =
      Sagents.Agent.new(
        %{
          agent_id: id,
          model: model,
          base_system_prompt: "Contract test",
          middleware: [],
          tools: []
        },
        replace_default_middleware: true
      )

    {:ok, sup} =
      DynamicSupervisor.start_child(Cympho.Native.AgentSupervisors, %{
        id: id,
        start:
          {Sagents.AgentSupervisor, :start_link_sync,
           [
             [
               name: Sagents.AgentSupervisor.get_name(id),
               agent_id: id,
               agent: agent,
               initial_state: Sagents.State.new!(%{agent_id: id})
             ]
           ]},
        restart: :temporary,
        type: :supervisor
      })

    on_exit(fn -> Process.exit(sup, :kill) end)

    assert {:ok, server_pid, _ref} = AgentServer.subscribe(id, [], self())
    Process.monitor(server_pid)
    assert_receive {:agent, {:status_changed, :idle, _}}

    assert :ok = AgentServer.add_message(id, Message.new_user!("ping"))

    assert_receive {:agent, {:status_changed, :running, _}}, 5_000
    assert_receive {:agent, {:llm_message, %Message{role: :assistant}}}, 5_000

    assert_receive {:agent,
                    {:user_request_completed, %{token_usage: %TokenUsage{input: 10, output: 2}}}},
                   5_000

    assert_receive {:agent, {:status_changed, :idle, _}}, 5_000
    refute_received {:DOWN, _, :process, ^server_pid, _}
    assert :counters.get(calls, 1) == 1
  end
end
