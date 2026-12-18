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
             load: nil,
             app_ram: nil,
             agents: %{},
             active: nil,
             runtimes: %{},
             starting: %{},
             ledger?: false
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
    pid = start_supervised!({Sampler, probe: probe(queue), every: 0, live_every: 60_000})

    assert Process.whereis(Sampler) == pid
    :sys.get_state(Sampler)
    assert %{current: %{at: ~U[2026-12-13 10:00:00Z]}} = Sampler.read(ctx.company, :minute)
  end

  test "live ticks cap at 60, stay chronological and scope to the company", ctx do
    base = ~U[2026-12-13 10:00:00Z]

    live_steps =
      for i <- 0..64,
          do:
            agents_sample(DateTime.add(base, i * 2, :second),
              agents: %{{ctx.company, ctx.agent} => i, {ctx.other, ctx.agent} => 900 + i},
              active: %{{ctx.company, :claude_code} => 1, {ctx.other, :codex} => 1},
              runtimes: %{{ctx.company, ctx.agent} => :codex, {ctx.other, ctx.agent} => :process},
              starting: %{{ctx.company, ctx.agent} => 2, {ctx.other, ctx.agent} => 3}
            )

    {:ok, count} = Agent.start_link(fn -> 0 end)

    live_probe = fn ->
      n = Agent.get_and_update(count, &{&1, &1 + 1})
      Enum.at(live_steps, n)
    end

    name =
      start([],
        probe: fn -> sample(base, agents: %{{ctx.company, ctx.agent} => 1}) end,
        live_probe: live_probe,
        every: 60_000,
        live_every: 60_000
      )

    # Wall-clock ticks are 60 s apart here: every live reading is manual.
    tick(name)
    assert length(Sampler.live(ctx.company, name).points) == 2
    for _ <- 1..64, do: tick(name)

    view = Sampler.live(ctx.company, name)
    assert view.at == DateTime.add(base, 128, :second)
    assert length(view.points) == 60
    assert Enum.map(view.points, & &1.agents[ctx.agent]) == Enum.to_list(5..64)

    assert Enum.all?(view.points, &(&1.ram == nil and &1.disk == nil and &1.load == nil))
    assert hd(view.points).starting == %{ctx.agent => 2}
    assert hd(view.points).runtimes == %{ctx.agent => :codex}
    assert hd(view.points).active == %{claude_code: 1}

    other = Sampler.live(ctx.other, name)
    assert other.at == view.at
    assert Enum.map(other.points, & &1.agents[ctx.agent]) == Enum.to_list(905..964)

    assert Sampler.live(Ecto.UUID.generate(), name).points
           |> Enum.all?(&(&1.agents == %{} and &1.starting == %{}))
  end

  test "live readings drop ones ahead of the clock and ones older than 2 minutes behind the newest",
       ctx do
    base = ~U[2026-12-13 10:00:00Z]

    steps = [
      agents_sample(DateTime.add(base, 4, :second), agents: %{{ctx.company, ctx.agent} => 1}),
      agents_sample(DateTime.add(base, 2, :second), agents: %{{ctx.company, ctx.agent} => 2}),
      agents_sample(DateTime.add(base, 126, :second), agents: %{{ctx.company, ctx.agent} => 3}),
      agents_sample(DateTime.add(base, 128, :second), agents: %{{ctx.company, ctx.agent} => 4})
    ]

    {:ok, count} = Agent.start_link(fn -> 0 end)

    live_probe = fn ->
      n = Agent.get_and_update(count, &{&1, &1 + 1})
      Enum.at(steps, n)
    end

    name =
      start([],
        probe: fn -> sample(base, agents: %{{ctx.company, ctx.agent} => 100}) end,
        live_probe: live_probe,
        every: 60_000,
        live_every: 60_000
      )

    values = fn -> Enum.map(Sampler.live(ctx.company, name).points, & &1.agents[ctx.agent]) end

    tick(name)
    assert values.() == [100, 1]

    # The +2s reading is behind the +4s one: the +4s reading goes.
    tick(name)
    assert values.() == [100, 2]

    # 126s on: everything 2 minutes behind the newest reading goes.
    tick(name)
    assert values.() == [3]

    tick(name)
    assert values.() == [3, 4]
    assert Sampler.live(ctx.company, name).at == DateTime.add(base, 128, :second)
  end

  test "each live store broadcasts only the newest timestamp, and an absent sampler reads empty",
       ctx do
    assert Sampler.live(ctx.company, :monitor_sampler_absent) == %{at: nil, points: []}
    assert Sampler.live(nil) == %{at: nil, points: []}

    probe_fn = fn ->
      sample(~U[2026-12-13 10:00:00Z], agents: %{{ctx.company, ctx.agent} => 1})
    end

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    counting_live = fn ->
      n = Agent.get_and_update(calls, &{&1, &1 + 1})

      if n == 0,
        do: agents_sample(~U[2026-12-13 10:00:04Z], agents: %{{ctx.company, ctx.agent} => 2}),
        else: :unavailable
    end

    name =
      start([], probe: probe_fn, live_probe: counting_live, every: 60_000, live_every: 60_000)

    :ok = Sampler.subscribe()

    tick(name)
    assert_receive {:monitor_live, ~U[2026-12-13 10:00:04Z]}

    # A failed store broadcasts nothing.
    tick(name)
    refute_receive {:monitor_live, _at}, 100
    assert Sampler.live(ctx.company, name).at == ~U[2026-12-13 10:00:04Z]
  end

  test "the full sample still follows every: while live ticks run in between", ctx do
    {:ok, counts} = Agent.start_link(fn -> %{full: 0, live: 0} end)

    bump = fn key ->
      Agent.update(counts, &Map.update!(&1, key, fn n -> n + 1 end))
    end

    probe_fn = fn ->
      bump.(:full)
      sample(~U[2026-12-13 10:00:00Z], agents: %{}, app_ram: 7)
    end

    live_probe = fn ->
      bump.(:live)

      %{
        at: DateTime.utc_now() |> DateTime.truncate(:second),
        agents: %{{ctx.company, ctx.agent} => 5},
        active: %{},
        runtimes: %{},
        starting: %{}
      }
    end

    name =
      start([],
        probe: probe_fn,
        live_probe: live_probe,
        every: 120,
        live_every: 30,
        timeout: 5_000
      )

    wait_until(
      fn ->
        counts_now = Agent.get(counts, & &1)
        assert counts_now.full >= 2 and counts_now.live >= 2
      end,
      5_000,
      10
    )

    counts_now = Agent.get(counts, & &1)
    ratio = counts_now.live / counts_now.full
    assert ratio >= 1.5 and ratio <= 6.0

    history = Sampler.read(ctx.company, :minute, name).history
    assert history != []
    assert Enum.all?(history, &(&1.app_ram == 7))
    assert Enum.all?(history, &(Map.get(&1, :load) == nil))

    stop_supervised!(name)
  end

  test "a slow probe causes no burst of ticks" do
    {:ok, counter} = Agent.start_link(fn -> [] end)

    probe_fn = fn ->
      Agent.update(counter, &[System.monotonic_time(:millisecond) | &1])
      Process.sleep(90)
      sample(~U[2026-12-13 10:00:00Z])
    end

    live_probe = fn ->
      Agent.update(counter, &[System.monotonic_time(:millisecond) | &1])
      Process.sleep(90)
      agents_sample(~U[2026-12-13 10:00:02Z])
    end

    name =
      start([],
        probe: probe_fn,
        live_probe: live_probe,
        every: 60_000,
        live_every: 30,
        timeout: 5_000
      )

    Process.sleep(450)
    stop_supervised!(name)

    starts = counter |> Agent.get(& &1) |> Enum.reverse()
    assert length(starts) >= 3

    gaps =
      starts
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [a, b] -> b - a end)

    # Each tick starts ~90 ms of probe plus the 30 ms scheduling delay after
    # the previous one finished: never back-to-back.
    assert Enum.all?(gaps, &(&1 >= 100))
    assert Enum.all?(gaps, &(&1 <= 250))
  end

  test "a stray message is ignored and does not stack a second timer", ctx do
    name =
      start([],
        probe: fn ->
          sample(~U[2026-12-13 10:00:00Z], agents: %{{ctx.company, ctx.agent} => 1})
        end,
        live_probe: fn ->
          agents_sample(~U[2026-12-13 10:00:02Z], agents: %{{ctx.company, ctx.agent} => 2})
        end,
        every: 60_000,
        live_every: 100
      )

    pid = Process.whereis(name)
    assert Process.alive?(pid)

    send(name, :stray)
    # :sys.get_state returns only once the stray message was handled.
    state = :sys.get_state(name)
    assert Process.alive?(pid)
    assert state.recent != []

    # Exactly one tick arrives soon after: a second stacked timer would
    # deliver another :tick within the same window and grow the window by
    # two in one interval. The live probe is inert here, so count samples
    # through the broadcast instead: one store, one broadcast per tick.
    :ok = Sampler.subscribe()
    Process.sleep(250)

    ticks =
      Stream.repeatedly(fn ->
        receive do
          {:monitor_live, _at} -> :tick
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 == :tick))
      |> length()

    # 100 ms interval over ~250 ms: a single timer delivers 1-3 ticks; a
    # stacked second timer would at least double the count and, crucially,
    # the pre-existing timer from boot would already have fired.
    assert ticks in 1..3
    assert Process.alive?(pid)
  end

  test "live window survives a month boundary", ctx do
    steps = [
      agents_sample(~U[2026-11-30 23:59:58Z], agents: %{{ctx.company, ctx.agent} => 1}),
      agents_sample(~U[2026-12-01 00:00:00Z], agents: %{{ctx.company, ctx.agent} => 2})
    ]

    {:ok, count} = Agent.start_link(fn -> 0 end)

    live_probe = fn ->
      n = Agent.get_and_update(count, &{&1, &1 + 1})
      Enum.at(steps, n)
    end

    name =
      start([],
        probe: fn ->
          sample(~U[2026-11-30 23:59:56Z], agents: %{{ctx.company, ctx.agent} => 0})
        end,
        live_probe: live_probe,
        every: 60_000,
        live_every: 60_000
      )

    tick(name)
    tick(name)

    values = Enum.map(Sampler.live(ctx.company, name).points, & &1.agents[ctx.agent])
    assert values == [0, 1, 2]
    assert Sampler.live(ctx.company, name).at == ~U[2026-12-01 00:00:00Z]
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

  defp agents_sample(at, fields \\ []) do
    Enum.into(fields, %{at: at, agents: %{}, active: %{}, runtimes: %{}, starting: %{}})
  end

  defp wait_until(fun, timeout, interval) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_loop(fun, deadline, interval)
  end

  defp wait_loop(fun, deadline, interval) do
    try do
      fun.()
      :ok
    rescue
      ExUnit.AssertionError ->
        if System.monotonic_time(:millisecond) >= deadline do
          fun.()
        else
          Process.sleep(interval)
          wait_loop(fun, deadline, interval)
        end
    end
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
    probe_fn = probe(queue)

    # every: 0 keeps manual ticks full samples, as they were when the timer
    # fired the full probe; the stub live_probe keeps any live tick inert.
    defaults = [
      name: name,
      probe: probe_fn,
      live_probe: fn -> %{at: ~U[2026-12-13 00:00:00Z]} end,
      every: 0,
      live_every: 60_000
    ]

    opts = Keyword.merge(defaults, opts)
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
