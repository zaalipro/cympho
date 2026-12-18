defmodule Cympho.Monitor.ProbeTest.TrapAdapter do
  @moduledoc false
  def type, do: raise("type/0 must not run on the spawn path")
end

defmodule Cympho.Monitor.ProbeTest do
  use ExUnit.Case, async: false

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Adapter, HttpAdapter, ProcessAdapter}
  alias Cympho.Monitor.Probe
  alias Cympho.RuntimeAdmission
  alias Cympho.RuntimeAdmission.MemoryProbe

  setup do
    admission =
      start_supervised!({
        RuntimeAdmission,
        name: nil,
        max_total_runs: 20,
        max_local_runs: 20,
        memory_check?: false,
        recover_fun: fn -> [] end
      })

    %{admission: admission, company_id: Ecto.UUID.generate()}
  end

  describe "registered adapter workers" do
    test "attributes a launched Port worker's live RSS and drops it after exit", ctx do
      agent_id = Ecto.UUID.generate()

      worker =
        start_worker(ctx, agent_id, ProcessAdapter,
          runtime_context: true,
          ports: 1,
          started?: true
        )

      sample = Probe.sample()
      bytes = sample.agents[{ctx.company_id, agent_id}]
      assert is_integer(bytes)
      assert bytes > 0
      assert is_integer(Probe.sample().agents[{ctx.company_id, agent_id}])
      assert sample.active[{ctx.company_id, :process}] == 1
      assert sample.starting == %{}
      # The harness that runs here, which a runtime fallback can change.
      assert sample.runtimes[{ctx.company_id, agent_id}] == :process

      stop_worker(worker)

      sample = Probe.sample()
      refute Map.has_key?(sample.agents, {ctx.company_id, agent_id})
      refute Map.has_key?(sample.active, {ctx.company_id, :process})
      refute Map.has_key?(sample.runtimes, {ctx.company_id, agent_id})
      refute Map.has_key?(sample.starting, {ctx.company_id, agent_id})
    end

    test "a starting worker never blanks a running one; ambiguous and starting-only stay nil",
         ctx do
      [pending, ambiguous, mixed] = for _ <- 1..3, do: Ecto.UUID.generate()

      workers = [
        start_worker(ctx, pending, ProcessAdapter, ports: 1, started?: false),
        start_worker(ctx, ambiguous, ProcessAdapter, ports: 2, started?: true),
        start_worker(ctx, mixed, ProcessAdapter, ports: 1, started?: true),
        start_worker(ctx, mixed, ProcessAdapter, ports: 1, started?: false)
      ]

      sample = Probe.sample()

      # Starting only: not measured yet, counted per agent, never zero.
      assert Map.fetch(sample.agents, {ctx.company_id, pending}) == {:ok, nil}
      assert sample.starting == %{{ctx.company_id, pending} => 1, {ctx.company_id, mixed} => 1}
      # Ambiguous: still nil, and not starting.
      assert Map.fetch(sample.agents, {ctx.company_id, ambiguous}) == {:ok, nil}
      refute Map.has_key?(sample.starting, {ctx.company_id, ambiguous})
      # Running next to starting: the running worker carries the agent.
      mixed_bytes = sample.agents[{ctx.company_id, mixed}]
      assert is_integer(mixed_bytes) and mixed_bytes > 0

      for agent_id <- [pending, ambiguous, mixed] do
        # Known to run locally even when unmeasured.
        assert sample.runtimes[{ctx.company_id, agent_id}] == :process
      end

      assert sample.active[{ctx.company_id, :process}] == 4

      Enum.each(workers, &stop_worker/1)
    end

    test "a worker whose port already closed is skipped, never blanking its agent", ctx do
      [ended_only, mixed] = for _ <- 1..2, do: Ecto.UUID.generate()

      workers = [
        start_worker(ctx, ended_only, ProcessAdapter,
          ports: 1,
          started?: true,
          close_ports?: true
        ),
        start_worker(ctx, mixed, ProcessAdapter, ports: 1, started?: true),
        start_worker(ctx, mixed, ProcessAdapter,
          ports: 1,
          started?: true,
          close_ports?: true
        )
      ]

      sample = Probe.sample()

      refute Map.has_key?(sample.agents, {ctx.company_id, ended_only})
      refute Map.has_key?(sample.runtimes, {ctx.company_id, ended_only})
      refute Map.has_key?(sample.starting, {ctx.company_id, ended_only})

      mixed_bytes = sample.agents[{ctx.company_id, mixed}]
      assert is_integer(mixed_bytes) and mixed_bytes > 0
      assert sample.active[{ctx.company_id, :process}] == 3

      Enum.each(workers, &stop_worker/1)
    end

    test "gateway workers count as active but never as local memory", ctx do
      agent_id = Ecto.UUID.generate()
      worker = start_worker(ctx, agent_id, HttpAdapter, ports: 1, started?: false)

      sample = Probe.sample()
      refute Map.has_key?(sample.agents, {ctx.company_id, agent_id})
      refute Map.has_key?(sample.runtimes, {ctx.company_id, agent_id})
      assert sample.active[{ctx.company_id, :http}] == 1

      stop_worker(worker)
    end

    test "only owner-tagged workers carry an attribution tag", ctx do
      parent = self()

      untagged =
        AdapterSessions.spawn_registered(make_ref(), [], fn ->
          send(parent, {:ready, self()})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:ready, ^untagged}, 1_000
      assert AdapterSessions.monitor_tag(untagged) == nil
      stop_worker(untagged)

      agent_id = Ecto.UUID.generate()
      tagged = start_worker(ctx, agent_id, ProcessAdapter, ports: 0, started?: false)
      assert AdapterSessions.monitor_tag(tagged) == {ctx.company_id, agent_id, :process}
      stop_worker(tagged)
      assert AdapterSessions.monitor_tag(tagged) == nil
    end

    test "tagging maps known modules passively and never calls an adapter callback", ctx do
      parent = self()
      agent_id = Ecto.UUID.generate()
      trap = Cympho.Monitor.ProbeTest.TrapAdapter

      worker =
        AdapterSessions.spawn_registered(
          make_ref(),
          [runtime_owner: {ctx.company_id, agent_id, trap}],
          fn ->
            send(parent, {:ready, self()})
            receive do: (:stop -> :ok)
          end
        )

      assert_receive {:ready, ^worker}, 1_000
      assert AdapterSessions.monitor_tag(worker) == {ctx.company_id, agent_id, trap}
      stop_worker(worker)
    end

    test "a process tree over the cap reads unknown, never a partial total", ctx do
      if match?({:unix, :linux}, :os.type()) do
        agent_id = Ecto.UUID.generate()

        worker =
          start_worker(ctx, agent_id, ProcessAdapter,
            ports: 1,
            started?: true,
            tree?: true
          )

        assert_receive {:tree_pid, ^worker, root_pid}, 5_000

        # The fan-out shell forks 4,200 sleeps; give it a moment to fork
        # them all before walking (the earlier diagnostic needed ~4 s).
        Process.sleep(5_000)

        # A correct walk over a tree larger than the cap returns nil
        # (unknown); the broken map_size/1 guard walked on and trusted
        # whatever partial total it reached.
        assert Probe.tree_rss(root_pid) == nil

        stop_worker(worker)
      end
    end

    test "a launched CLI's child processes count toward its agent", ctx do
      agent_id = Ecto.UUID.generate()
      worker = start_worker(ctx, agent_id, ProcessAdapter, ports: 1, started?: true, child?: true)
      assert_receive {:os_pid, ^worker, os_pid}, 1_000

      bytes = Probe.sample().agents[{ctx.company_id, agent_id}]
      {:ok, rows} = Probe.parse_ps(elem(System.cmd("ps", ["-A", "-o", "pid=,ppid=,rss="]), 0))
      children = for {pid, ^os_pid, _rss} <- rows, do: pid
      [own_kib] = for {^os_pid, _ppid, rss} <- rows, do: rss

      assert children != []
      assert is_integer(bytes) and bytes > own_kib * 1024

      stop_worker(worker)
    end

    test "an unavailable session ledger yields no agents and unknown activity" do
      assert Probe.measure({:error, :not_started}) == {%{}, nil, %{}, %{}, false}
    end

    test "on Linux the /proc total matches ps for the same real tree", ctx do
      if match?({:unix, :linux}, :os.type()) do
        agent_id = Ecto.UUID.generate()

        worker =
          start_worker(ctx, agent_id, ProcessAdapter, ports: 1, started?: true, child?: true)

        assert_receive {:os_pid, ^worker, os_pid}, 1_000

        proc_bytes = Probe.sample().agents[{ctx.company_id, agent_id}]
        assert is_integer(proc_bytes) and proc_bytes > 0
        assert Probe.tree_rss(os_pid) == proc_bytes

        ps_out = elem(System.cmd("ps", ["-A", "-o", "pid=,ppid=,rss="]), 0)
        {:ok, rows} = Probe.parse_ps(ps_out)
        ps_bytes = Probe.attribute([{worker, os_pid}], {:ok, rows})[worker]
        assert is_integer(ps_bytes)
        # Both sum VmRSS over the same descendants (linked children included);
        # allow a few hundred KiB of drift between the two reads.
        assert abs(proc_bytes - ps_bytes) <= 512 * 1024
        # The walk must actually descend: the tree total exceeds the root's
        # own VmRSS (a root-only walk would equal it).
        {:ok, own_kib} = Probe.parse_vm_rss(File.read!("/proc/#{os_pid}/status"))
        assert proc_bytes > own_kib * 1024

        stop_worker(worker)
      end
    end
  end

  describe "process snapshot attribution" do
    test "sums descendants once, nearest root wins, unknown roots stay nil" do
      rows = [
        {1, 0, 100},
        {10, 1, 1_000},
        {11, 10, 200},
        {12, 11, 50},
        {30, 10, 70},
        {31, 30, 5},
        {20, 1, 300},
        {21, 20, 40},
        {40, 1, 9},
        {41, 40, 9}
      ]

      roots = [a: 10, b: 30, c: 20, expired: 99, dup1: 40, dup2: 40, closed: nil]

      assert Probe.attribute(roots, {:ok, rows}) == %{
               a: 1_250 * 1024,
               b: 75 * 1024,
               c: 340 * 1024,
               expired: nil,
               dup1: nil,
               dup2: nil,
               closed: nil
             }
    end

    test "a missing snapshot leaves every root unknown" do
      assert Probe.attribute([a: 10, b: 20], :error) == %{a: nil, b: nil}
    end

    test "parses numeric pid, ppid and rss rows only" do
      assert Probe.parse_ps("    1     0  15872\n  350     1  23552\n") ==
               {:ok, [{1, 0, 15_872}, {350, 1, 23_552}]}

      assert Probe.parse_ps("1 0\n") == :error
      assert Probe.parse_ps("1 0 x\n") == :error
      assert Probe.parse_ps("1 0 -5\n") == :error
      assert Probe.parse_ps("1 0 5\n1 0 6\n") == :error
      assert Probe.parse_ps("") == :error
    end
  end

  describe "volume and host readings" do
    test "parses POSIX df output in KiB" do
      linux =
        "Filesystem     1024-blocks      Used Available Capacity Mounted on\n" <>
          "/dev/sda1         41152736  12345678  26688024      32% /\n"

      assert Probe.parse_df(linux) == %{
               total: 41_152_736 * 1024,
               used: 12_345_678 * 1024,
               available: 26_688_024 * 1024
             }

      spaced =
        "Filesystem 1024-blocks Used Available Capacity Mounted on\n" <>
          "map auto home 2048 1024 512 67% /Volumes/a b\n"

      assert Probe.parse_df(spaced) == %{
               total: 2048 * 1024,
               used: 1024 * 1024,
               available: 512 * 1024
             }

      assert Probe.parse_df(
               "Filesystem 1024-blocks Used Available Capacity Mounted on\nfs 0 0 0 100% /\n"
             ) ==
               nil

      assert Probe.parse_df("df: cannot read\n") == nil
    end

    test "a helper still running after its wait is skipped, not stacked, until it exits" do
      assert Probe.command("sleep", ["0.4"], 50) == :error

      {elapsed_us, busy} = :timer.tc(fn -> Probe.command("sleep", ["0"], 1_000) end)
      assert busy == :error and elapsed_us < 300_000

      Process.sleep(600)
      assert Probe.command("sleep", ["0"], 1_000) == {:ok, ""}
    end

    test "host memory ignores cgroup limits and reports missing as unavailable" do
      files = %{
        "/proc/meminfo" => "MemTotal: 8000 kB\nMemAvailable: 6000 kB\n",
        "/proc/self/cgroup" => "0::/tenant.slice\n",
        "/sys/fs/cgroup/tenant.slice/memory.max" => "1024\n",
        "/sys/fs/cgroup/tenant.slice/memory.current" => "512\n"
      }

      assert MemoryProbe.host_sample(&Map.fetch(files, &1)) ==
               {:ok, %{available_bytes: 6000 * 1024, total_bytes: 8000 * 1024, source: :host}}

      assert MemoryProbe.host_sample(fn _ -> {:error, :enoent} end) == {:error, :unavailable}
    end

    test "sample has the contract shape with host, volume and BEAM bytes" do
      sample = Probe.sample()

      assert Enum.sort(Map.keys(sample)) ==
               [
                 :active,
                 :agents,
                 :app_ram,
                 :at,
                 :disk,
                 :ledger?,
                 :load,
                 :ram,
                 :runtimes,
                 :starting
               ]

      assert %DateTime{microsecond: {0, 0}} = sample.at
      assert_usage(sample.ram)
      assert sample.ram.used + sample.ram.available == sample.ram.total
      assert_usage(sample.disk)
      assert is_integer(sample.app_ram) and sample.app_ram > 0
      assert is_map(sample.agents) and is_map(sample.active)
      assert is_map(sample.starting)

      if match?({:unix, :linux}, :os.type()) do
        assert %{one: one, cores: cores} = sample.load
        assert is_float(one) and one >= 0
        assert is_integer(cores) and cores > 0
      else
        assert sample.load == nil
      end
    end

    test "agents_sample carries only agent readings, with no host reads" do
      sample = Probe.agents_sample()

      assert Enum.sort(Map.keys(sample)) == [
               :active,
               :agents,
               :at,
               :ledger?,
               :runtimes,
               :starting
             ]

      assert %DateTime{microsecond: {0, 0}} = sample.at
      assert is_map(sample.agents) and is_map(sample.starting)
    end

    test "parses the one-minute load and the core count, or nil off Linux" do
      assert Probe.parse_loadavg("1.85 2.24 1.77 1/6105 241427\n", 64) == %{one: 1.85, cores: 64}
      assert Probe.parse_loadavg("2 2.24 1.77 1/6105 241427\n", 4) == %{one: 2.0, cores: 4}
      assert Probe.parse_loadavg("garbage\n", 4) == nil
      assert Probe.parse_loadavg("", 4) == nil
      assert Probe.parse_loadavg("1.0 2.0\n", 0) == nil
      assert Probe.parse_loadavg(nil, 4) == nil
    end

    test "parses VmRSS from a process status, or nothing" do
      assert Probe.parse_vm_rss("Name:\tcat\nVmRSS:\t  2068 kB\nVmSize:\t 100 kB\n") ==
               {:ok, 2068}

      assert Probe.parse_vm_rss("Name:\tcat\nState:\tZ (zombie)\n") == :error
      assert Probe.parse_vm_rss("") == :error
      assert Probe.parse_vm_rss(nil) == :error
    end
  end

  defp assert_usage(%{used: used, total: total, available: available}) do
    assert is_integer(used) and used >= 0
    assert is_integer(total) and total > 0
    assert is_integer(available) and available >= 0
  end

  # Admission allows one claim per controller, so each worker gets its own
  # controller, which lives until its worker exits.
  defp start_worker(ctx, agent_id, adapter, opts) do
    parent = self()

    spawn(fn ->
      {:ok, token} = RuntimeAdmission.checkout(adapter, ctx.admission)
      claim = {token, ctx.admission, Adapter.execution_class(adapter)}
      worker = spawn_worker(ctx, agent_id, adapter, claim, parent, opts)
      ref = Process.monitor(worker)
      receive do: ({:DOWN, ^ref, :process, ^worker, _reason} -> :ok)
    end)

    assert_receive {:ready, worker}, 1_000
    worker
  end

  defp spawn_worker(ctx, agent_id, adapter, claim, parent, opts) do
    session_id = make_ref()

    owner =
      if opts[:runtime_context] do
        [
          runtime_context: %Cympho.RuntimeContext{
            company_id: ctx.company_id,
            issue_id: Ecto.UUID.generate(),
            agent_id: agent_id,
            adapter: adapter,
            adapter_config: %{},
            cwd: System.tmp_dir!()
          }
        ]
      else
        [runtime_owner: {ctx.company_id, agent_id, adapter}]
      end

    # `cat | cat` under sh gives the port real children; closing stdin ends them all.
    {executable, args} =
      if opts[:child?],
        do: {System.find_executable("sh"), [args: ["-c", "cat | cat"]]},
        else: {System.find_executable("cat"), []}

    AdapterSessions.spawn_registered(
      session_id,
      [runtime_admission_claim: claim] ++ owner,
      fn ->
        ports =
          for _ <- List.duplicate(nil, opts[:ports]),
              do: Port.open({:spawn_executable, executable}, [:binary | args])

        if opts[:child?] do
          {:os_pid, os_pid} = Port.info(hd(ports), :os_pid)
          send(parent, {:os_pid, self(), os_pid})
          # Let sh fork its pipeline before the sample is taken.
          Process.sleep(200)
        end

        if opts[:tree?] do
          # Measure a fan-out shell's own tree: 4,200 sleeps parented to it
          # (it waits, so they stay its children) take the walk past the
          # 4,096 cap. A sibling port under the worker would not be under
          # the launch root, so the fan-out pid is the measured root.
          fan =
            Port.open(
              {:spawn_executable, "/bin/sh"},
              [
                :binary,
                args: ["-c", "for i in $(seq 1 4200); do sleep 30 & done; wait; sleep 30"]
              ]
            )

          _ = fan
          {:os_pid, fan_pid} = Port.info(fan, :os_pid)
          send(parent, {:ready, self()})
          send(parent, {:tree_pid, self(), fan_pid})
        end

        if opts[:started?], do: :ok = AdapterSessions.local_process_started(session_id)

        # Close before announcing ready, so the test process can never
        # sample while the port is still open (race-dependent coverage).
        # A closed port still counts as a worker until it exits, which is
        # the ended state the probe must skip rather than blank on.
        if opts[:close_ports?] do
          Enum.each(ports, fn port ->
            try do
              Port.close(port)
            rescue
              ArgumentError -> :ok
            end
          end)
        end

        unless opts[:tree?], do: send(parent, {:ready, self()})

        receive do
          :stop ->
            Enum.each(ports, fn port ->
              try do
                Port.close(port)
              rescue
                ArgumentError -> :ok
              end
            end)
        end
      end
    )
  end

  defp stop_worker(worker) do
    ref = Process.monitor(worker)
    send(worker, :stop)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 1_000
  end
end
