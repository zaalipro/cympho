defmodule CymphoWeb.MonitorLiveTest do
  # Application env (the operator list) is global, so this file runs alone.
  use CymphoWeb.LiveCase, async: false

  import CymphoWeb.R3PageHelpers

  alias CymphoWeb.MonitorLive

  @now ~U[2026-12-13 12:00:00Z]

  defp entry(overrides \\ %{}) do
    Map.merge(
      %{
        agent_id: Ecto.UUID.generate(),
        issue_id: Ecto.UUID.generate(),
        bytes: 4096,
        cache_bytes: 1024,
        session_bytes: 2048,
        session_count: 2,
        fingerprint: "fp-1",
        last_modified: @now
      },
      overrides
    )
  end

  defp inventory(age_seconds, eligible) do
    %{
      at: DateTime.add(@now, -age_seconds),
      app_bytes: nil,
      workspace_bytes: nil,
      harness_bytes: nil,
      by_agent: %{},
      homes: eligible,
      eligible: eligible,
      harness_status: :ok,
      log: []
    }
  end

  defp reviewing(overrides \\ %{}) do
    Map.merge(
      %{
        dialog: :cache,
        harness: :claude_code,
        review: "review-1",
        ack?: false,
        cleaning?: false,
        scanning?: false,
        data: readings(30),
        inventory: inventory(30, [entry()])
      },
      overrides
    )
  end

  defp readings(age_seconds),
    do: %{stale?: false, agents: [], current: %{at: DateTime.add(@now, -age_seconds)}}

  defp receipt(minute, kind \\ :cache) do
    %{
      at: DateTime.add(@now, minute * 60),
      kind: kind,
      harness: :claude_code,
      count: minute,
      bytes: 10,
      skipped: 0
    }
  end

  describe "confirmable/3" do
    test "accepts only the exact, current review of a fresh cache inventory" do
      assert MonitorLive.confirmable(reviewing(), "review-1", @now) == {:ok, :cache}

      for forged <- ["review-2", "", nil, %{"path" => "/"}, ["review-1"]] do
        assert MonitorLive.confirmable(reviewing(), forged, @now) == {:error, :unreviewed}
      end

      for dialog <- [nil, :manage, :receipt] do
        assert MonitorLive.confirmable(reviewing(%{dialog: dialog}), "review-1", @now) ==
                 {:error, :unreviewed}
      end

      # A consumed or cancelled review is nil and matches nothing, not even "".
      assert MonitorLive.confirmable(reviewing(%{review: nil}), "", @now) ==
               {:error, :unreviewed}
    end

    test "saved sessions need the separate acknowledgement" do
      sessions = reviewing(%{dialog: :sessions})

      assert MonitorLive.confirmable(sessions, "review-1", @now) == {:error, :unacknowledged}

      assert MonitorLive.confirmable(%{sessions | ack?: true}, "review-1", @now) ==
               {:ok, :sessions}
    end

    test "stale readings or an inventory older than 120 seconds block cleanup" do
      assert MonitorLive.confirmable(
               reviewing(%{inventory: inventory(120, [entry()])}),
               "review-1",
               @now
             ) ==
               {:ok, :cache}

      assert MonitorLive.confirmable(reviewing(%{data: readings(90)}), "review-1", @now) ==
               {:ok, :cache}

      # The reading's own time is checked at confirm, not only the flag from the last refresh.
      for overrides <- [
            %{inventory: inventory(121, [entry()])},
            %{inventory: nil},
            %{data: %{stale?: true, agents: []}},
            %{data: nil},
            %{data: readings(91)},
            %{data: readings(-5)},
            %{data: %{stale?: false, agents: [], current: nil}}
          ] do
        assert MonitorLive.confirmable(reviewing(overrides), "review-1", @now) ==
                 {:error, :stale}
      end
    end

    test "a running scan or cleanup blocks another confirmation" do
      assert MonitorLive.confirmable(reviewing(%{scanning?: true}), "review-1", @now) ==
               {:error, :busy}

      assert MonitorLive.confirmable(reviewing(%{cleaning?: true}), "review-1", @now) ==
               {:error, :busy}
    end

    test "nothing eligible of the reviewed kind is never submitted" do
      assert MonitorLive.confirmable(reviewing(%{inventory: inventory(5, [])}), "review-1", @now) ==
               {:error, :nothing}

      no_cache = inventory(5, [entry(%{cache_bytes: 0}), entry(%{cache_bytes: nil})])

      assert MonitorLive.confirmable(reviewing(%{inventory: no_cache}), "review-1", @now) ==
               {:error, :nothing}

      no_sessions = inventory(5, [entry(%{session_count: 0})])

      assert MonitorLive.confirmable(
               reviewing(%{dialog: :sessions, ack?: true, inventory: no_sessions}),
               "review-1",
               @now
             ) == {:error, :nothing}
    end
  end

  describe "merge_log/2" do
    test "keeps this visit's receipts and the stored log once each, newest first, at most ten" do
      stored = Enum.map(1..9, &receipt/1)
      visit = [receipt(12, :sessions), receipt(3)]

      merged = MonitorLive.merge_log(visit, stored)

      assert length(merged) == 10
      assert hd(merged) == receipt(12, :sessions)
      assert Enum.map(merged, & &1.count) == [12, 9, 8, 7, 6, 5, 4, 3, 2, 1]
      assert MonitorLive.merge_log([], nil) == []
    end
  end

  describe "event state" do
    defp socket(assigns \\ %{}) do
      base = %{
        __changed__: %{},
        flash: %{},
        data: %{stale?: false, agents: [%{id: "agent-1"}, %{id: "agent-2"}]},
        inventory: inventory(5, [entry()]),
        storage: %{harnesses: [%{adapter: :claude_code}, %{adapter: :codex}]},
        tab: :agents,
        group: :harness,
        history?: false,
        expanded: nil,
        dialog: nil,
        harness: nil,
        ack?: false,
        receipt: nil,
        review: nil,
        scanning?: false,
        cleaning?: false
      }

      %Phoenix.LiveView.Socket{assigns: Map.merge(base, assigns)}
    end

    defp event(socket, name, params \\ %{}) do
      {:noreply, socket} = MonitorLive.handle_event(name, params, socket)
      socket
    end

    test "each review gets a fresh single-use token and cancel drops it" do
      first = event(socket(), "review_cache")
      assert %{dialog: :cache, harness: :claude_code, ack?: false} = first.assigns
      assert is_binary(first.assigns.review) and byte_size(first.assigns.review) >= 16

      second = event(first, "review_cache")
      refute second.assigns.review == first.assigns.review

      closed = event(second, "close")
      assert %{dialog: nil, harness: nil, review: nil} = closed.assigns
    end

    test "no review opens while a cleanup or scan is running, or before the first scan" do
      for busy <- [
            socket(%{cleaning?: true}),
            socket(%{scanning?: true}),
            socket(%{inventory: nil})
          ] do
        assert event(busy, "review_sessions").assigns.dialog == nil
        assert event(busy, "review_cache").assigns.dialog == nil
      end
    end

    test "the acknowledgement belongs to the saved-session review only; cancel returns to the harness" do
      assert event(socket(), "ack").assigns.ack? == false
      assert event(event(socket(), "review_cache"), "ack").assigns.ack? == false

      sessions = event(socket(), "review_sessions")
      assert %{dialog: :sessions, harness: :claude_code, ack?: false} = sessions.assigns

      acked = event(sessions, "ack")
      assert acked.assigns.ack?
      refute event(acked, "ack").assigns.ack?

      cancelled = event(acked, "close")

      assert %{dialog: :manage, harness: :claude_code, review: nil, ack?: false} =
               cancelled.assigns
    end

    test "once a cleanup is confirmed, cancel, close and the acknowledgement no longer act" do
      acked = event(event(socket(), "review_sessions"), "ack")
      cleaning = %{acked | assigns: %{acked.assigns | cleaning?: true, review: nil}}

      for name <- ["close", "ack"] do
        assert %{dialog: :sessions, harness: :claude_code, ack?: true, cleaning?: true} =
                 event(cleaning, name).assigns
      end
    end

    test "a cleanup whose result is unknown says files may be gone and scans again" do
      socket = socket(%{dialog: :cache, cleaning?: true, current_company: %{id: "c"}})

      for result <- [{:ok, {:error, :unknown}}, {:exit, :killed}] do
        {:noreply, after_clean} = MonitorLive.handle_async(:clean, result, socket)

        assert %{cleaning?: false, dialog: nil, scanning?: true} = after_clean.assigns
        assert Phoenix.Flash.get(after_clean.assigns.flash, :error) =~ "may already be gone"
      end

      {:noreply, refused} = MonitorLive.handle_async(:clean, {:ok, {:error, :busy}}, socket)
      refute Phoenix.Flash.get(refused.assigns.flash, :error) =~ "may already be gone"
      refute refused.assigns.scanning?
    end

    test "manage opens only a harness the page lists" do
      assert %{dialog: :manage, harness: :codex, review: nil} =
               event(socket(), "manage", %{"adapter" => "codex"}).assigns

      for forged <- [%{"adapter" => "openclaw_x"}, %{"adapter" => "../home"}, %{}] do
        assert %{dialog: nil, harness: nil} = event(socket(), "manage", forged).assigns
      end

      assert event(socket(%{storage: nil}), "manage", %{"adapter" => "codex"}).assigns.dialog ==
               nil

      # A running scan would replace what Manage shows, so it waits for the scan.
      assert event(socket(%{scanning?: true}), "manage", %{"adapter" => "codex"}).assigns.dialog ==
               nil
    end

    test "views, grouping, history and agent disclosure accept known values only" do
      assert event(socket(), "tab", %{"value" => "storage"}).assigns.tab == :storage
      assert event(socket(), "tab", %{"value" => "secrets"}).assigns.tab == :agents
      assert event(socket(), "tab", %{}).assigns.tab == :agents

      assert event(socket(), "group", %{"value" => "agent"}).assigns.group == :agent
      assert event(socket(), "group", %{"value" => "path"}).assigns.group == :harness

      assert event(socket(), "history").assigns.history?
      refute event(event(socket(), "history"), "history").assigns.history?

      opened = event(socket(), "agent", %{"id" => "agent-2"})
      assert opened.assigns.expanded == "agent-2"
      assert event(opened, "agent", %{"id" => "agent-2"}).assigns.expanded == nil
      assert event(opened, "agent", %{"id" => "someone-else"}).assigns.expanded == "agent-2"
    end

    test "a confirmation without the current review is ignored" do
      reviewing = event(socket(), "review_cache")

      for params <- [%{}, %{"review" => "forged"}, %{"review" => nil}] do
        after_confirm = event(reviewing, "confirm", params)
        assert %{cleaning?: false, dialog: :cache} = after_confirm.assigns
        assert after_confirm.assigns.review == reviewing.assigns.review
      end

      assert %{cleaning?: false, dialog: nil} =
               event(socket(), "confirm", %{"review" => "forged"}).assigns
    end
  end

  test "the interval hook keeps one key per signed-in user and never clears browser data" do
    js = File.read!("assets/js/app.js")

    assert js =~ ~r/hooks: \{[^}]*\bMonitorInterval\b/s
    [_, hook] = String.split(js, "const MonitorInterval = {", parts: 2)
    [hook | _] = String.split(hook, "\n};", parts: 2)

    assert hook =~ "cympho-monitor-interval:"
    assert hook =~ "dataset.user"
    # A reconnect mounts the server on its default again, so the choice is restored then too.
    assert hook =~ ~r/reconnected\(\) \{\s+this\.restore\(\);/
    refute hook =~ "removeItem"
    refute hook =~ "clear("
  end

  describe "live updates" do
    defp operator_page(conn) do
      user_id = Plug.Conn.get_session(conn, :user_id)
      previous = Application.fetch_env(:cympho, :monitor_operator_ids)
      Application.put_env(:cympho, :monitor_operator_ids, [user_id])

      on_exit(fn ->
        case previous do
          {:ok, ids} -> Application.put_env(:cympho, :monitor_operator_ids, ids)
          :error -> Application.delete_env(:cympho, :monitor_operator_ids)
        end
      end)

      {:ok, view, _html} = live(conn, "/monitor")
      %{user_id: user_id, view: view}
    end

    test "a monitor_live message re-reads the sampler window for this company only",
         %{conn: conn} do
      # Test config disables the orchestrator, which reads every row as Off;
      # enable it before mount so a measured local worker reads Running.
      previous_orchestrator = Application.fetch_env(:cympho, :orchestrator)
      Application.put_env(:cympho, :orchestrator, enabled: true)

      on_exit(fn ->
        case previous_orchestrator do
          {:ok, value} -> Application.put_env(:cympho, :orchestrator, value)
          :error -> Application.delete_env(:cympho, :orchestrator)
        end
      end)

      %{view: view} = operator_page(conn)
      company_id = current_company_id()
      other_id = Ecto.UUID.generate()

      # A roster agent in this company, so the live row renders its size.
      Cympho.Repo.insert!(%Cympho.Agents.Agent{
        company_id: company_id,
        name: "LiveTick",
        role: :engineer,
        adapter: :process
      })

      agent_id =
        Cympho.Repo.get_by!(Cympho.Agents.Agent, company_id: company_id, name: "LiveTick").id

      # Force a roster refresh so @data.roster includes the new agent, then
      # snapshot its live rows before any sampler exists (No process).
      send(view.pid, :refresh)
      render(view)
      before_live = assigns_of(view).live
      assert Enum.any?(before_live.agents, &(&1.name == "LiveTick" and &1.status == :no_process))

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      sampler =
        start_supervised!(
          {Cympho.Monitor.Sampler,
           probe: fn ->
             %{
               at: now,
               ram: nil,
               disk: nil,
               load: nil,
               app_ram: 1,
               agents: %{{company_id, agent_id} => 50 * 1024 * 1024, {other_id, other_id} => 999},
               active: %{},
               runtimes: %{{company_id, agent_id} => :process},
               starting: %{}
             }
           end,
           live_probe: fn ->
             %{at: now, agents: %{}, active: %{}, runtimes: %{}, starting: %{}}
           end,
           every: 60_000,
           live_every: 60_000}
        )

      assert Process.whereis(Cympho.Monitor.Sampler) == sampler
      :sys.get_state(sampler)

      send(view.pid, {:monitor_live, now})
      html = render(view)

      assert Process.alive?(view.pid)
      live = assigns_of(view).live
      row = Enum.find(live.agents, &(&1.name == "LiveTick"))
      assert row.status == :running
      assert row.ram == 50 * 1024 * 1024
      assert Enum.map(row.points, & &1.value) == [50 * 1024 * 1024]
      assert html =~ "50 MiB"
      # The other company's agent never appears in this page's rows.
      refute Enum.any?(live.agents, &(&1.id == other_id))

      stop_supervised!(Cympho.Monitor.Sampler)
    end

    test "a monitor_live message rechecks access and denies a revoked user", %{conn: conn} do
      %{view: view, user_id: user_id} = operator_page(conn)

      Application.put_env(:cympho, :monitor_operator_ids, [Ecto.UUID.generate()])
      send(view.pid, {:monitor_live, DateTime.utc_now()})

      assert_redirect(view, "/")
      refute user_id == nil
    end
  end

  describe "the operator page" do
    setup %{conn: conn} do
      user_id = Plug.Conn.get_session(conn, :user_id)
      previous = Application.fetch_env(:cympho, :monitor_operator_ids)
      Application.put_env(:cympho, :monitor_operator_ids, [user_id])

      on_exit(fn ->
        case previous do
          {:ok, ids} -> Application.put_env(:cympho, :monitor_operator_ids, ids)
          :error -> Application.delete_env(:cympho, :monitor_operator_ids)
        end
      end)

      %{user_id: user_id}
    end

    defp assigns_of(view), do: :sys.get_state(view.pid).socket.assigns

    test "opens in the R3 frame with the shared mode switch, both views and the interval hook",
         %{conn: conn, user_id: user_id} do
      {:ok, view, html} = live(conn, "/monitor")

      assert_r3_page(main_doc(html), page: "monitor", h1: "Monitor", kind: :root)
      assert page_title(view) =~ "Monitor"

      assert has_element?(
               view,
               ~s(#monitor-mode[data-ui-mode-switch] [data-ui-mode-option="simple"])
             )

      assert has_element?(view, ~s(#monitor-mode [data-ui-mode-option="advanced"]))

      assert has_element?(
               view,
               ~s(.frame[phx-hook="MonitorInterval"][data-user="#{user_id}"][data-interval="minute"])
             )

      assert has_element?(view, ~s(#monitor-tab-agents[aria-pressed="true"]))
      assert has_element?(view, ~s(#monitor-tab-storage[aria-pressed="false"]))
    end

    test "the live list is in the main column and the server panel in aside, in both tabs", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/monitor")
      assert has_element?(view, ".mon-main .mon-live-card")
      assert has_element?(view, ".mon-main .mon-live-card #mon-live-h")
      assert has_element?(view, "aside.mon-side #monitor-server")
      assert has_element?(view, "aside.mon-side .mon-strip")

      view |> element("#monitor-tab-storage") |> render_click()
      assert has_element?(view, ".mon-main .mon-live-card")
      assert has_element?(view, "aside.mon-side #monitor-server")

      view |> element("#monitor-tab-agents") |> render_click()
      assert has_element?(view, ".mon-main .mon-live-card")
      assert has_element?(view, "aside.mon-side #monitor-server")
      # The list is never Advanced-only.
      assert render(view)
             |> Floki.parse_document!()
             |> Floki.find(".mon-live-card.ui-advanced-only") == []
    end

    test "with no samples yet the page still opens and cleanup stays closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assigns = assigns_of(view)
      assert assigns.data.current == nil
      assert assigns.data.stale?
      refute assigns.scanning?
      refute assigns.cleaning?
      assert has_element?(view, "#monitor-mode")
    end

    test "switches between agent RAM and storage and ignores unknown views", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      # A browser click sends the button's own value over phx-value-value.
      assert has_element?(view, ~s(#monitor-tab-agents[value="agents"][phx-value-value="agents"]))

      assert has_element?(
               view,
               ~s(#monitor-tab-storage[value="storage"][phx-value-value="storage"])
             )

      view |> element("#monitor-tab-storage") |> render_click()
      assert has_element?(view, ~s(#monitor-tab-storage[aria-pressed="true"]))
      assert has_element?(view, ~s(#monitor-tab-agents[aria-pressed="false"]))

      render_click(view, "tab", %{"value" => "secrets"})
      assert has_element?(view, ~s(#monitor-tab-storage[aria-pressed="true"]))

      view |> element("#monitor-tab-agents") |> render_click()
      assert has_element?(view, ~s(#monitor-tab-agents[aria-pressed="true"]))
    end

    test "remembers a valid interval for this user and keeps it on refresh", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      render_click(view, "interval", %{"value" => "hour"})
      assert_push_event(view, "monitor:interval", %{value: "hour"})
      assert has_element?(view, ~s(.frame[data-interval="hour"]))

      render_click(view, "interval", %{"value" => "week"})
      refute_push_event(view, "monitor:interval", %{})

      send(view.pid, :refresh)
      assert has_element?(view, ~s(.frame[data-interval="hour"]))
      assert assigns_of(view).interval == :hour
    end

    test "a company broadcast meant for other pages does not stop Monitor", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      send(view.pid, {:approval_created, %{}})
      assert render(view) =~ "Monitor"
      assert Process.alive?(view.pid)
    end

    test "a review that goes out of date closes with the reason on the next refresh",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      # No sampler runs here, so readings are delayed and the review cannot be confirmed.
      render_click(view, "review_cache")
      assert %{dialog: :cache} = assigns_of(view)

      send(view.pid, :refresh)
      assert render(view) =~ "Readings are out of date"
      assert %{dialog: nil, review: nil} = assigns_of(view)
    end

    test "keeps the signed-in session's version for cleanup", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      assert assigns_of(view).monitor_session_version == nil

      conn = Plug.Conn.put_session(conn, :session_version, 0)
      {:ok, view, _html} = live(conn, "/monitor")
      assert assigns_of(view).monitor_session_version == 0
    end

    test "a forged or replayed confirmation never starts a cleanup", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      render_click(view, "confirm", %{"review" => "forged", "path" => "/"})
      assert %{dialog: nil, cleaning?: false, receipt: nil} = assigns_of(view)

      render_click(view, "review_cache")
      assert %{dialog: :cache, review: token} = assigns_of(view)
      assert is_binary(token)

      render_click(view, "close")
      assert %{dialog: nil, review: nil} = assigns_of(view)

      render_click(view, "confirm", %{"review" => token})
      assert %{dialog: nil, cleaning?: false, receipt: nil} = assigns_of(view)
    end

    test "saved sessions wait for the acknowledgement and cancel returns to Claude Code",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      render_click(view, "review_sessions")
      assert %{dialog: :sessions, ack?: false, review: token} = assigns_of(view)

      render_click(view, "confirm", %{"review" => token})
      assert %{dialog: :sessions, cleaning?: false, review: ^token} = assigns_of(view)

      render_click(view, "ack")
      assert assigns_of(view).ack?

      render_click(view, "close")

      assert %{dialog: :manage, harness: :claude_code, review: nil, ack?: false} =
               assigns_of(view)
    end
  end
end
