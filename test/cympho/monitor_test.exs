defmodule Cympho.MonitorTest do
  use Cympho.DataCase, async: true

  alias Cympho.Agents.Agent
  alias Cympho.Companies.Company
  alias Cympho.Monitor

  @now ~U[2026-12-13 12:00:00Z]

  defp agent(id, opts \\ []) do
    %{
      id: id,
      name: Keyword.get(opts, :name, id),
      adapter: Keyword.get(opts, :adapter, :claude_code),
      created_by_agent_id: Keyword.get(opts, :by)
    }
  end

  defp sample(seconds_ago, agents, active \\ %{}, runtimes \\ %{}) do
    %{
      at: DateTime.add(@now, -seconds_ago, :second),
      ram: nil,
      disk: nil,
      app_ram: nil,
      agents: agents,
      active: active,
      runtimes: runtimes
    }
  end

  defp gap(seconds_ago) do
    %{
      at: DateTime.add(@now, -seconds_ago, :second),
      ram: nil,
      disk: nil,
      app_ram: nil,
      agents: %{},
      active: nil
    }
  end

  defp build(agents, current, history \\ []) do
    Monitor.build(agents, %{current: current, history: history}, true, @now)
  end

  defp row(data, id), do: Enum.find(data.agents, &(&1.id == id))

  describe "build/4 agent rollups" do
    test "a parent includes every descendant once and lists them flat" do
      agents = [
        agent("mira"),
        agent("iris", by: "mira"),
        agent("finn", by: "mira"),
        agent("kai", by: "iris")
      ]

      current = sample(5, %{"mira" => 1300, "iris" => 500, "finn" => 400, "kai" => 300})
      data = build(agents, current, [current])
      parent = row(data, "mira")

      assert parent.ram == 2500
      assert parent.depth == 0 and parent.parent_id == nil
      assert Enum.sort(parent.children) == ["finn", "iris", "kai"]
      assert row(data, "iris").ram == 800
      assert row(data, "iris").children == ["kai"]
      assert row(data, "kai").depth == 2
      assert row(data, "kai").parent_id == "iris"
      assert Enum.map(data.agents, & &1.id) == ["mira", "iris", "kai", "finn"]
    end

    test "peak is the highest summed sample, never a sum of peaks, and gaps stay nil" do
      agents = [agent("mira"), agent("iris", by: "mira")]
      first = sample(180, %{"mira" => 1000, "iris" => 200})
      second = sample(60, %{"mira" => 300, "iris" => 900})
      current = sample(5, %{"mira" => 100, "iris" => 100})
      data = build(agents, current, [first, gap(120), second, current])

      assert row(data, "mira").series == [1200, nil, 1200, 200]
      assert row(data, "mira").peak == 1200
      assert row(data, "iris").peak == 900
      assert row(data, "mira").ram == 200
    end

    test "creator cycles and self-creation stay finite with each agent once" do
      agents = [
        agent("a", by: "b"),
        agent("b", by: "a"),
        agent("c", by: "a"),
        agent("solo", by: "solo")
      ]

      data = build(agents, sample(5, %{"a" => 10, "b" => 20, "c" => 30, "solo" => 1}))
      ids = Enum.map(data.agents, & &1.id)

      assert Enum.sort(ids) == ["a", "b", "c", "solo"]
      assert row(data, "solo").parent_id == nil and row(data, "solo").children == []
      [root] = Enum.filter(data.agents, &(&1.id in ["a", "b"] and &1.parent_id == nil))
      assert root.ram == 60
      assert length(root.children) == 2
    end

    test "an agent created by a cycle member stays under the cycle even when it sorts first" do
      agents = [agent("x", by: "y"), agent("y", by: "x"), agent("a", by: "x")]
      data = build(agents, sample(5, %{"x" => 10, "y" => 20, "a" => 30}))

      assert [%{id: "x", ram: 60} = root] = Enum.filter(data.agents, &(&1.parent_id == nil))
      assert Enum.sort(root.children) == ["a", "y"]
      assert row(data, "a").parent_id == "x"
      assert Enum.sort(Enum.map(data.agents, & &1.id)) == ["a", "x", "y"]
    end

    test "a creator outside the company leaves the agent as a root" do
      data = build([agent("x", by: Ecto.UUID.generate())], sample(5, %{"x" => 7}))

      assert [%{id: "x", parent_id: nil, depth: 0, ram: 7}] = data.agents
    end

    test "remote agents are never counted, even under a measured parent" do
      agents = [agent("mira"), agent("sol", by: "mira", adapter: :openclaw)]
      current = sample(5, %{"mira" => 1300, "sol" => 999})
      data = build(agents, current, [current])

      assert row(data, "mira").ram == 1300
      sol = row(data, "sol")
      assert sol.remote? and sol.ram == nil and sol.peak == nil and sol.series == [nil]
      assert sol.runtime == nil
      refute row(data, "mira").remote?
    end

    test "a gateway agent's local fallback run is measured for the samples that ran here" do
      agents = [agent("mira"), agent("sol", by: "mira", adapter: :openclaw)]
      before = sample(180, %{"mira" => 1000, "sol" => 999})
      fallback = sample(60, %{"mira" => 1000, "sol" => 500}, %{}, %{"sol" => :codex})
      current = sample(5, %{"mira" => 1300, "sol" => 700}, %{codex: 1}, %{"sol" => :codex})
      data = build(agents, current, [before, gap(120), fallback, current])

      sol = row(data, "sol")
      # Configured as a gateway, running Codex here now.
      assert %{adapter: :openclaw, remote?: true, runtime: :codex} = sol
      assert sol.ram == 700 and sol.series == [nil, nil, 500, 700] and sol.peak == 700
      mira = row(data, "mira")
      assert mira.ram == 2000 and mira.series == [1000, nil, 1500, 2000]
      assert mira.runtime == nil and not mira.remote?
    end

    test "local samples stay after an agent moves to a gateway; a local run without a reading is unknown" do
      agents = [agent("ada", adapter: :openclaw), agent("kit", adapter: :openclaw)]
      past = sample(120, %{"ada" => 800}, %{}, %{"ada" => :claude_code})
      current = sample(5, %{}, %{}, %{"kit" => :codex})
      data = build(agents, current, [past, current])

      ada = row(data, "ada")
      assert ada.runtime == nil and ada.ram == nil
      assert ada.series == [800, nil] and ada.peak == 800

      kit = row(data, "kit")
      assert kit.runtime == :codex and kit.ram == nil and kit.peak == nil
    end

    test "a sampled fallback run reaches the read model scoped to its own company" do
      company = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      sol = Ecto.UUID.generate()
      name = :"monitor_read_model_#{System.unique_integer([:positive])}"

      probe = fn ->
        %{
          at: DateTime.utc_now() |> DateTime.truncate(:second),
          ram: nil,
          disk: nil,
          app_ram: nil,
          agents: %{{company, sol} => 2048, {other, sol} => 4096},
          active: %{{company, :codex} => 1, {other, :process} => 1},
          runtimes: %{{company, sol} => :codex, {other, sol} => :process}
        }
      end

      start_supervised!({Monitor.Sampler, name: name, probe: probe, every: 60_000})
      :sys.get_state(name)
      sampled = Monitor.Sampler.read(company, :minute, name)
      agents = [%{id: sol, name: "Sol", adapter: :openclaw, created_by_agent_id: nil}]

      assert [%{ram: 2048, runtime: :codex, remote?: true}] =
               Monitor.build(agents, sampled, true, DateTime.utc_now()).agents
    end

    test "missing samples are unknown, a measured zero is kept and unmeasured is not zero" do
      agents = [agent("idle"), agent("zero"), agent("lost"), agent("kid", by: "lost")]
      data = build(agents, sample(5, %{"zero" => 0, "lost" => 400, "kid" => nil}))

      assert row(data, "idle").ram == nil
      assert row(data, "zero").ram == 0
      assert row(data, "kid").ram == nil
      assert row(data, "lost").ram == nil

      empty = build(agents, nil)
      assert empty.stale?
      assert Enum.all?(empty.agents, &(&1.ram == nil and &1.peak == nil and &1.series == []))
    end

    test "roots are ordered by highest current value with unknown last" do
      agents = [agent("low"), agent("none"), agent("high")]
      data = build(agents, sample(5, %{"low" => 1, "high" => 9}))

      assert Enum.map(data.agents, & &1.id) == ["high", "low", "none"]
    end

    test "stale after 90 seconds and enabled flag passes through" do
      refute build([], sample(90, %{})).stale?
      assert build([], sample(91, %{})).stale?

      data = Monitor.build([], %{current: nil, history: []}, false, @now)
      refute data.enabled?
      assert data.current == nil and data.history == []
    end

    test "an agent without an adapter uses the default adapter" do
      assert [%{adapter: :claude_code, remote?: false}] =
               build([agent("a", adapter: nil)], nil).agents
    end
  end

  describe "storage_rows/2" do
    defp home(agent_id, issue_id, bytes, cache, sessions, count) do
      %{
        agent_id: agent_id,
        issue_id: issue_id,
        bytes: bytes,
        cache_bytes: cache,
        session_bytes: sessions,
        session_count: count,
        fingerprint: "fp-" <> issue_id,
        last_modified: ~U[2026-12-01 00:00:00Z]
      }
    end

    defp inventory(overrides) do
      Map.merge(
        %{
          at: @now,
          app_bytes: 5_000,
          workspace_bytes: 160,
          harness_bytes: 360,
          by_agent: %{},
          homes: [],
          eligible: [],
          harness_status: :ok,
          log: []
        },
        overrides
      )
    end

    defp tree_data do
      agents = [
        agent("mira", name: "Mira"),
        agent("iris", name: "Iris", by: "mira"),
        agent("rowan", name: "Rowan", adapter: :codex),
        agent("sol", name: "Sol", adapter: :openclaw)
      ]

      build(agents, sample(5, %{}, %{claude_code: 2}))
    end

    test "agent file bytes roll up descendants once, absent agents are a measured zero" do
      inv =
        inventory(%{
          by_agent: %{
            "mira" => %{workspace_bytes: 100, harness_bytes: 300},
            "iris" => %{workspace_bytes: 50, harness_bytes: 60}
          }
        })

      rows = Monitor.storage_rows(tree_data(), inv).agents
      mira = Enum.find(rows, &(&1.id == "mira"))

      assert mira.workspace_bytes == 150 and mira.harness_bytes == 360
      assert mira.ram == nil and mira.children == ["iris"]
      assert %{workspace_bytes: 0, harness_bytes: 0} = Enum.find(rows, &(&1.id == "rowan"))
    end

    test "unknown inventory totals stay nil per agent" do
      inv = inventory(%{workspace_bytes: nil, harness_bytes: nil, harness_status: :unavailable})

      assert Enum.all?(
               Monitor.storage_rows(tree_data(), inv).agents,
               &(&1.workspace_bytes == nil and &1.harness_bytes == nil)
             )
    end

    test "harness rows separate managed, temporary and remote stores with eligibility" do
      old = home("mira", "i1", 500, 200, 250, 2)
      active = home("iris", "i2", 300, 100, 150, 1)
      empty = home("iris", "i3", 0, 0, 0, 0)
      inv = inventory(%{homes: [old, active, empty], eligible: [old, empty]})

      harnesses = Monitor.storage_rows(tree_data(), inv).harnesses
      by = Map.new(harnesses, &{&1.adapter, &1})

      assert Enum.map(harnesses, & &1.adapter) == [
               :claude_code,
               :codex,
               :cursor,
               :process,
               :openclaw
             ]

      claude = by.claude_code
      assert claude.status == :managed and claude.label == "Claude Code"

      assert {claude.bytes, claude.cache_bytes, claude.session_bytes, claude.session_count} ==
               {800, 300, 400, 3}

      assert claude.active == 2
      assert claude.eligible_cache_bytes == 200
      assert claude.eligible_session_count == 2
      assert claude.eligible_session_bytes == 250

      assert [
               %{issue_id: "i1", agent_name: "Mira", eligible?: true},
               %{issue_id: "i2", agent_name: "Iris", eligible?: false},
               %{issue_id: "i3", bytes: 0, eligible?: true}
             ] = claude.sessions

      for adapter <- [:codex, :cursor, :process] do
        assert %{status: :temporary, bytes: nil, session_count: nil, sessions: []} = by[adapter]
        assert by[adapter].eligible_cache_bytes == 0
        assert by[adapter].active == 0
      end

      assert %{status: :remote, bytes: nil, label: "OpenClaw"} = by.openclaw
    end

    test "a harness running only through a fallback is listed with its active runs" do
      data = build([agent("sol", adapter: :openclaw)], sample(5, %{}, %{openai_chat: 1}))
      by = Map.new(Monitor.storage_rows(data, inventory(%{})).harnesses, &{&1.adapter, &1})

      assert %{status: :remote, active: 1, label: "OpenAI Chat"} = by.openai_chat
      assert by.openclaw.active == 0
    end

    test "an unavailable harness scan offers nothing to clean" do
      inv = inventory(%{harness_status: :unavailable, harness_bytes: nil})
      data = build([agent("mira")], nil)

      claude = Enum.find(Monitor.storage_rows(data, inv).harnesses, &(&1.adapter == :claude_code))

      assert %{status: :unavailable, bytes: nil, active: nil, sessions: []} = claude
      assert claude.eligible_cache_bytes == 0 and claude.eligible_session_count == 0
    end
  end

  describe "live/5" do
    defp live_roster(agents),
      do: Monitor.build(agents, %{current: nil, history: []}, true, @now).roster

    defp live_point(seconds_ago, agents, opts \\ []) do
      %{
        at: DateTime.add(@now, -seconds_ago, :second),
        agents: agents,
        active: Keyword.get(opts, :active, %{}),
        runtimes: Keyword.get(opts, :runtimes, %{}),
        starting: Keyword.get(opts, :starting, %{})
      }
    end

    defp live_row(live, id), do: Enum.find(live.agents, &(&1.id == id))

    test "every status, own values exclude hires, hired_by caption and points" do
      agents = [
        agent("run-b", name: "Bravo"),
        agent("kid", name: "Kilo", by: "run-b"),
        agent("run-a", name: "Alpha", starting: true),
        agent("start-s", name: "Sierra", adapter: :codex),
        agent("noread", name: "November"),
        agent("idle", name: "India"),
        agent("custom", name: "Custom", adapter: :some_custom),
        agent("gw", name: "Golf", adapter: :openclaw),
        agent("gwrun", name: "Hotel", adapter: :openclaw),
        agent("mock1", name: "Mock", adapter: :mock),
        agent("fb", name: "Foxtrot", adapter: :openclaw),
        agent("nat", name: "Nat", adapter: :native)
      ]

      older =
        live_point(4, %{"run-b" => 100, "kid" => 50, "run-a" => 400},
          runtimes: %{"run-b" => :claude_code, "kid" => :claude_code}
        )

      newest =
        live_point(
          2,
          %{
            "run-b" => 500,
            "kid" => 300,
            "run-a" => 600,
            "noread" => nil,
            "fb" => 700
          },
          active: %{openclaw: 1, claude_code: 2},
          runtimes: %{"fb" => :codex},
          starting: %{"run-a" => 1, "start-s" => 2}
        )

      live =
        Monitor.live(
          live_roster(agents),
          %{at: newest.at, points: [older, newest]},
          @now,
          true,
          true
        )

      assert Enum.map(live.agents, & &1.id) == [
               "run-a",
               "run-b",
               "fb",
               "kid",
               "noread",
               "start-s",
               "custom",
               "idle",
               "gw",
               "gwrun",
               "mock1",
               "nat"
             ]

      assert live_row(live, "run-a").status == :running
      assert live_row(live, "run-a").starting == 1 and live_row(live, "run-a").ram == 600
      assert live_row(live, "run-b").status == :running and live_row(live, "run-b").ram == 500
      assert Enum.map(live_row(live, "run-b").points, & &1.value) == [100, 500]

      kid = live_row(live, "kid")
      assert kid.status == :running and kid.ram == 300 and kid.hired_by == "Bravo"
      assert Enum.map(kid.points, & &1.value) == [50, 300]

      assert live_row(live, "start-s").status == :starting
      assert live_row(live, "start-s").starting == 2 and live_row(live, "start-s").ram == nil

      assert live_row(live, "noread").status == :no_reading and
               live_row(live, "noread").ram == nil

      assert live_row(live, "idle").status == :no_process
      assert live_row(live, "custom").status == :no_process

      # The adapter-wide count (openclaw: 1) cannot be attributed to one
      # agent, so neither gateway row claims it and both read elsewhere.
      assert live_row(live, "gw").status == :elsewhere and live_row(live, "gw").active == nil

      assert live_row(live, "gwrun").status == :elsewhere and
               live_row(live, "gwrun").active == nil

      assert live_row(live, "mock1").status == :elsewhere

      fb = live_row(live, "fb")
      assert fb.status == :running and fb.runtime == :codex and fb.ram == 700
      assert Enum.map(fb.points, & &1.value) == [nil, 700] and fb.active == nil

      assert live_row(live, "nat").status == :native and live_row(live, "nat").ram == nil
      assert Enum.map(live_row(live, "nat").points, & &1.value) == [nil, nil]
    end

    test "a starting worker next to a running one does not blank it" do
      agents = [agent("a", name: "Alpha")]
      newest = live_point(1, %{"a" => 42}, starting: %{"a" => 1})

      live =
        Monitor.live(live_roster(agents), %{at: newest.at, points: [newest]}, @now, true, true)

      assert [%{status: :running, ram: 42, starting: 1}] = live.agents
      assert Enum.map(hd(live.agents).points, & &1.value) == [42]
    end

    test "runs off makes every row off; missing bubblewrap makes only local rows off" do
      agents = [
        agent("loc", name: "Local"),
        agent("fb", name: "Fallback", adapter: :openclaw),
        agent("gw", name: "Gateway", adapter: :openclaw),
        agent("nat", name: "Native", adapter: :native)
      ]

      newest =
        live_point(1, %{"loc" => 10, "fb" => 20}, runtimes: %{"fb" => :codex})

      roster = live_roster(agents)
      sample = %{at: newest.at, points: [newest]}

      off = Monitor.live(roster, sample, @now, false, true)
      assert Enum.all?(off.agents, &(&1.status == :off))

      no_bwrap = Monitor.live(roster, sample, @now, true, false)
      assert live_row(no_bwrap, "loc").status == :off
      assert live_row(no_bwrap, "fb").status == :off
      assert live_row(no_bwrap, "gw").status == :elsewhere
      assert live_row(no_bwrap, "nat").status == :native
    end

    test "stale after 10 seconds, and empty when there are no readings" do
      roster = live_roster([agent("a", name: "Alpha")])
      fresh = live_point(10, %{"a" => 1})
      stale = live_point(11, %{"a" => 1})

      refute Monitor.live(roster, %{at: fresh.at, points: [fresh]}, @now, true, true).stale?
      assert Monitor.live(roster, %{at: stale.at, points: [stale]}, @now, true, true).stale?

      empty = Monitor.live(roster, %{at: nil, points: []}, @now, true, true)
      assert empty.at == nil and empty.stale?
      assert [%{status: :no_process, ram: nil, points: []}] = empty.agents

      assert Monitor.live([], %{at: fresh.at, points: [fresh]}, @now, true, true).agents == []
    end

    test "order stays put when byte values change" do
      agents = [agent("b", name: "Bravo"), agent("a", name: "Alpha")]
      roster = live_roster(agents)

      first = live_point(2, %{"a" => 100, "b" => 900})
      second = live_point(2, %{"a" => 900, "b" => 100})

      ids = fn point ->
        Monitor.live(roster, %{at: point.at, points: [point]}, @now, true, true).agents
        |> Enum.map(& &1.id)
      end

      assert ids.(first) == ["a", "b"]
      assert ids.(second) == ["a", "b"]
    end

    test "points keep their real timestamps, so a sampling gap stays a gap" do
      agents = [agent("a", name: "Alpha")]
      roster = live_roster(agents)
      t0 = DateTime.add(@now, -20, :second)
      p0 = %{live_point(0, %{"a" => 100}) | at: t0}
      p1 = %{live_point(0, %{"a" => 300}) | at: DateTime.add(t0, 18, :second)}

      live = Monitor.live(roster, %{at: p1.at, points: [p0, p1]}, @now, true, true)
      [first, second] = hd(live.agents).points

      assert first.at == t0 and first.value == 100
      assert second.at == p1.at and second.value == 300
      assert DateTime.diff(second.at, first.at) == 18
    end

    test "a reading taken while the worker ledger was unavailable is unknown, not no-process" do
      agents = [agent("a", name: "Alpha")]
      roster = live_roster(agents)
      down = Map.put(live_point(1, %{}), :ledger?, false)

      live = Monitor.live(roster, %{at: down.at, points: [down]}, @now, true, true)
      row = hd(live.agents)

      assert row.status == :no_reading and row.ram == nil
      assert Enum.map(row.points, & &1.value) == [nil]
    end
  end

  test "label/1 maps known adapters and humanizes others" do
    assert Monitor.label(:claude_code) == "Claude Code"
    assert Monitor.label(:openai_chat) == "OpenAI Chat"
    assert Monitor.label(:process) == "Process"
    assert Monitor.label(:some_new) == "some new"
  end

  # Integration: needs Cympho.Monitor.Sampler (Task 3), which reads empty in test.
  test "read/2 returns only the company's agents with their creator tree" do
    company =
      Repo.insert!(%Company{name: "Mon", slug: "mon-#{System.unique_integer([:positive])}"})

    other = Repo.insert!(%Company{name: "Oth", slug: "oth-#{System.unique_integer([:positive])}"})
    parent = Repo.insert!(%Agent{name: "Mira", role: :engineer, company_id: company.id})

    Repo.insert!(%Agent{
      name: "Iris",
      role: :engineer,
      company_id: company.id,
      adapter: :codex,
      created_by_agent_id: parent.id
    })

    Repo.insert!(%Agent{name: "Elsewhere", role: :engineer, company_id: other.id})

    data = Monitor.read(company.id, :minute)

    assert Enum.map(data.agents, & &1.name) == ["Mira", "Iris"]

    assert [%{children: [child_id]}, %{id: child_id, parent_id: creator_id, adapter: :codex}] =
             data.agents

    assert creator_id == parent.id
    assert hd(data.agents).adapter == :claude_code
    assert is_boolean(data.enabled?) and is_boolean(data.stale?)
  end
end
