defmodule CymphoWeb.MonitorLive.FilesTest do
  @moduledoc """
  `CymphoWeb.MonitorLive.Files`: the storage breakdown, the cleanup dialog and
  the cleanup log, rendered from hand-built read-model maps.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CymphoWeb.MonitorLive.Files

  @gib 1024 * 1024 * 1024
  @mib 1024 * 1024

  @mira "11111111-1111-4111-8111-111111111111"
  @iris "22222222-2222-4222-8222-222222222222"
  @rowan "33333333-3333-4333-8333-333333333333"
  @sol "44444444-4444-4444-8444-444444444444"
  @issue_a "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @issue_b "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp data(overrides \\ %{}) do
    Map.merge(
      %{
        current: %{
          at: now(),
          ram: %{used: 9 * @gib, total: 16 * @gib, available: 7 * @gib},
          disk: %{used: 176 * @gib, total: 256 * @gib, available: 80 * @gib},
          app_ram: @gib,
          agents: %{},
          active: %{claude_code: 1}
        },
        history: [],
        agents: [],
        enabled?: true,
        stale?: false
      },
      overrides
    )
  end

  defp home(agent_id, issue_id, name, eligible?, modified) do
    %{
      agent_id: agent_id,
      issue_id: issue_id,
      bytes: 3 * @gib,
      cache_bytes: @gib,
      session_bytes: 768 * @mib,
      session_count: 3,
      fingerprint: "fp-#{issue_id}",
      last_modified: modified,
      agent_name: name,
      eligible?: eligible?
    }
  end

  defp claude do
    %{
      adapter: :claude_code,
      label: "Claude Code",
      status: :managed,
      bytes: 6 * @gib,
      cache_bytes: 2 * @gib,
      session_bytes: 1536 * @mib,
      session_count: 6,
      active: 1,
      eligible_cache_bytes: @gib,
      eligible_session_count: 3,
      eligible_session_bytes: 768 * @mib,
      sessions: [
        home(@mira, @issue_a, "Mira", true, ~U[2026-12-10 09:30:00Z]),
        home(@iris, @issue_b, "Iris", false, ~U[2026-12-13 08:05:00Z])
      ]
    }
  end

  defp harness(adapter, label, status) do
    %{
      adapter: adapter,
      label: label,
      status: status,
      bytes: nil,
      cache_bytes: nil,
      session_bytes: nil,
      session_count: nil,
      active: if(status == :temporary, do: 1),
      eligible_cache_bytes: 0,
      eligible_session_count: 0,
      eligible_session_bytes: 0,
      sessions: []
    }
  end

  defp agent(id, name, adapter, extra) do
    Map.merge(
      %{
        id: id,
        name: name,
        adapter: adapter,
        parent_id: nil,
        depth: 0,
        children: [],
        ram: nil,
        peak: nil,
        series: [],
        remote?: false,
        workspace_bytes: 12 * @gib,
        harness_bytes: 3 * @gib
      },
      extra
    )
  end

  defp storage do
    %{
      agents: [
        agent(@mira, "Mira", :claude_code, %{children: [@iris]}),
        agent(@iris, "Iris", :claude_code, %{
          parent_id: @mira,
          depth: 1,
          workspace_bytes: 3 * @gib,
          harness_bytes: nil
        }),
        agent(@rowan, "Rowan", :codex, %{workspace_bytes: 8 * @gib, harness_bytes: nil}),
        agent(@sol, "Sol", :openclaw, %{
          remote?: true,
          workspace_bytes: nil,
          harness_bytes: nil
        })
      ],
      harnesses: [
        claude(),
        harness(:codex, "Codex", :temporary),
        harness(:openclaw, "OpenClaw", :remote)
      ]
    }
  end

  defp receipt(kind) do
    %{
      at: ~U[2026-12-13 14:05:00Z],
      kind: kind,
      harness: :claude_code,
      count: 4,
      bytes: 768 * @mib,
      skipped: 1
    }
  end

  defp inventory(overrides \\ %{}) do
    Map.merge(
      %{
        at: now(),
        app_bytes: 5 * @gib,
        workspace_bytes: 24 * @gib,
        harness_bytes: 11 * @gib,
        by_agent: %{},
        homes: claude().sessions,
        eligible: Enum.take(claude().sessions, 1),
        harness_status: :ok,
        log: []
      },
      overrides
    )
  end

  defp render_storage(assigns) do
    render_component(
      &Files.storage/1,
      Keyword.merge(
        [
          data: data(),
          inventory: inventory(),
          storage: storage(),
          scanning?: false,
          group: :harness
        ],
        assigns
      )
    )
    |> Floki.parse_fragment!()
  end

  defp render_dialog(assigns) do
    render_component(
      &Files.dialog/1,
      Keyword.merge(
        [
          data: data(),
          inventory: inventory(),
          storage: storage(),
          dialog: :manage,
          harness: :claude_code,
          ack?: false,
          receipt: nil,
          cleaning?: false,
          scanning?: false,
          current_company: %{id: "c", name: "Northstar"},
          review: "review-1"
        ],
        assigns
      )
    )
    |> Floki.parse_fragment!()
  end

  defp attr(html, selector, name),
    do: html |> Floki.find(selector) |> Floki.attribute(name) |> List.first()

  defp text(html), do: html |> Floki.text(sep: " ") |> String.replace(~r/\s+/, " ")

  defp row(html, label) do
    html
    |> Floki.find("tbody tr")
    |> Enum.find(&(Floki.text(&1) =~ label))
  end

  defp refute_private(html) do
    raw = Floki.raw_html(html)
    refute raw =~ @issue_a
    refute raw =~ @issue_b
    refute raw =~ "fp-"
    refute raw =~ ".claude"
    refute raw =~ "/homes/"
  end

  describe "storage/1 by harness" do
    test "shows the measured footprint, a managed Claude row and honest temporary/remote rows" do
      html = render_storage([])

      assert text(Floki.find(html, "#monitor-storage h2")) =~ "40 GiB"
      foot = Floki.find(html, ".mon-file-kinds")
      assert text(row(foot, "Workspaces")) =~ "24 GiB"
      assert text(row(foot, "Harness homes")) =~ "11 GiB"
      assert text(row(foot, "Installed app")) =~ "5 GiB"
      assert text(html) =~ "80 GiB free"

      claude = row(html, "Claude Code")
      assert text(claude) =~ "6 GiB"
      assert text(claude) =~ "6 saved"
      assert text(claude) =~ "1 active"
      assert attr(claude, "button[phx-value-adapter=claude_code]", "phx-click") =~ "manage"

      codex = row(html, "Codex")
      assert text(codex) =~ "Temporary"
      assert Floki.find(codex, "button") == []

      openclaw = row(html, "OpenClaw")
      assert text(openclaw) =~ "Remote"
      assert Floki.find(openclaw, "button") == []

      assert attr(html, "button[phx-value-value=harness]", "aria-pressed") == "true"
      assert attr(html, "#monitor-scan", "phx-click") == "scan"
      refute_private(html)
    end

    test "a partial footprint says so instead of counting a missing store as zero" do
      html = render_storage(inventory: inventory(%{app_bytes: nil}))

      assert text(Floki.find(html, "#monitor-storage h2")) =~ "at least 35 GiB"
      assert text(row(Floki.find(html, ".mon-file-kinds"), "Installed app")) =~ "Not measured"
    end

    test "every harness row fills the same columns as the header, with or without Cache" do
      html = render_storage([])
      [table] = Floki.find(html, "table.mon-h")
      [header] = Floki.find(table, "thead tr")

      slots = fn tr, keep? ->
        tr
        |> Floki.children()
        |> Enum.filter(&match?({_, _, _}, &1))
        |> Enum.filter(keep?)
        |> Enum.map(&String.to_integer(List.first(Floki.attribute(&1, "colspan")) || "1"))
        |> Enum.sum()
      end

      # Cells the phone rules take out of the accessibility tree (display:none), per row status.
      [_, phone_css] =
        "assets/css/r3-pages/monitor-files.css"
        |> File.read!()
        |> String.split("@media (max-width:640px){", parts: 2)

      removed =
        for [selector] <-
              Regex.scan(~r/([^{}]+)\{display:none\}/, phone_css, capture: :all_but_first),
            [cls] <- Regex.scan(~r/\.(mon-[a-z-]+)/, selector, capture: :all_but_first),
            do: {String.contains?(selector, ~s|tr:not([data-status="managed"])|), cls}

      phone? = fn tr ->
        others? = Floki.attribute(tr, "data-status") not in [[], ["managed"]]

        fn cell ->
          classes = cell |> Floki.attribute("class") |> List.first("") |> String.split()

          not Enum.any?(removed, fn {only_others?, cls} ->
            cls in classes and (others? or not only_others?)
          end)
        end
      end

      for tr <- Floki.find(table, "tbody tr") do
        assert slots.(tr, fn _ -> true end) == slots.(header, fn _ -> true end),
               Floki.raw_html(tr)

        assert slots.(tr, phone?.(tr)) == slots.(header, phone?.(header)), Floki.raw_html(tr)
      end
    end

    test "harness rows keep table semantics with explicit roles, for the phone's stacked grid" do
      html = render_storage([])
      [table] = Floki.find(html, "table.mon-h")

      assert Floki.attribute(table, "role") == ["table"]

      assert Floki.attribute(Floki.find(table, "thead, tbody"), "role") == [
               "rowgroup",
               "rowgroup"
             ]

      assert table |> Floki.find("tr") |> Floki.attribute("role") |> Enum.uniq() == ["row"]

      assert table |> Floki.find("thead th") |> Floki.attribute("role") |> Enum.uniq() == [
               "columnheader"
             ]

      for tr <- Floki.find(table, "tbody tr") do
        assert Floki.attribute(Floki.find(tr, "th"), "role") == ["rowheader"]
        assert tr |> Floki.find("td") |> Floki.attribute("role") |> Enum.uniq() == ["cell"]
        assert [_] = Floki.find(tr, "td.mon-file-size")
        assert [_] = Floki.find(tr, "td.mon-file-sess")
      end

      claude = row(html, "Claude Code")
      assert text(Floki.find(claude, ".mon-file-size")) == "6 GiB"
      assert text(Floki.find(claude, ".mon-file-sess")) =~ "6 saved"

      manage = attr(claude, ".mon-act button", "phx-click")
      assert manage =~ ~s(["push_focus",{}]) and manage =~ ~s("event":"manage")
    end

    test "while a scan runs, Manage cannot open a competing dialog yet keeps the returning focus" do
      claude = row(render_storage(scanning?: true), "Claude Code")
      # Still focusable, so a dialog closing during the scan can return focus to it.
      refute attr(claude, ".mon-act button", "disabled")
      assert attr(claude, ".mon-act button", "aria-disabled") == "true"
      refute attr(claude, ".mon-act button", "phx-click")

      idle = row(render_storage([]), "Claude Code")
      refute attr(idle, ".mon-act button", "aria-disabled")
      assert attr(idle, ".mon-act button", "phx-click") =~ "manage"
    end

    test "the storage cleanup opener returns focus to the storage heading" do
      html = render_storage([])

      assert attr(html, "#monitor-storage-review", "phx-click") =~
               ~s(["push_focus",{"to":"#monitor-storage-t"}])

      assert attr(html, "#monitor-storage-t", "tabindex") == "-1"
    end

    test "Manage counts unverified homes as unknown cache, not none" do
      unverified = %{claude() | status: :unavailable, bytes: nil, eligible_cache_bytes: 0}
      html = render_storage(storage: %{storage() | harnesses: [unverified]})

      assert Floki.find(html, "#monitor-storage-review") == []
      refute text(html) =~ "Review cleanup"
    end

    test "loading and failed scans offer a rescan without inventing sizes" do
      loading = render_storage(inventory: nil, storage: nil, scanning?: true)
      assert text(loading) =~ "Scanning"
      assert attr(loading, "#monitor-scan", "disabled")
      assert Floki.find(loading, ".mon-file-kinds") == []

      failed = render_storage(inventory: nil, storage: nil)
      assert text(failed) =~ "could not be measured"
      refute attr(failed, "#monitor-scan", "disabled")
    end

    test "a scan older than two minutes asks for a rescan and blocks cleanup" do
      old = DateTime.add(now(), -121, :second)
      html = render_storage(inventory: inventory(%{at: old}))

      assert text(html) =~ "Rescan before cleaning"
      assert attr(html, "button[phx-click*=review_cache]", "disabled")
    end

    test "the cleanup log lists the recent receipts it is given without paths" do
      html = render_storage(inventory: inventory(%{log: [receipt(:sessions), receipt(:cache)]}))

      refute text(Floki.find(html, "#monitor-log summary")) =~ "visit"
      entries = Floki.find(html, "#monitor-log li")
      assert length(entries) == 2
      assert text(hd(entries)) =~ "14:05 UTC"
      assert text(hd(entries)) =~ "Saved sessions"
      assert text(hd(entries)) =~ "4 sessions"
      assert text(hd(entries)) =~ "768 MiB"
      assert text(hd(entries)) =~ "1 home skipped or incomplete"

      empty = render_storage([])
      refute text(Floki.find(empty, "#monitor-log")) =~ "visit"
    end
  end

  describe "storage/1 by agent" do
    test "indents subagents under their parent and never shows remote agents as zero" do
      html = render_storage(group: :agent)

      assert attr(html, "button[phx-value-value=agent]", "aria-pressed") == "true"
      mira = row(html, "Mira")
      assert text(mira) =~ "Includes 1 subagent"
      assert text(mira) =~ "15 GiB"

      iris = row(html, "Iris")
      assert Floki.attribute(iris, "data-depth") == ["1"]
      assert text(iris) =~ "Not measured"

      sol = row(html, "Sol")
      assert text(sol) =~ "Remote"
      refute text(sol) =~ "0 B"
      assert text(html) =~ "current assignee"
    end

    test "a remote agent with local workspaces or subagent homes shows them apart from remote storage" do
      sol =
        agent(@sol, "Sol", :openclaw, %{
          remote?: true,
          children: [@rowan],
          workspace_bytes: 4 * @gib,
          harness_bytes: 2 * @gib
        })

      html = render_storage(group: :agent, storage: %{storage() | agents: [sol]})
      text = text(row(html, "Sol"))

      assert text =~ "4 GiB"
      assert text =~ "2 GiB"
      assert text =~ "6 GiB"
      assert text =~ "remote not measured"
      refute text =~ "not on this server"

      none = %{sol | children: [], workspace_bytes: 0, harness_bytes: 0}
      html = render_storage(group: :agent, storage: %{storage() | agents: [none]})
      assert text(row(html, "Sol")) =~ "not on this server"
    end
  end

  describe "dialog/1" do
    test "renders nothing without a dialog" do
      assert render_dialog(dialog: nil) == []
    end

    test "manage lists scoped saved sessions with dates, agents and exclusions, without paths" do
      html = render_dialog(dialog: :manage)

      assert attr(html, "[role=dialog]", "aria-modal") == "true"
      assert text(html) =~ "Northstar"
      assert text(html) =~ "10 Dec 09:30 UTC"
      assert text(row(html, "Iris")) =~ "Kept"
      assert text(html) =~ "protected"
      assert attr(html, "button[phx-click*=review_cache]", "phx-click")
      assert attr(html, "button[phx-click=review_sessions]", "phx-click")
      assert Floki.find(html, "#monitor-confirm") == []
      refute_private(html)
    end

    test "Codex is temporary: no cache review, no delete and no confirm" do
      html = render_dialog(dialog: :manage, harness: :codex)

      assert text(html) =~ "Temporary"
      assert Floki.find(html, "button[phx-click=review_sessions]") == []
      assert Floki.find(html, "button[phx-click*=review_cache]") == []
      assert Floki.find(html, "#monitor-confirm") == []
    end

    test "session deletion starts disabled until the loss is acknowledged" do
      html = render_dialog(dialog: :sessions)

      assert attr(html, "#monitor-confirm", "disabled")
      assert attr(html, "#monitor-confirm", "phx-click") == "confirm"
      assert attr(html, "#monitor-confirm", "phx-value-review") == "review-1"
      assert attr(html, "#monitor-ack", "phx-click") == "ack"
      refute attr(html, "#monitor-ack", "checked")
      assert text(html) =~ "resume"
      assert text(html) =~ "Northstar"
      assert text(html) =~ "3 sessions"
      assert text(html) =~ "1 active run excluded"
      assert text(html) =~ "1 home kept"

      assert html
             |> Floki.find("input")
             |> Enum.all?(&(Floki.attribute(&1, "type") == ["checkbox"]))

      refute_private(html)

      acked = render_dialog(dialog: :sessions, ack?: true)
      refute attr(acked, "#monitor-confirm", "disabled")
      assert attr(acked, "#monitor-ack", "checked")
    end

    test "cache review needs no acknowledgement and keeps sessions and active homes" do
      html = render_dialog(dialog: :cache)

      refute attr(html, "#monitor-confirm", "disabled")
      assert Floki.find(html, "#monitor-ack") == []
      assert text(html) =~ "1 GiB"
      assert text(html) =~ "Saved sessions"
      assert text(row(html, "Mira")) =~ "1 GiB"
      refute row(html, "Iris")
    end

    test "stale readings, an old scan, a missing review or a running cleanup block the confirm" do
      old = inventory(%{at: DateTime.add(now(), -121, :second)})

      for {assigns, reason} <- [
            {[data: data(%{stale?: true})], "Readings are delayed"},
            {[inventory: old], "Rescan"},
            {[review: nil], "Review again"},
            {[cleaning?: true], "Removing"}
          ] do
        html = render_dialog([dialog: :cache] ++ assigns)
        assert attr(html, "#monitor-confirm", "disabled"), inspect(assigns)
        assert text(html) =~ reason
      end
    end

    test "the receipt reports removed sizes and skipped homes" do
      html = render_dialog(dialog: :receipt, receipt: receipt(:cache))

      assert text(html) =~ "4 files"
      assert text(html) =~ "768 MiB"
      assert text(html) =~ "1 home skipped or incomplete"
      assert text(html) =~ "14:05 UTC"
      assert Floki.find(html, "#monitor-confirm") == []
    end

    test "a saved-session receipt counts sessions with their subagent files, not files" do
      html = render_dialog(dialog: :receipt, receipt: %{receipt(:sessions) | skipped: 0})

      assert text(html) =~ "Removed 4 sessions"
      assert text(html) =~ "subagent"
      refute text(html) =~ "files ·"
      assert text(html) =~ "Cleanup finished"
    end

    test "a receipt that removed nothing or skipped homes does not read as a success" do
      none = render_dialog(dialog: :receipt, receipt: %{receipt(:sessions) | count: 0, bytes: 0})
      refute text(none) =~ "Removed"
      refute text(none) =~ "finished"
      assert text(none) =~ "Nothing was removed"
      assert text(none) =~ "1 home skipped or incomplete"

      partial = render_dialog(dialog: :receipt, receipt: receipt(:sessions))
      assert text(partial) =~ "Removed 4 sessions"
      assert text(partial) =~ "incomplete"
      refute text(Floki.find(partial, "#monitor-dialog-t")) =~ "Cleanup finished"
    end

    test "a receipt with an unknown outcome never reads as nothing removed" do
      unknown = %{receipt(:sessions) | count: 0, bytes: 0, skipped: 0} |> Map.put(:unknown, 1)
      html = render_dialog(dialog: :receipt, receipt: unknown)

      assert text(Floki.find(html, "#monitor-dialog-t")) =~ "Cleanup result unknown"
      assert text(html) =~ "1 home with an unknown result"
      assert text(html) =~ "Rescan"
      refute text(html) =~ "Nothing was removed"
      refute text(html) =~ "No sessions were removed"
      refute text(html) =~ "finished"

      # After partial loss: what is known stays, the unknown is named.
      partial = Map.put(receipt(:sessions), :unknown, 1)
      html = render_dialog(dialog: :receipt, receipt: partial)
      assert text(html) =~ "Removed 4 sessions"
      assert text(html) =~ "1 home with an unknown result"
      assert text(Floki.find(html, "#monitor-dialog-t")) =~ "Cleanup result unknown"

      log = render_storage(inventory: inventory(%{log: [unknown]}))
      assert text(Floki.find(log, "#monitor-log li")) =~ "1 home with an unknown result"
    end

    test "while files are removed the dialog cannot be dismissed and says so" do
      for kind <- [:cache, :sessions] do
        html = render_dialog(dialog: kind, cleaning?: true, ack?: true)
        [wrapper] = Floki.find(html, "#monitor-dialog")

        refute Floki.attribute(wrapper, "phx-window-keydown") |> List.first(), inspect(kind)
        refute attr(html, ".dlg-s", "phx-click"), inspect(kind)
        assert attr(html, "button[aria-label=Close]", "disabled"), inspect(kind)
        assert attr(html, ".ink-f .pd", "disabled"), inspect(kind)
        assert attr(html, "#monitor-confirm", "disabled"), inspect(kind)

        assert attr(html, "#monitor-progress", "role") == "status"
        assert attr(html, "#monitor-progress", "phx-mounted") =~ "focus"
        assert text(Floki.find(html, "#monitor-progress")) =~ "cannot be stopped"
      end

      assert attr(
               render_dialog(dialog: :sessions, cleaning?: true, ack?: true),
               "#monitor-ack",
               "disabled"
             )

      idle = render_dialog(dialog: :sessions)
      assert attr(idle, "#monitor-dialog", "phx-window-keydown") =~ "close"
      assert attr(idle, ".dlg-s", "phx-click") =~ "close"
      refute attr(idle, "#monitor-ack", "disabled")
      assert Floki.find(idle, "#monitor-progress") == []
    end

    test "while a scan runs the dialog offers no competing action" do
      old = inventory(%{at: DateTime.add(now(), -121, :second)})
      manage = render_dialog(dialog: :manage, scanning?: true, inventory: old)

      assert attr(manage, "button[phx-click*=review_cache]", "disabled")
      assert attr(manage, "button[phx-click=review_sessions]", "disabled")
      assert text(manage) =~ "Scanning local files"
      assert Floki.find(manage, "#monitor-dialog-rescan") == []

      cache = render_dialog(dialog: :cache, scanning?: true)
      assert attr(cache, "#monitor-confirm", "disabled")
    end

    test "a receipt that freed bytes without a whole session still reports what was removed" do
      html = render_dialog(dialog: :receipt, receipt: %{receipt(:sessions) | count: 0})

      assert text(html) =~ "Removed 768 MiB"
      assert text(html) =~ "no session fully removed"
      assert text(Floki.find(html, "#monitor-dialog-t")) =~ "Cleanup incomplete"
      refute text(html) =~ "Nothing was removed"
      refute text(html) =~ "No sessions were removed"
    end

    test "focus returns to the opener once, when the whole dialog closes" do
      for kind <- [:manage, :cache, :sessions, :receipt] do
        html = render_dialog(dialog: kind, receipt: receipt(:cache))

        assert attr(html, "#monitor-dialog", "phx-remove") =~ "pop_focus", inspect(kind)

        # Steps inside the dialog (Cancel back to Manage, Escape, Close) never pop on their own.
        for attr <- ["phx-click", "phx-window-keydown"],
            value <- html |> Floki.find("[#{attr}]") |> Floki.attribute(attr) do
          refute value =~ "pop_focus", "#{kind} #{attr}: #{value}"
        end
      end
    end

    test "only agents who lose sessions are named; cache-only homes are not" do
      cache_only = %{
        home(@rowan, @issue_b, "Rowan", true, ~U[2026-12-11 10:00:00Z])
        | session_count: 0,
          session_bytes: 0
      }

      storage = %{
        storage()
        | harnesses: [%{claude() | sessions: claude().sessions ++ [cache_only]}]
      }

      html = render_dialog(dialog: :sessions, storage: storage)

      assert text(Floki.find(html, ".mon-intro")) =~ "Mira"
      refute text(html) =~ "Rowan"
      assert text(row(render_dialog(dialog: :cache, storage: storage), "Rowan")) =~ "1 GiB"
    end

    test "review lists show every home, scrollable, without truncation" do
      homes =
        for n <- 1..25 do
          home(@mira, "issue-#{n}", "Agent #{n}", true, ~U[2026-12-10 09:30:00Z])
        end

      storage = %{storage() | harnesses: [%{claude() | sessions: homes}]}

      for kind <- [:manage, :cache, :sessions] do
        html = render_dialog(dialog: kind, storage: storage)
        assert length(Floki.find(html, ".mon-homes tbody tr")) == 25, inspect(kind)
        refute text(html) =~ "more home"
      end
    end

    test "a stale scan offers a rescan inside the dialog" do
      old = inventory(%{at: DateTime.add(now(), -121, :second)})

      for kind <- [:manage, :cache, :sessions] do
        html = render_dialog(dialog: kind, inventory: old)
        assert attr(html, "#monitor-dialog-rescan", "phx-click") == "scan", inspect(kind)
      end

      assert Floki.find(render_dialog(dialog: :cache), "#monitor-dialog-rescan") == []
    end
  end

  test "monitor-files.css is scoped, plots in --monitor-plot and carries no colour literal" do
    css = File.read!("assets/css/r3-pages/monitor-files.css")
    rules = Regex.replace(~r{/\*.*?\*/}s, css, "")

    assert rules =~ "var(--monitor-plot)"
    refute rules =~ "--cat-1"
    refute rules =~ ~r/color-mix|#[0-9a-fA-F]{3,8}\b|rgba?\(/

    for [selector] <- Regex.scan(~r/([^{};]+)\{/, rules, capture: :all_but_first),
        not String.starts_with?(String.trim(selector), "@"),
        part <- selector |> String.replace(~r/\([^()]*\)/, "()") |> String.split(",") do
      assert String.trim(part) =~ ~r/^\.cy-r3 /, "unscoped selector: #{part}"
    end
  end

  test "on phones harness rows stack without sideways scroll and sizes keep their unit" do
    css = File.read!("assets/css/r3-pages/monitor-files.css")
    [_, phone] = String.split(css, "@media (max-width:640px){", parts: 2)

    assert phone =~ ~r/\.mon-h tr\{display:grid/
    assert phone =~ ~r/\.mon-h,\.cy-r3 \.mon-h tbody\{display:block\}/
    assert phone =~ ~r/\.mon-h thead\{[^}]*clip:/
    # Not measured, the repeated sub and the lock say nothing the status line does not.
    assert phone =~ ~r/tr:not\(\[data-status="managed"\]\) :is\([^)]*\.mon-file-size/
    assert phone =~ ~r/tr:not\(\[data-status="managed"\]\) :is\([^)]*\.mon-act/
    assert css =~ ~r/\.mon-file-kinds td\.mono\{[^}]*white-space:nowrap/
    assert css =~ ~r/\.mon-file-size\{[^}]*white-space:nowrap/
  end

  test "file classes are distinct from the readings' and phone padding keeps subagent indents" do
    files = File.read!("assets/css/r3-pages/monitor-files.css")
    source = File.read!("lib/cympho_web/live/monitor_live/files.ex")
    readings = File.read!("assets/css/r3-pages/monitor.css")
    classes = &(~r/mon-[a-z0-9-]+/ |> Regex.scan(&1) |> List.flatten() |> MapSet.new())

    shared =
      MapSet.intersection(MapSet.union(classes.(files), classes.(source)), classes.(readings))

    assert MapSet.size(shared) == 0, inspect(MapSet.to_list(shared))

    refute files =~ ~r/data-depth[^{]*\]\s*th\s*\{[^}]*padding-left/
    assert files =~ ~r/\.mon-file-agents \.mon-name\{[^}]*margin-left:calc\(var\(--depth/
    refute source =~ ~r/contract|brief/i
  end
end
