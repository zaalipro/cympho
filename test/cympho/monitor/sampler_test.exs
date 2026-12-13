defmodule Cympho.Monitor.SamplerTest do
  # Not async: one test registers the default sampler name.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Cympho.Monitor.Sampler

  @moduletag :capture_log
  @empty %{current: nil, history: []}
  @usage %{used: 6, total: 16, available: 10}

  setup do
    %{company: Ecto.UUID.generate(), other: Ecto.UUID.generate(), agent: Ecto.UUID.generate()}
  end

  test "keeps the latest sample per minute with nil placeholders only between points", ctx do
    name =
      run([
        sample(~U[2026-12-13 10:04:10Z]),
        sample(~U[2026-12-13 10:04:50Z], app_ram: 2),
        sample(~U[2026-12-13 10:06:20Z])
      ])

    view = Sampler.read(ctx.company, :minute, name)

    assert Enum.map(view.history, & &1.at.minute) == [4, 5, 6]
    assert [first, gap, last] = view.history
    assert first.at == ~U[2026-12-13 10:04:50Z]
    assert first.app_ram == 2

    assert gap == %{
             at: ~U[2026-12-13 10:05:00Z],
             ram: nil,
             disk: nil,
             app_ram: nil,
             agents: %{},
             active: nil,
             runtimes: %{}
           }

    assert last.at == ~U[2026-12-13 10:06:20Z]
    assert view.current == last
  end

  test "hourly history keeps the latest sample per hour with gaps between hours", ctx do
    name =
      run([
        sample(~U[2026-12-13 10:04:00Z]),
        sample(~U[2026-12-13 10:06:00Z]),
        sample(~U[2026-12-13 12:30:00Z])
      ])

    view = Sampler.read(ctx.company, :hour, name)

    assert Enum.map(view.history, & &1.at) == [
             ~U[2026-12-13 10:06:00Z],
             ~U[2026-12-13 11:00:00Z],
             ~U[2026-12-13 12:30:00Z]
           ]

    assert Enum.at(view.history, 1).ram == nil
    assert view.current.at == ~U[2026-12-13 12:30:00Z]
  end

  test "scopes agents and active adapters to the company and keeps unknown readings nil", ctx do
    lost = Ecto.UUID.generate()
    foreign = Ecto.UUID.generate()

    agents = %{
      {ctx.company, ctx.agent} => 300,
      {ctx.company, lost} => nil,
      {ctx.other, foreign} => 900
    }

    name =
      run([
        sample(~U[2026-12-13 10:00:00Z],
          ram: nil,
          disk: nil,
          app_ram: nil,
          agents: agents,
          active: %{{ctx.company, :claude_code} => 2, {ctx.other, :codex} => 1},
          runtimes: %{{ctx.company, ctx.agent} => :codex, {ctx.other, foreign} => :process}
        ),
        sample(~U[2026-12-13 10:01:00Z], agents: %{{ctx.company, ctx.agent} => 400}, active: nil)
      ])

    view = Sampler.read(ctx.company, :minute, name)
    assert [first, last] = view.history
    assert view.current == last
    assert %{ram: nil, disk: nil, app_ram: nil} = first
    assert first.agents == %{ctx.agent => 300, lost => nil}
    assert first.active == %{claude_code: 2}
    assert first.runtimes == %{ctx.agent => :codex}
    assert last.agents == %{ctx.agent => 400}
    assert last.active == nil
    # A probe without runtime metadata claims no local run.
    assert last.runtimes == %{}
    assert last.ram == @usage

    other = Sampler.read(ctx.other, :minute, name)
    assert hd(other.history).agents == %{foreign => 900}
    assert hd(other.history).active == %{codex: 1}
    assert hd(other.history).runtimes == %{foreign => :process}

    stranger = Sampler.read(Ecto.UUID.generate(), :minute, name)
    assert hd(stranger.history).agents == %{}
    assert hd(stranger.history).active == %{}
    assert hd(stranger.history).runtimes == %{}
  end

  test "prunes to 60 minute buckets and 24 hour buckets", ctx do
    minutes = for m <- 0..60, do: sample(DateTime.add(~U[2026-12-13 10:00:00Z], m * 60))

    name =
      run(
        [
          sample(~U[2026-12-12 09:30:00Z]),
          sample(~U[2026-12-12 11:59:59Z]),
          sample(~U[2026-12-12 12:00:00Z])
        ] ++ minutes
      )

    history = Sampler.read(ctx.company, :minute, name).history
    assert length(history) == 60
    assert hd(history).at == ~U[2026-12-13 10:01:00Z]
    assert List.last(history).at == ~U[2026-12-13 11:00:00Z]
    assert Enum.all?(history, & &1.ram)

    hours = Sampler.read(ctx.company, :hour, name).history
    assert length(hours) == 24
    assert hd(hours).at == ~U[2026-12-12 12:00:00Z]
    assert Enum.at(hours, 1) |> Map.take([:at, :ram]) == %{at: ~U[2026-12-12 13:00:00Z], ram: nil}
    assert Enum.at(hours, 22).at == ~U[2026-12-13 10:59:00Z]
    assert List.last(hours).at == ~U[2026-12-13 11:00:00Z]
  end

  test "a clock moved back drops readings newer than the latest sample", ctx do
    name = run([sample(~U[2026-12-13 10:30:00Z]), sample(~U[2026-12-13 10:10:00Z])])

    view = Sampler.read(ctx.company, :minute, name)
    assert Enum.map(view.history, & &1.at) == [~U[2026-12-13 10:10:00Z]]
    assert view.current.at == ~U[2026-12-13 10:10:00Z]
  end

  test "reads are empty without a sampler, without a sample or with bad arguments", ctx do
    assert Sampler.read(ctx.company, :minute, :monitor_sampler_absent) == @empty

    name = run([fn -> raise "probe failed" end])
    assert Sampler.read(ctx.company, :minute, name) == @empty

    name = run([sample(~U[2026-12-13 10:00:00Z])])
    assert Sampler.read(nil, :minute, name) == @empty
    assert Sampler.read(ctx.company, :day, name) == @empty
  end

  test "survives crashes, invalid readings and timeouts without blocking reads", ctx do
    test = self()
    good = sample(~U[2026-12-13 10:00:00Z])

    hang = fn ->
      send(test, :probing)
      Process.sleep(:infinity)
    end

    steps = [
      good,
      fn -> raise "probe failed" end,
      fn -> exit(:gone) end,
      :unavailable,
      hang,
      %{at: ~U[2026-12-13 10:01:00Z]},
      sample(~U[2026-12-13 10:02:00Z])
    ]

    name = start(steps, timeout: 200)
    pid = Process.whereis(name)

    for _ <- 1..3, do: tick(name)
    assert Sampler.read(ctx.company, :minute, name).current.at == good.at

    send(name, :tick)
    assert_receive :probing
    assert Sampler.read(ctx.company, :minute, name).current.at == good.at

    tick(name)
    tick(name)
    assert Process.whereis(name) == pid

    view = Sampler.read(ctx.company, :minute, name)

    assert Enum.map(view.history, & &1.at) == [
             ~U[2026-12-13 10:00:00Z],
             ~U[2026-12-13 10:01:00Z],
             ~U[2026-12-13 10:02:00Z]
           ]

    assert %{ram: nil, disk: nil, app_ram: nil, agents: %{}, active: nil} =
             Enum.at(view.history, 1)
  end

  test "a raising probe is one unavailable warning, never its error or stacktrace", ctx do
    boom = fn -> raise "monitor probe exploded" end

    log =
      capture_log(fn ->
        name = start([boom, boom, sample(~U[2026-12-13 10:00:00Z])])
        pid = Process.whereis(name)
        tick(name)
        assert Sampler.read(ctx.company, :minute, name) == @empty

        tick(name)
        assert Process.whereis(name) == pid
        assert Sampler.read(ctx.company, :minute, name).current.at == ~U[2026-12-13 10:00:00Z]
      end)

    refute log =~ "monitor probe exploded"
    refute log =~ "RuntimeError"
    assert length(String.split(log, "monitor sample unavailable")) == 2
  end

  test "start_link registers the default name used by read/2", ctx do
    {:ok, queue} = Agent.start_link(fn -> [sample(~U[2026-12-13 10:00:00Z])] end)
    pid = start_supervised!({Sampler, probe: probe(queue), every: 60_000})

    assert Process.whereis(Sampler) == pid
    :sys.get_state(Sampler)
    assert %{current: %{at: ~U[2026-12-13 10:00:00Z]}} = Sampler.read(ctx.company, :minute)
  end

  test "the application does not start the sampler in test" do
    refute Enum.any?(
             Supervisor.which_children(Cympho.Supervisor),
             &match?({Sampler, _, _, _}, &1)
           )
  end

  defp sample(at, fields \\ []) do
    Enum.into(fields, %{at: at, ram: @usage, disk: @usage, app_ram: 1, agents: %{}, active: %{}})
  end

  # Starts a sampler that consumes every step: the first on boot, the rest on ticks.
  defp run(steps) do
    name = start(steps)
    for _ <- tl(steps), do: tick(name)
    name
  end

  defp start(steps, opts \\ []) do
    {:ok, queue} = Agent.start_link(fn -> steps end)
    name = :"monitor_sampler_#{System.unique_integer([:positive])}"
    opts = Keyword.merge([name: name, probe: probe(queue), every: 60_000], opts)
    start_supervised!(Supervisor.child_spec({Sampler, opts}, id: name))
    :sys.get_state(name)
    name
  end

  defp probe(queue) do
    fn ->
      case Agent.get_and_update(queue, fn [step | rest] -> {step, rest} end) do
        step when is_function(step, 0) -> step.()
        step -> step
      end
    end
  end

  # Synchronous tick: :sys.get_state returns once the sampler has handled it.
  defp tick(name) do
    send(name, :tick)
    :sys.get_state(name)
  end
end
