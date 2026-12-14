defmodule Cympho.Native.BrokerTest do
  use ExUnit.Case, async: false

  alias Cympho.Native.{Broker, Run, Usage}

  defp fake_run(secrets) do
    %Run{
      company_id: "c",
      agent_id: "a",
      issue_id: "i-#{System.unique_integer([:positive])}",
      session_id: make_ref(),
      secrets: secrets,
      usage: Usage.new(),
      run_id: nil
    }
  end

  defp sleeper do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # A runner that reports the stop message it receives to the test.
  defp reporting_runner do
    test = self()

    pid =
      spawn(fn ->
        receive do
          {:native_stop, _} = msg -> send(test, {:stopped, self(), msg})
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp eventually(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 3_000

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within 3 s")

      true ->
        Process.sleep(20)
        eventually(fun, deadline)
    end
  end

  defp dead?(pid), do: not Process.alive?(pid)

  test "owner tokens guard every mutation and revocation stops tool calls" do
    run = fake_run(["S1"])
    id = Run.server_id(run)
    w = sleeper()

    {:ok, owner} = Broker.open(run, w)
    assert {:ok, %Run{owner: ^owner}} = Broker.active(id)
    assert "S1" in Broker.active_secrets()

    assert Broker.open(run, sleeper()) == {:error, :busy}
    assert {:ok, %Run{owner: ^owner}} = Broker.active(id)

    pid = sleeper()
    gen = %{sup: sleeper(), server: sleeper(), server_fingerprint: "x"}
    # A real generation and runner, so the wrong-owner calls have something to hit.
    assert Broker.put_generation(id, owner, gen) == :ok
    runner = reporting_runner()
    assert Broker.add_runner(id, owner, runner) == :ok

    assert Broker.revoke(id, make_ref()) == :ok
    assert Broker.close(id, make_ref()) == :ok
    assert Broker.mark_stale(id, make_ref()) == :ok
    assert %{stale?: false} = Broker.generation(id)
    assert {:ok, %Run{owner: ^owner}} = Broker.active(id)
    assert Broker.add_runner(id, make_ref(), pid) == {:error, :revoked}
    assert Broker.put_generation(id, make_ref(), gen) == {:error, :revoked}
    assert Broker.stop_runners(id, make_ref()) == []
    refute_receive {:stopped, ^runner, _}, 100
    assert MapSet.member?(:ets.lookup_element(:cympho_native_runs, id, 2).runners, runner)
    assert Broker.stop_runners(id, owner) == [runner]
    assert_receive {:stopped, ^runner, {:native_stop, ^id}}
    assert Broker.with_run(id, fn _ -> :ran end, "M") == :ran

    assert Broker.revoke(id, owner) == :ok
    assert Broker.active(id) == {:error, :revoked}
    assert %Run{owner: ^owner} = Broker.run(id)
    assert Broker.with_run(id, fn _ -> :ran end, "M") == {:error, "M"}
    assert Broker.add_runner(id, owner, pid) == {:error, :revoked}

    assert Broker.close(id, owner) == :ok
    assert Broker.run(id) == nil
    refute "S1" in Broker.active_secrets()

    {:ok, owner2} = Broker.open(run, w)
    assert owner2 != owner
    assert "S1" in Broker.active_secrets()
    assert Broker.close(id, owner2) == :ok
    refute "S1" in Broker.active_secrets()
  end

  test "runners are stopped on request and removed when they die" do
    run = fake_run([])
    id = Run.server_id(run)
    {:ok, owner} = Broker.open(run, sleeper())

    r =
      spawn(fn ->
        receive do
          {:native_stop, ^id} -> :ok
        end
      end)

    ref = Process.monitor(r)
    assert Broker.add_runner(id, owner, r) == :ok
    assert Broker.stop_runners(id, owner) == [r]
    assert_receive {:DOWN, ^ref, :process, ^r, _}

    r2 = sleeper()
    assert Broker.add_runner(id, owner, r2) == :ok
    assert MapSet.member?(:ets.lookup_element(:cympho_native_runs, id, 2).runners, r2)
    Process.exit(r2, :kill)

    eventually(fn ->
      MapSet.size(:ets.lookup_element(:cympho_native_runs, id, 2).runners) == 0
    end)

    assert Broker.close(id, owner) == :ok
  end

  test "a dead worker is cleaned up and the id stays busy until cleanup ends" do
    run = fake_run([])
    id = Run.server_id(run)
    test = self()
    w = sleeper()
    {:ok, owner_a} = Broker.open(run, w)

    runner =
      spawn(fn ->
        receive do
          {:native_stop, _} ->
            send(test, :runner_stopping)
            Process.sleep(500)
        end
      end)

    assert Broker.add_runner(id, owner_a, runner) == :ok
    sup = sleeper()
    server = sleeper()

    assert Broker.put_generation(id, owner_a, %{sup: sup, server: server, server_fingerprint: "x"}) ==
             :ok

    Process.exit(w, :kill)
    assert_receive :runner_stopping, 3_000

    entry = :ets.lookup_element(:cympho_native_runs, id, 2)
    other = Task.async(fn -> Broker.open(run, self()) end)
    assert Task.await(other) == {:error, :busy}
    assert :ets.lookup_element(:cympho_native_runs, id, 2) == entry

    eventually(fn -> dead?(runner) and dead?(sup) and dead?(server) end)
    eventually(fn -> Broker.run(id) == nil end)

    {:ok, owner_b} = Broker.open(run, sleeper())
    assert owner_b != owner_a
    assert Broker.revoke(id, owner_a) == :ok
    assert Broker.close(id, owner_a) == :ok
    assert {:ok, %Run{owner: ^owner_b}} = Broker.active(id)
    assert Broker.close(id, owner_b) == :ok
  end

  test "cleanup that outlives a Broker restart leaves the replacement run alone" do
    run = fake_run([])
    id = Run.server_id(run)
    test = self()
    w = sleeper()
    {:ok, owner_a} = Broker.open(run, w)

    runner =
      spawn(fn ->
        receive do
          {:native_stop, _} -> send(test, {:runner_stopping, self()})
        end

        receive do
          :release -> :ok
        end
      end)

    on_exit(fn -> Process.exit(runner, :kill) end)
    assert Broker.add_runner(id, owner_a, runner) == :ok

    before = Task.Supervisor.children(Cympho.TaskSupervisor)
    Process.exit(w, :kill)
    assert_receive {:runner_stopping, ^runner}, 3_000
    cleanup = Task.Supervisor.children(Cympho.TaskSupervisor) -- before
    assert cleanup != []
    Process.sleep(100)

    broker = Process.whereis(Broker)
    Process.exit(broker, :kill)

    owner_b =
      Enum.find_value(1..150, fn _ ->
        Process.sleep(20)
        new_broker = Process.whereis(Broker)

        if is_pid(new_broker) and new_broker != broker do
          try do
            case Broker.open(run, sleeper()) do
              {:ok, owner} -> owner
              _ -> nil
            end
          catch
            :exit, _ -> nil
          end
        end
      end)

    assert is_reference(owner_b)
    sup = sleeper()
    server = sleeper()

    assert Broker.put_generation(id, owner_b, %{sup: sup, server: server, server_fingerprint: "x"}) ==
             :ok

    refs = Enum.map(cleanup, &Process.monitor/1)
    send(runner, :release)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 3_000)

    assert Process.alive?(sup)
    assert Process.alive?(server)
    assert {:ok, %Run{owner: ^owner_b}} = Broker.active(id)
    assert Broker.close(id, owner_b) == :ok
  end

  test "the generation follows its current supervisor and force_stop kills retained pids" do
    run = fake_run([])
    id = Run.server_id(run)
    {:ok, owner} = Broker.open(run, sleeper())

    a = sleeper()
    b = sleeper()

    assert Broker.put_generation(id, owner, %{sup: a, server: sleeper(), server_fingerprint: "x"}) ==
             :ok

    assert Broker.put_generation(id, owner, %{sup: b, server: sleeper(), server_fingerprint: "x"}) ==
             :ok

    Process.exit(a, :kill)
    Process.sleep(50)
    assert %{sup: ^b, stale?: false} = Broker.generation(id)

    Process.exit(b, :kill)
    eventually(fn -> Broker.generation(id) == nil end)

    sup = sleeper()
    server = sleeper()

    assert Broker.put_generation(id, owner, %{sup: sup, server: server, server_fingerprint: "x"}) ==
             :ok

    assert Broker.mark_stale(id, owner) == :ok
    assert %{stale?: true} = Broker.generation(id)

    assert Sagents.AgentSupervisor.get_pid(id) == {:error, :not_found}
    assert Broker.force_stop(id) == :ok
    assert dead?(sup)
    assert dead?(server)

    assert Broker.close(id, owner) == :ok
    assert Broker.force_stop("native:c:a:none-#{System.unique_integer([:positive])}") == :ok
  end

  test "the provider record keeps the main model's last response" do
    run = fake_run([])
    id = Run.server_id(run)
    {:ok, owner} = Broker.open(run, sleeper())

    assert Broker.record_provider_response({id, :main}, {:status, 529}) == :ok
    assert Broker.last_provider_response(id) == {:status, 529}
    assert Broker.record_provider_response({id, :helper}, {:status, 200}) == :ok
    assert Broker.last_provider_response(id) == {:status, 529}

    assert Broker.close(id, owner) == :ok
    Broker.record_provider_response({id, :main}, {:status, 529})
    Broker.record_provider_response({id, :helper}, {:status, 200})

    {:ok, owner2} = Broker.open(run, sleeper())
    assert Broker.last_provider_response(id) == nil
    assert :ets.lookup(:cympho_native_responses, {id, :helper}) == []
    assert Broker.close(id, owner2) == :ok
  end

  test "losing the sagents registry restarts the Broker and every Native tree" do
    {:ok, probe} =
      DynamicSupervisor.start_child(Cympho.Native.AgentSupervisors, %{
        id: :probe,
        start: {Agent, :start_link, [fn -> 0 end]},
        restart: :temporary
      })

    broker = Process.whereis(Broker)
    probe_ref = Process.monitor(probe)
    broker_ref = Process.monitor(broker)

    Process.exit(Process.whereis(Sagents.RegistryWatcher), :kill)

    assert_receive {:DOWN, ^probe_ref, :process, ^probe, _}, 3_000
    assert_receive {:DOWN, ^broker_ref, :process, ^broker, _}, 3_000

    run = fake_run([])
    id = Run.server_id(run)
    worker = sleeper()

    eventually(fn ->
      new_broker = Process.whereis(Broker)

      if is_pid(new_broker) and new_broker != broker do
        result =
          try do
            Broker.open(run, worker)
          catch
            :exit, reason -> {:exit, reason}
          end

        case result do
          {:ok, owner} ->
            Broker.close(id, owner)
            true

          {:error, :unavailable} ->
            false

          _exit ->
            false
        end
      else
        false
      end
    end)
  end
end
