defmodule CymphoWeb.MonitorLive.ReadingsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CymphoWeb.MonitorLive.Readings

  @gib 1024 * 1024 * 1024
  @now ~U[2026-12-13 14:00:00Z]

  defp gib(x), do: round(x * @gib)
  defp usage(used, total), do: %{used: gib(used), total: gib(total), available: gib(total - used)}
  defp ago(minutes), do: DateTime.add(@now, -minutes * 60)

  defp sample(at, ram, disk) do
    %{at: at, ram: ram, disk: disk, app_ram: gib(1.1), agents: %{}, active: %{}}
  end

  defp gap(at), do: %{at: at, ram: nil, disk: nil, app_ram: nil, agents: %{}, active: nil}

  # 13:58 measured, 13:59 missing, 14:00 measured.
  defp history do
    [
      sample(ago(2), usage(12.2, 16), usage(175, 256)),
      gap(ago(1)),
      sample(@now, usage(9.4, 16), usage(176, 256))
    ]
  end

  defp data(overrides \\ %{}) do
    Map.merge(
      %{
        current: sample(@now, usage(9.4, 16), usage(176, 256)),
        history: [],
        agents: [],
        enabled?: true,
        stale?: false
      },
      overrides
    )
  end

  defp storage(eligible) do
    %{
      agents: [],
      harnesses: [
        %{
          adapter: :claude_code,
          label: "Claude Code",
          status: :managed,
          bytes: gib(6),
          cache_bytes: gib(2),
          session_bytes: gib(1),
          session_count: 3,
          active: 1,
          eligible_cache_bytes: eligible,
          eligible_session_count: 2,
          eligible_session_bytes: gib(0.5),
          sessions: []
        }
      ]
    }
  end

  defp fresh_inventory, do: %{at: DateTime.utc_now()}

  defp overview(attrs) do
    attrs = Keyword.merge([data: data(), interval: :minute], attrs)
    render_component(&Readings.overview/1, attrs) |> Floki.parse_fragment!()
  end

  defp alerts(attrs) do
    attrs = Keyword.merge([data: data()], attrs)
    render_component(&Readings.alerts/1, attrs) |> Floki.parse_fragment!()
  end

  defp with_load(current, one, cores), do: Map.put(current, :load, %{one: one, cores: cores})

  defp live_card(attrs) do
    base = [
      live: %{at: @now, stale?: false, agents: []},
      enabled?: true,
      local_ready?: true
    ]

    attrs = Keyword.merge(base, attrs)
    render_component(&Readings.live/1, attrs) |> Floki.parse_fragment!()
  end

  defp live_row(id, overrides \\ %{}) do
    Map.merge(
      %{
        id: id,
        name: "Agent #{id}",
        adapter: :claude_code,
        runtime: nil,
        hired_by: nil,
        status: :running,
        ram: gib(1),
        starting: 0,
        points: [gib(1)],
        active: nil
      },
      overrides
    )
  end

  defp agents(attrs) do
    attrs = Keyword.merge([interval: :minute, expanded: nil], attrs)
    render_component(&Readings.agents/1, attrs) |> Floki.parse_fragment!()
  end

  defp text(doc), do: doc |> Floki.text() |> String.replace(~r/\s+/, " ")
  defp attr(doc, sel, name), do: doc |> Floki.find(sel) |> Floki.attribute(name) |> List.first()

  describe "overview" do
    test "the rulers show used, total, share and what is left" do
      doc = overview([])
      shorts = Floki.find(doc, ".mon-short")
      # memory strip, load block, disk wrapper, disk strip inside it
      assert length(shorts) == 4
      memory = Enum.at(shorts, 0)
      disk = Enum.at(shorts, 3)

      assert text(memory) =~ "59%"
      assert text(memory) =~ "9.4 GiB"
      assert text(memory) =~ "of 16 GiB used"
      assert text(memory) =~ "6.6 GiB available"
      assert text(disk) =~ "69%"
      assert text(disk) =~ "of 256 GiB used"
      assert text(disk) =~ "80 GiB free"

      assert length(Floki.find(memory, ".mon-teeth i")) == 60
      assert length(Floki.find(memory, ".mon-teeth i.on")) == 35
      assert length(Floki.find(disk, ".mon-teeth i.on")) == 41

      assert attr(memory, ".mon-meter", "aria-label") ==
               "Memory: 9.4 GiB of 16 GiB used, 59%, 6.6 GiB available"

      assert attr(doc, ".mon-state", "class") =~ "c-done"
      assert text(Floki.find(doc, ".mon-state")) =~ "Normal"
      assert text(Floki.find(doc, ".mon-stamp")) =~ "14:00 UTC"
    end

    test "the side panel strip shows in both modes with no mode gate and a load line" do
      doc = overview([])

      assert Floki.find(doc, ".mon-bands") == []
      assert Floki.find(doc, ".mon-strip.ui-advanced-only") == []
      assert text(Floki.find(doc, ".mon-strip")) =~ "59%"
      assert text(Floki.find(doc, ".mon-strip")) =~ "69%"
      # RAM and disk strips carry 60 teeth each; with no load reading the load block has none.
      assert length(Floki.find(doc, ".mon-strip .mon-teeth i")) == 120
      assert text(Floki.find(doc, ".mon-load")) =~ "Load: no reading"

      loaded =
        overview(
          data: data(%{current: with_load(sample(@now, usage(9.4, 16), usage(176, 256)), 0.4, 4)})
        )

      assert text(Floki.find(loaded, ".mon-load")) =~ "Load 0.4 · 4 cores · 1-min average"
      assert length(Floki.find(loaded, ".mon-load .mon-teeth i.on")) == 6
    end

    test "alerts holds only the delayed notice" do
      assert Floki.find(alerts([]), ".mon-notice") == []
      assert text(alerts(data: data(%{stale?: true}))) =~ "Readings delayed"
    end

    test "with no reading, values are unknown, never zero" do
      doc = overview(data: data(%{current: nil, stale?: true}))

      assert text(doc) =~ "No reading"
      assert Floki.find(doc, ".mon-teeth i.on") == []
      assert Floki.find(doc, ".mon-needle") == []
      refute text(doc) =~ "0 GiB"
      assert attr(doc, ".mon-short .mon-meter", "aria-label") == "Memory: no reading"
    end

    test "History opens the server history; without samples it says so" do
      closed = overview([])

      assert attr(closed, "button#monitor-history", "phx-click") == "history"
      assert attr(closed, "button#monitor-history", "aria-expanded") == "false"
      assert Floki.find(closed, "#monitor-server-history") == []

      empty = overview(history?: true)
      assert attr(empty, "#monitor-history", "aria-expanded") == "true"
      assert text(Floki.find(empty, "#monitor-server-history")) =~ "No samples yet"
    end

    test "server history draws a gap for a missing minute and lists every sample" do
      doc = overview(data: data(%{history: history()}), history?: true)
      block = Floki.find(doc, "#monitor-server-history")

      assert text(block) =~ "Last hour"
      assert text(block) =~ "Peak at 13:58 UTC"
      assert text(block) =~ "12.2 GiB"

      [memory_line | _] = block |> Floki.find(".mon-timeline .mon-line") |> Floki.attribute("d")
      assert length(Regex.scan(~r/M/, memory_line)) == 2

      tips = block |> Floki.find(".mon-plot") |> Floki.attribute("data-tips") |> hd()
      assert Jason.decode!(tips) |> length() == 60
      assert tips =~ "13:59 UTC · No sample"

      # The readout stays in the page (visually hidden) so its first change is announced.
      assert attr(block, ".mon-tip", "hidden") == nil
      assert attr(block, ".mon-tip", "class") =~ "sr"

      # Disk sits on an axis that does not start at zero, so only memory is shaded.
      assert length(Floki.find(block, ".mon-timeline.memory .mon-wash")) == 1
      assert Floki.find(block, ".mon-timeline.disk .mon-wash") == []
      assert text(Floki.find(block, ".mon-timeline.memory h2")) =~ "Memory (RAM)"

      rows =
        block
        |> Floki.find(".mon-samples tbody tr")
        |> Enum.map(&(&1 |> Floki.find("th, td") |> Enum.map(fn c -> Floki.text(c) end)))

      assert rows == [
               ["14:00", "9.4 GiB", "176 GiB"],
               ["13:59", "No sample", "No sample"],
               ["13:58", "12.2 GiB", "175 GiB"]
             ]
    end

    test "hourly history labels hours" do
      doc = overview(data: data(%{history: history()}), history?: true, interval: :hour)
      block = Floki.find(doc, "#monitor-server-history")

      assert text(block) =~ "Last 24 hours"
      assert attr(block, "button[phx-value-value=hour]", "aria-pressed") == "true"
      assert attr(block, "button[phx-value-value=minute]", "phx-click") == "interval"
      # A browser click sends the button's own value over phx-value-value.
      assert attr(block, "button[phx-value-value=hour]", "value") == "hour"
      assert attr(block, "button[phx-value-value=minute]", "value") == "minute"
      tips = block |> Floki.find(".mon-plot") |> Floki.attribute("data-tips") |> hd()
      assert Jason.decode!(tips) |> length() == 24
    end

    test "Review cleanup sits in the side panel when eligible Claude cache exists" do
      doc = overview(storage: storage(gib(1.5)), inventory: fresh_inventory())

      assert [button] = Floki.find(doc, "#monitor-review-cache")
      assert Floki.find(doc, ".mon-disk-block #monitor-review-cache") != []
      assert Floki.find(doc, ".ui-simple-only #monitor-review-cache") != []
      # Closing the dialog returns focus to the disk heading, which outlasts the opener.
      assert attr(doc, "#monitor-review-cache", "phx-click") =~ ~s(["push_focus",{"to")
      assert attr(doc, "#monitor-review-cache", "phx-click") =~ ~s("event":"review_cache")
      assert attr(doc, "#monitor-review-cache", "disabled") == nil
      assert Floki.text(button) =~ "Review cleanup"
    end

    test "no eligible cache or no scan means no review" do
      assert Floki.find(
               overview(storage: storage(0), inventory: fresh_inventory()),
               "#monitor-review-cache"
             ) ==
               []

      assert Floki.find(overview(storage: nil, inventory: nil), "#monitor-review-cache") == []
      assert text(overview(scanning?: true)) =~ "Checking disk use"
    end

    test "delayed readings and an old scan pause the review" do
      stale =
        overview(
          data: data(%{stale?: true}),
          storage: storage(gib(1)),
          inventory: fresh_inventory()
        )

      assert attr(stale, "#monitor-review-cache", "disabled") != nil
      refute text(stale) =~ "Readings delayed"
      assert text(alerts(data: data(%{stale?: true}))) =~ "Readings delayed"
      assert text(Floki.find(stale, ".mon-state")) =~ "Delayed"
      assert text(Floki.find(stale, ".mon-stamp")) =~ "Last reading 14:00 UTC"

      old = %{at: DateTime.add(DateTime.utc_now(), -300)}
      aged = overview(storage: storage(gib(1)), inventory: old)

      assert attr(aged, "#monitor-review-cache", "disabled") != nil
      assert text(aged) =~ "Scan is over two minutes old."
    end

    test "disk at 80% or more opens one Next step whose primary reviews the cache" do
      full = sample(@now, usage(9.4, 16), usage(220, 256))

      doc =
        overview(
          data: data(%{current: full}),
          storage: storage(gib(1.5)),
          inventory: fresh_inventory()
        )

      assert [_] = Floki.find(doc, "section.next")
      assert text(Floki.find(doc, "section.next")) =~ "Disk is 86% full"
      assert text(Floki.find(doc, "section.next")) =~ "Free up to 1.5 GiB"
      assert [_] = Floki.find(doc, "#monitor-review-cache")
      assert Floki.find(doc, "section.next .pw#monitor-review-cache") != []
      assert attr(doc, "#monitor-review-cache", "phx-click") =~ ~s(["push_focus",{"to")
      assert text(Floki.find(doc, ".mon-state")) =~ "Disk low"
      assert attr(doc, ".mon-disk-block .mon-meter", "class") =~ "warn"
    end

    test "79.5% stays under the 80% line; exactly 80% crosses it" do
      under = overview(data: data(%{current: sample(@now, usage(9.4, 16), usage(159, 200))}))

      assert Floki.find(under, "section.next") == []
      assert text(Floki.find(under, ".mon-disk-block")) =~ "79%"
      refute attr(under, ".mon-disk-block .mon-meter", "class") =~ "warn"
      assert text(Floki.find(under, ".mon-state")) =~ "Normal"

      at = overview(data: data(%{current: sample(@now, usage(9.4, 16), usage(200, 250))}))
      assert text(Floki.find(at, "section.next")) =~ "Disk is 80% full"
    end

    test "a missing RAM or disk reading is never Normal" do
      for current <- [sample(@now, nil, usage(176, 256)), sample(@now, usage(9.4, 16), nil)] do
        state = Floki.find(overview(data: data(%{current: current})), ".mon-state")

        refute text(state) =~ "Normal"
        assert text(state) =~ "Incomplete reading"
      end
    end

    test "an old or failed scan offers Rescan instead of waiting" do
      old = %{at: DateTime.add(DateTime.utc_now(), -300)}
      aged = overview(storage: storage(gib(1)), inventory: old)

      assert attr(aged, "#monitor-review-cache", "disabled") != nil
      assert attr(aged, "#monitor-rescan", "phx-click") == "scan"
      refute text(aged) =~ "Waiting"

      full = sample(@now, usage(9.4, 16), usage(220, 256))
      low = overview(data: data(%{current: full}), storage: storage(gib(1)), inventory: old)
      assert [_] = Floki.find(low, "#monitor-rescan")
      assert Floki.find(low, "section.next #monitor-rescan") != []

      failed = overview(storage: nil, inventory: nil)
      assert attr(failed, ".mon-disk-block #monitor-rescan", "phx-click") == "scan"
      assert text(failed) =~ "Disk use not checked"

      assert Floki.find(overview(scanning?: true), "#monitor-rescan") == []

      fresh = overview(storage: storage(gib(1)), inventory: fresh_inventory())
      assert Floki.find(fresh, "#monitor-rescan") == []
    end

    test "a pause reason is written once, with one stop" do
      full = sample(@now, usage(9.4, 16), usage(220, 256))

      doc =
        overview(
          data: data(%{current: full}),
          storage: storage(gib(1)),
          inventory: fresh_inventory(),
          scanning?: true
        )

      assert text(Floki.find(doc, "section.next")) =~ "Checking disk use…"
      refute text(doc) =~ "…."
    end

    test "disk at 80% without eligible cache is a lone problem" do
      full = sample(@now, usage(9.4, 16), usage(220, 256))

      doc =
        overview(data: data(%{current: full}), storage: storage(0), inventory: fresh_inventory())

      assert text(Floki.find(doc, "section.next")) =~ "Disk is 86% full"
      assert text(Floki.find(doc, "section.next")) =~ "No disposable cache"
      assert Floki.find(doc, ".ink") == []
      assert Floki.find(doc, "#monitor-review-cache") == []
    end

    test "unverified Claude Code homes are unknown cache, never none, and offer one Rescan" do
      [claude] = storage(0).harnesses
      unverified = %{storage(0) | harnesses: [%{claude | status: :unavailable, bytes: nil}]}
      full = sample(@now, usage(9.4, 16), usage(220, 256))

      for current <- [full, sample(@now, usage(9.4, 16), usage(100, 256))] do
        doc =
          overview(
            data: data(%{current: current}),
            storage: unverified,
            inventory: fresh_inventory()
          )

        refute text(doc) =~ "No disposable cache"
        assert Floki.find(doc, "#monitor-review-cache") == []
        assert text(Floki.find(doc, ".mon-disk-block")) =~ "could not be verified"
        assert [_] = Floki.find(doc, "#monitor-rescan")
        assert attr(doc, ".mon-disk-block #monitor-rescan", "phx-click") == "scan"
      end

      low =
        overview(data: data(%{current: full}), storage: unverified, inventory: fresh_inventory())

      assert text(Floki.find(low, "section.next")) =~ "could not be verified"
    end

    test "cache review openers return focus to a heading that outlasts them" do
      band = overview(storage: storage(gib(1.5)), inventory: fresh_inventory())
      assert attr(band, "#monitor-review-cache", "phx-click") =~ ~s("to":"#mon-band-disk")
      assert attr(band, "#mon-band-disk", "tabindex") == "-1"
      assert Floki.find(band, ".mon-disk-block #mon-band-disk") != []

      full = sample(@now, usage(9.4, 16), usage(220, 256))

      low =
        overview(
          data: data(%{current: full}),
          storage: storage(gib(1.5)),
          inventory: fresh_inventory()
        )

      # The Next step shows in both modes, so its opener returns to the server line.
      assert attr(low, "#monitor-review-cache", "phx-click") =~ ~s("to":"#monitor-server")
      assert attr(low, "#monitor-server", "tabindex") == "-1"
    end

    test "an old or running scan with no eligible cache claims nothing; an old one offers one Rescan" do
      full = sample(@now, usage(9.4, 16), usage(220, 256))
      old = %{at: DateTime.add(DateTime.utc_now(), -300)}

      for current <- [full, sample(@now, usage(9.4, 16), usage(100, 256))] do
        doc = overview(data: data(%{current: current}), storage: storage(0), inventory: old)

        refute text(doc) =~ "No disposable cache"
        assert [_] = Floki.find(doc, "#monitor-rescan")
        assert attr(doc, ".mon-disk-block #monitor-rescan", "phx-click") == "scan"
        assert text(Floki.find(doc, ".mon-disk-block")) =~ "Scan is over two minutes old."
      end

      scanning =
        overview(
          data: data(%{current: full}),
          storage: storage(0),
          inventory: fresh_inventory(),
          scanning?: true
        )

      refute text(scanning) =~ "No disposable cache"
      assert Floki.find(scanning, "#monitor-rescan") == []
    end
  end

  describe "agents" do
    defp rows do
      [
        %{
          id: "a-mira",
          name: "Mira",
          adapter: :claude_code,
          parent_id: nil,
          depth: 0,
          children: ["a-iris", "a-finn"],
          ram: gib(2.5),
          peak: gib(3.4),
          series: [gib(3.4), nil, gib(2.5)],
          remote?: false
        },
        %{
          id: "a-iris",
          name: "Iris",
          adapter: :claude_code,
          parent_id: "a-mira",
          depth: 1,
          children: [],
          ram: gib(0.8),
          peak: gib(1),
          series: [gib(1), nil, gib(0.8)],
          remote?: false
        },
        %{
          id: "a-finn",
          name: "Finn",
          adapter: :claude_code,
          parent_id: "a-mira",
          depth: 1,
          children: [],
          ram: gib(0.4),
          peak: gib(0.4),
          series: [gib(0.4), nil, gib(0.4)],
          remote?: false
        },
        %{
          id: "a-noa",
          name: "Noa",
          adapter: :cursor,
          parent_id: nil,
          depth: 0,
          children: [],
          ram: nil,
          peak: nil,
          series: [nil, nil, nil],
          remote?: false
        },
        %{
          id: "a-sol",
          name: "Sol",
          adapter: :openclaw,
          parent_id: nil,
          depth: 0,
          children: [],
          ram: nil,
          peak: nil,
          series: [nil, nil, nil],
          remote?: true
        }
      ]
    end

    defp agent_data(overrides \\ %{}),
      do: data(Map.merge(%{history: history(), agents: rows()}, overrides))

    defp row(doc, name),
      do: doc |> Floki.find(".mon-arow") |> Enum.find(&(Floki.text(&1) =~ name))

    test "rows show now and peak; unknown and remote rows say so" do
      doc = agents(data: agent_data())

      assert text(doc) =~ "Memory by agent"
      assert text(doc) =~ "2.5 GiB measured on this server"

      mira = row(doc, "Mira")
      assert text(mira) =~ "Includes 2 subagents"
      assert text(mira) =~ "2.5 GiB"
      assert text(mira) =~ "3.4 GiB"
      assert attr(mira, "button", "phx-click") == "agent"
      assert attr(mira, "button", "phx-value-id") == "a-mira"
      assert attr(mira, "button", "aria-expanded") == "false"

      assert text(row(doc, "Noa")) =~ "Unavailable"

      sol = row(doc, "Sol")
      assert text(sol) =~ "Remote · not measured"
      assert Floki.find(sol, "button") == []
      assert Floki.find(sol, ".mon-plot") == []

      refute text(doc) =~ "Iris"
      assert Floki.find(doc, ".mon-inline") == []
    end

    test "opening a parent shows its subagents, its trend and its samples" do
      doc = agents(data: agent_data(), expanded: "a-mira")

      assert attr(row(doc, "Mira"), "button", "aria-expanded") == "true"
      assert row(doc, "Iris")
      assert row(doc, "Finn")

      panel = Floki.find(doc, ".mon-inline")
      assert text(panel) =~ "Peak 3.4 GiB"
      assert text(panel) =~ "Each subagent is counted once"

      [line] = panel |> Floki.find(".mon-line") |> Floki.attribute("d")
      assert length(Regex.scan(~r/M/, line)) == 2

      rows =
        panel
        |> Floki.find(".mon-samples tbody tr")
        |> Enum.map(&(&1 |> Floki.find("th, td") |> Enum.map(fn c -> Floki.text(c) end)))

      assert rows == [["14:00", "2.5 GiB"], ["13:59", "No sample"], ["13:58", "3.4 GiB"]]
    end

    test "a low-memory agent's history reads on a rounded MiB axis; larger ones stay in GiB" do
      mib = &round(&1 * 1024 * 1024)

      ada = %{
        hd(rows())
        | id: "a-ada",
          name: "Ada",
          children: [],
          ram: mib.(1.5),
          peak: mib.(3.7),
          series: [mib.(3.7), nil, mib.(1.5)]
      }

      small =
        Floki.find(agents(data: agent_data(%{agents: [ada]}), expanded: "a-ada"), ".mon-inline")

      assert text(Floki.find(small, ".mon-inline-h")) =~ "last hour in MiB"
      assert small |> Floki.find(".mon-y span") |> Enum.map(&Floki.text/1) == ["4", "2", "0"]

      large = Floki.find(agents(data: agent_data(), expanded: "a-mira"), ".mon-inline")
      assert text(Floki.find(large, ".mon-inline-h")) =~ "last hour in GiB"
      assert large |> Floki.find(".mon-y span") |> Enum.map(&Floki.text/1) == ["4", "2", "0"]
    end

    test "a local agent with no measured sample says so instead of drawing an empty chart" do
      panel = Floki.find(agents(data: agent_data(), expanded: "a-noa"), ".mon-inline")

      assert text(panel) =~ "No samples yet"
      assert Floki.find(panel, ".mon-chart") == []
      assert Floki.find(panel, ".mon-samples") == []
    end

    test "opening a subagent keeps its family listed" do
      doc = agents(data: agent_data(), expanded: "a-iris")

      assert attr(row(doc, "Mira"), "button", "aria-expanded") == "false"
      assert attr(row(doc, "Iris"), "button", "aria-expanded") == "true"
      assert row(doc, "Finn")
    end

    test "interval switch and delayed readings" do
      doc = agents(data: agent_data(%{stale?: true}), interval: :hour)

      assert attr(doc, "button[phx-value-value=hour]", "aria-pressed") == "true"
      assert attr(doc, "button[phx-value-value=minute]", "aria-pressed") == "false"
      assert attr(doc, "button[phx-value-value=hour]", "value") == "hour"
      assert attr(doc, "button[phx-value-value=minute]", "value") == "minute"
      assert text(doc) =~ "Last 24 hours"
      assert text(Floki.find(doc, ".mon-arow.mon-cols")) =~ "Last"
    end

    test "agent execution off and an empty company" do
      off = agents(data: agent_data(%{enabled?: false}))
      assert text(off) =~ "Agent execution is off"
      assert Floki.find(off, ".mon-arow") == []

      empty = agents(data: data())
      assert text(empty) =~ "No agents in this company yet"
    end

    test "a gateway parent opens to its local subagent; only local memory is counted" do
      rows = [
        %{
          id: "a-gale",
          name: "Gale",
          adapter: :openclaw,
          parent_id: nil,
          depth: 0,
          children: ["a-kit"],
          ram: nil,
          peak: nil,
          series: [nil, nil, nil],
          remote?: true
        },
        %{
          id: "a-kit",
          name: "Kit",
          adapter: :claude_code,
          parent_id: "a-gale",
          depth: 1,
          children: [],
          ram: gib(0.6),
          peak: gib(0.7),
          series: [gib(0.7), nil, gib(0.6)],
          remote?: false
        }
      ]

      closed = agents(data: agent_data(%{agents: rows}))
      gale = row(closed, "Gale")

      assert text(gale) =~ "Includes 1 subagent"
      refute text(gale) =~ "subagents"
      assert text(gale) =~ "Remote · not measured"
      assert attr(gale, "button", "phx-value-id") == "a-gale"
      assert attr(gale, "button", "aria-expanded") == "false"
      assert text(closed) =~ "614 MiB measured on this server"
      refute text(closed) =~ "Kit"

      open = agents(data: agent_data(%{agents: rows}), expanded: "a-gale")
      assert text(row(open, "Kit")) =~ "614 MiB"
      assert text(row(open, "Gale")) =~ "Remote · not measured"
      assert Floki.find(open, ".mon-inline") == []
    end

    test "a gateway agent running a local fallback shows the harness that runs here, measured once" do
      rows = [
        %{
          id: "a-gale",
          name: "Gale",
          adapter: :openclaw,
          parent_id: nil,
          depth: 0,
          children: ["a-kit"],
          ram: gib(1.5),
          peak: gib(1.5),
          series: [nil, nil, gib(1.5)],
          remote?: true,
          runtime: :codex
        },
        %{
          id: "a-kit",
          name: "Kit",
          adapter: :claude_code,
          parent_id: "a-gale",
          depth: 1,
          children: [],
          ram: gib(0.5),
          peak: gib(0.5),
          series: [nil, nil, gib(0.5)],
          remote?: false,
          runtime: :claude_code
        }
      ]

      doc = agents(data: agent_data(%{agents: rows}))
      gale = row(doc, "Gale")

      refute text(gale) =~ "Remote"
      assert text(Floki.find(gale, "span.mon-harness")) =~ "Codex · fallback"
      assert text(Floki.find(gale, "span.mon-harness .sr")) =~ "configured OpenClaw"
      assert text(Floki.find(gale, ".mon-now")) =~ "1.5 GiB"
      assert attr(gale, "button", "aria-label") =~ "memory history"
      # The parent already holds its local subagent: counted once.
      assert text(doc) =~ "1.5 GiB measured on this server"

      open = agents(data: agent_data(%{agents: rows}), expanded: "a-gale")
      panel = Floki.find(open, ".mon-inline")
      assert text(panel) =~ "Codex · fallback"
      assert text(panel) =~ "configured OpenClaw"
    end

    test "a gateway agent keeps the local history it ran here and reads remote now" do
      ada = %{
        id: "a-ada",
        name: "Ada",
        adapter: :openclaw,
        parent_id: nil,
        depth: 0,
        children: [],
        ram: nil,
        peak: gib(0.8),
        series: [gib(0.8), nil, nil],
        remote?: true,
        runtime: nil
      }

      doc = agents(data: agent_data(%{agents: [ada]}))
      row = row(doc, "Ada")

      refute text(row) =~ "not measured"
      assert text(Floki.find(row, ".mon-now")) =~ "Remote now"
      refute text(row) =~ "Unavailable"
      assert text(Floki.find(row, ".mon-peak")) =~ "819 MiB"
      assert text(Floki.find(row, "span.mon-harness")) =~ "OpenClaw"
      refute text(row) =~ "fallback"
      assert text(doc) =~ "No agent memory measured on this server"

      panel =
        Floki.find(agents(data: agent_data(%{agents: [ada]}), expanded: "a-ada"), ".mon-inline")

      assert text(panel) =~ "Peak 819 MiB"
    end

    test "the breakdown labels BEAM allocation and agent RSS apart, never as parts of used" do
      breakdown = agents(data: agent_data()) |> Floki.find("details.mon-account")

      assert text(breakdown) =~ "Cympho (BEAM allocation) 1.1 GiB"
      assert text(breakdown) =~ "Local agent processes (RSS) 2.5 GiB"
      assert text(breakdown) =~ "do not add up to memory used"
      refute text(breakdown) =~ "other"
      refute text(breakdown) =~ "= 9.4 GiB"
      assert Floki.find(breakdown, ".mon-timeline") |> length() == 2

      off = agents(data: data(%{enabled?: false})) |> Floki.find("details.mon-account")
      assert text(off) =~ "Cympho (BEAM allocation) 1.1 GiB"
      refute text(off) =~ "Local agent"
    end

    test "every disclosure has its own id and keeps open, even with both server histories shown" do
      page =
        overview(data: agent_data(), history?: true) ++
          agents(data: agent_data(), expanded: "a-mira")

      details = Floki.find(page, "details")
      ids = Floki.attribute(details, "id")

      # Simple's server history, the breakdown, its server history and Mira's samples.
      assert length(details) == 4
      assert length(ids) == 4 and Enum.uniq(ids) == ids
      assert length(Floki.attribute(details, "phx-mounted")) == 4
      assert attr(page, "details.mon-account", "id") == "monitor-account"
    end
  end

  describe "live" do
    defp live_with(agents, overrides \\ %{}, attrs \\ []) do
      live_map = Map.merge(%{at: @now, stale?: false, agents: agents}, overrides)
      live_card(Keyword.merge([live: live_map], attrs))
    end

    defp live_doc_row(doc, name) do
      doc
      |> Floki.find(".mon-lrow")
      |> Enum.find(&(Floki.text(&1) =~ name))
    end

    test "header, Live dot, stamp and running summary with a sparkline row" do
      doc =
        live_with([
          live_row("a1", %{
            name: "Mira",
            ram: gib(1.5),
            points: [gib(1), gib(1.5)],
            hired_by: "Ana",
            starting: 1
          })
        ])

      assert text(doc) =~ "Agent memory"
      assert Floki.find(doc, ".mon-live-dot") != []
      assert text(Floki.find(doc, ".mon-live-stamp")) =~ "Updated 14:00:00"
      assert text(Floki.find(doc, ".mon-live-summary")) =~ "1 running here · 1.5 GiB"
      row = live_doc_row(doc, "Mira")
      assert row != nil
      assert text(row) =~ "Claude Code"
      assert text(row) =~ "hired by Ana"
      assert text(row) =~ "+1 starting"
      assert text(row) =~ "1.5 GiB"
      assert Floki.find(row, ".mon-chart.mini") != []
      refute text(doc) =~ "0 B"
      assert text(doc) =~ "Jobs shorter than 2 s may not appear"
    end

    test "stale header names the last reading and drops the Live dot" do
      doc = live_with([], %{stale?: true})
      assert Floki.find(doc, ".mon-live-dot") == []
      assert text(Floki.find(doc, ".mon-live-stamp")) =~ "Last reading 14:00:00"
      assert text(Floki.find(doc, ".mon-live-summary")) =~ "No agent is running here now"
    end

    test "state words for every status and never a zero size" do
      agents = [
        live_row("s1", %{name: "StartingOne", status: :starting, ram: nil, points: [nil]}),
        live_row("s2", %{name: "NoRead", status: :no_reading, ram: nil, points: [nil]}),
        live_row("s3", %{name: "NoProc", status: :no_process, ram: nil, points: []}),
        live_row("s4", %{
          name: "NativeOne",
          status: :native,
          ram: nil,
          points: [nil],
          adapter: :native
        }),
        live_row("s5", %{name: "Elsewhere", status: :elsewhere, ram: nil, points: [nil]}),
        live_row("s6", %{name: "OffOne", status: :off, ram: nil, points: [nil]})
      ]

      doc = live_with(agents)
      assert text(live_doc_row(doc, "StartingOne")) =~ "Starting…"
      assert text(live_doc_row(doc, "NoRead")) =~ "No reading"
      assert text(live_doc_row(doc, "NoProc")) =~ "No process"
      assert text(live_doc_row(doc, "NativeOne")) =~ "Inside Cympho"
      assert text(live_doc_row(doc, "Elsewhere")) =~ "Runs elsewhere"
      assert text(live_doc_row(doc, "OffOne")) =~ "Off"
      refute text(doc) =~ "0 B"
      # No value in any window: empty mini cells, no chart.
      assert Floki.find(doc, ".mon-chart.mini") == []
      assert length(Floki.find(doc, ".mon-lrow .mon-mini")) == 6
    end

    test "fallback caption names the runtime harness" do
      doc =
        live_with([
          live_row("f1", %{name: "Gale", adapter: :openclaw, runtime: :codex, ram: gib(2)})
        ])

      assert text(live_doc_row(doc, "Gale")) =~ "Codex · fallback"
    end

    test "off and bubblewrap panels" do
      off = live_with([live_row("o1")], %{}, enabled?: false)
      assert text(off) =~ "Agent execution is off on this server"
      bwrap = live_with([live_row("b1")], %{}, local_ready?: false)
      assert text(bwrap) =~ "bubblewrap is not installed"
    end

    test "empty company note" do
      doc = live_with([])
      assert text(doc) =~ "No agents in this company yet"
    end

    test "peaks under 1 GiB use the adaptive MiB axis, not the 1 GiB floor" do
      doc =
        live_with([
          live_row("a9", %{
            name: "Small",
            ram: 50 * 1024 * 1024,
            points: [40 * 1024 * 1024, 50 * 1024 * 1024]
          })
        ])

      text = Floki.raw_html(doc)
      # 50 MiB on a 64 MiB axis sits near y=22 in the 1000x100 viewBox;
      # on a 1 GiB axis it would sit at y=95, flat on the bottom.
      assert text =~ "21.9"
      refute text =~ "L991.7 95"
    end

    test "side panel Next step and server line stack at desktop widths" do
      sheet = File.read!("assets/css/r3-pages/monitor.css")
      assert sheet =~ ".mon-side .next{grid-template-columns:minmax(0,1fr)}"
      assert sheet =~ ".mon-side .mon-context{display:grid"
      assert sheet =~ ".mon-main{display:grid;grid-template-columns:minmax(0,1fr)"
      assert sheet =~ "max-width:1340px"
    end
  end

  test "app.css imports the Monitor sheets after ops.css" do
    app = File.read!("assets/css/app.css")
    {ops, _} = :binary.match(app, ~s|@import "r3-pages/ops.css";|)
    {monitor, _} = :binary.match(app, ~s|@import "r3-pages/monitor.css";|)
    {files, _} = :binary.match(app, ~s|@import "r3-pages/monitor-files.css";|)

    assert ops < monitor and monitor < files

    sheet = File.read!("assets/css/r3-pages/monitor.css")
    assert sheet =~ "var(--monitor-plot)"
    refute sheet =~ "--cat-1"
  end
end
