defmodule Cympho.RuntimeAdmissionLocalCommandTest do
  use ExUnit.Case, async: false

  alias Cympho.RuntimeAdmission

  defp limiter(opts) do
    name = :"limiter_#{System.unique_integer([:positive])}"
    start_supervised!({RuntimeAdmission, Keyword.put(opts, :name, name)})
    name
  end

  defp hold(server, fun) do
    test = self()

    pid =
      spawn(fn ->
        # Exit with the test so no holder outlives it.
        Process.monitor(test)
        result = fun.()
        send(test, {:held, self(), result})
        holder_loop(test, server)
      end)

    assert_receive {:held, ^pid, result}
    {pid, result}
  end

  defp holder_loop(test, server) do
    receive do
      {:ack, token} ->
        send(test, {:acked, self(), RuntimeAdmission.local_process_started(token, server)})
        holder_loop(test, server)

      :release ->
        :ok

      {:DOWN, _ref, :process, ^test, _reason} ->
        :ok
    end
  end

  defp release(pid) do
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  test "a command uses a local slot but no total slot" do
    server = limiter(max_total_runs: 1, max_local_runs: 1, memory_check?: false)

    {_a, {:ok, _}} = hold(server, fn -> RuntimeAdmission.checkout(:openai_chat, server) end)
    {b, {:ok, token}} = hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    send(b, {:ack, token})
    assert_receive {:acked, ^b, :ok}

    assert %{total_running: 1, local_running: 1} = RuntimeAdmission.snapshot(server)

    assert {_c, {:error, :local_slots_exhausted}} =
             hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    assert {_d, {:error, :total_slots_exhausted}} =
             hold(server, fn -> RuntimeAdmission.checkout(:openai_chat, server) end)

    release(b)

    assert {_, {:ok, _}} = hold(server, fn -> RuntimeAdmission.checkout_command(server) end)
  end

  test "a command respects the memory gate and start-pending" do
    {:ok, sample} = Agent.start_link(fn -> {:error, :unavailable} end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    server =
      limiter(
        max_total_runs: 2,
        max_local_runs: 2,
        memory_check?: true,
        sampler: fn -> Agent.get(sample, & &1) end,
        clock: fn -> Agent.get(clock, & &1) end
      )

    set_sample = fn value ->
      Agent.update(clock, &(&1 + 5_001))
      Agent.update(sample, fn _ -> value end)
    end

    set_sample.({:ok, %{available_bytes: 0, total_bytes: 1, source: :host}})

    assert {_, {:error, :host_memory_low}} =
             hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    set_sample.({:error, :unavailable})

    assert {_, {:error, :host_memory_unknown}} =
             hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    set_sample.(
      {:ok,
       %{
         available_bytes: 64 * 1024 * 1024 * 1024,
         total_bytes: 128 * 1024 * 1024 * 1024,
         source: :host
       }}
    )

    {e, {:ok, token_e}} = hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    assert {_f, {:error, :local_slots_exhausted}} =
             hold(server, fn -> RuntimeAdmission.checkout_command(server) end)

    send(e, {:ack, token_e})
    assert_receive {:acked, ^e, :ok}

    assert {_, {:ok, _}} = hold(server, fn -> RuntimeAdmission.checkout_command(server) end)
  end
end
