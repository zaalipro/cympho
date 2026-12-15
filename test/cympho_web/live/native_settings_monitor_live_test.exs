defmodule CymphoWeb.NativeSettingsMonitorLiveTest do
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest

  alias Cympho.{Agents, Companies, Issues, Monitor, Repo, RuntimeProfiles}
  alias Cympho.Native.Todos
  alias CymphoWeb.MonitorLive.{Files, Readings}

  @names ~w(timeout_sec command_timeout_sec command_output_chars provider_retries idle_release_sec keep_recent_messages debug_log)
  @saved "Native defaults saved. They apply to every Native agent's next run."
  @invalid "Validation failed: timeout_sec must be between 60 and 3600."
  @valid "Native defaults are valid."
  @provider "Native agent needs a model, and an endpoint for OpenAI-compatible, in How it runs."
  @now ~U[2026-12-14 12:00:00Z]

  defp native_agent(company, extra \\ %{}) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      Agents.create_agent(
        Map.merge(
          %{
            company_id: company.id,
            name: "Native Monitor #{n}",
            role: :product_manager,
            status: :idle,
            adapter: :native,
            config: RuntimeProfiles.config("native-claude-sonnet"),
            runtime_config: %{"profile_id" => "native-claude-sonnet"}
          },
          extra
        )
      )

    agent
  end

  defp doc(html) when is_binary(html), do: Floki.parse_document!(html)
  defp doc(view), do: view |> render() |> doc()

  defp text(html), do: html |> doc() |> Floki.text()

  defp input_names(d) do
    d
    |> Floki.attribute("form#adapter-config input", "name")
    |> Enum.filter(&String.starts_with?(&1, "config["))
    |> Enum.uniq()
  end

  defp value(d, key) do
    d
    |> Floki.attribute(~s(form#adapter-config input[name="config[#{key}]"]), "value")
    |> List.last()
  end

  defp stored(company), do: Repo.reload!(company).native_defaults

  describe "Settings > Adapters > Native agent" do
    test "seven fields, partial override saves and blank removal", %{
      conn: conn,
      current_company: company
    } do
      agent = native_agent(company)
      {:ok, view, _html} = live(conn, "/settings/adapters/native")

      assert input_names(doc(view)) |> Enum.sort() ==
               Enum.sort(Enum.map(@names, &"config[#{&1}]"))

      html = render_submit(view, "save_config", %{"config" => %{"timeout_sec" => "1800"}})
      assert text(html) =~ @saved
      assert stored(company) == %{"timeout_sec" => 1800}

      render_submit(view, "save_config", %{"config" => %{"provider_retries" => "3"}})
      assert stored(company) == %{"timeout_sec" => 1800, "provider_retries" => 3}

      html = render_submit(view, "save_config", %{"config" => %{"timeout_sec" => ""}})
      assert text(html) =~ @saved
      assert stored(company) == %{"provider_retries" => 3}
      assert value(doc(html), "timeout_sec") == "3600"

      assert Repo.reload!(agent).config == agent.config
    end

    test "a stored command limit stays with a smaller run limit", %{
      conn: conn,
      current_company: company
    } do
      {:ok, company} = Companies.update_native_defaults(company, %{"command_timeout_sec" => 100})
      {:ok, view, _html} = live(conn, "/settings/adapters/native")

      html = render_submit(view, "save_config", %{"config" => %{"timeout_sec" => "120"}})
      assert text(html) =~ @saved
      assert stored(company) == %{"command_timeout_sec" => 100, "timeout_sec" => 120}
    end

    test "the page works in a company with zero Native agents", %{
      conn: conn,
      current_company: company
    } do
      assert Agents.list_agents_by_adapter(:native, company.id) == []
      {:ok, view, _html} = live(conn, "/settings/adapters/native")
      assert length(input_names(doc(view))) == 7

      html = render_submit(view, "save_config", %{"config" => %{"timeout_sec" => "1800"}})
      assert text(html) =~ @saved
      assert stored(company) == %{"timeout_sec" => 1800}
    end

    test "invalid drafts show the validation text and both checks follow the draft", %{
      conn: conn,
      current_company: company
    } do
      agent = native_agent(company)
      {:ok, view, _html} = live(conn, "/settings/adapters/native")

      html = render_change(view, "validate_config", %{"config" => %{"timeout_sec" => "30"}})
      assert text(html) =~ "timeout_sec must be between 60 and 3600."
      refute text(html) =~ @provider

      assert text(render_click(view, "test_health")) =~ @invalid
      assert text(render_click(view, "send_test_heartbeat")) =~ @invalid

      render_change(view, "validate_config", %{"config" => %{"timeout_sec" => "1800"}})
      assert text(render_click(view, "test_health")) =~ @valid
      assert text(render_click(view, "send_test_heartbeat")) =~ @valid

      before = stored(company)

      html =
        render_submit(view, "save_config", %{
          "config" => %{"timeout_sec" => "30", "provider_retries" => "4"}
        })

      d = doc(html)
      assert Floki.text(d) =~ @invalid
      assert stored(company) == before
      assert length(input_names(d)) == 7
      assert value(d, "timeout_sec") == "30"
      assert value(d, "provider_retries") == "4"
      assert value(d, "command_timeout_sec") == "600"
      assert value(d, "command_output_chars") == "30000"
      assert value(d, "idle_release_sec") == "300"
      assert value(d, "keep_recent_messages") == "6"
      assert Floki.find(d, ~s(form#adapter-config input[name="config[debug_log]"][checked])) == []

      assert Repo.reload!(agent).config == agent.config
    end
  end

  describe "Monitor" do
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

      :ok
    end

    defp row_of(agent), do: Map.take(agent, [:id, :name, :adapter, :created_by_agent_id])

    defp sample(seconds_ago, agents, runtimes) do
      %{
        at: DateTime.add(@now, -seconds_ago, :second),
        ram: nil,
        disk: nil,
        app_ram: nil,
        agents: agents,
        active: %{},
        runtimes: runtimes
      }
    end

    defp reading_row(html, name) do
      html
      |> doc()
      |> Floki.find(".mon-arow")
      |> Enum.find(&(Floki.text(Floki.find(&1, ".mon-person b")) == name))
      |> Floki.text()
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

    defp storage_html(data, inv, group) do
      render_component(&Files.storage/1,
        data: data,
        inventory: inv,
        storage: Monitor.storage_rows(data, inv),
        group: group
      )
    end

    defp file_cells(html, name) do
      html
      |> doc()
      |> Floki.find("table.mon-file-agents tbody tr")
      |> Enum.find(&(Floki.text(Floki.find(&1, ".mon-name b")) == name))
      |> Floki.find("td")
      |> Enum.map(&Floki.text/1)
    end

    test "the page opens and Native rows read Inside Cympho", %{
      conn: conn,
      current_company: company
    } do
      agent = native_agent(company)
      assert {:ok, _view, _html} = live(conn, "/monitor")

      data = Monitor.build([row_of(agent)], %{current: nil, history: []}, true, @now)

      row =
        reading_row(
          render_component(&Readings.agents/1, data: data, interval: :minute),
          agent.name
        )

      assert row =~ "Inside Cympho"
      assert row =~ "per-agent memory not measured"

      local = sample(120, %{agent.id => 4 * 1024 * 1024}, %{agent.id => :claude_code})
      current = sample(5, %{}, %{})
      data = Monitor.build([row_of(agent)], %{current: current, history: [local]}, true, @now)

      row =
        reading_row(
          render_component(&Readings.agents/1, data: data, interval: :minute),
          agent.name
        )

      assert row =~ "Inside Cympho now"

      ram = 512 * 1024 * 1024
      current = sample(5, %{agent.id => ram}, %{agent.id => :claude_code})
      data = Monitor.build([row_of(agent)], %{current: current, history: []}, true, @now)

      row =
        reading_row(
          render_component(&Readings.agents/1, data: data, interval: :minute),
          agent.name
        )

      assert row =~ Readings.size(ram)
      refute row =~ "Inside Cympho"
    end

    test "Native file rows and the Native harness row", %{current_company: company} do
      agent = native_agent(company)
      data = Monitor.build([row_of(agent)], %{current: nil, history: []}, true, @now)

      cases = [
        inventory(%{workspace_bytes: 0, harness_bytes: 0, by_agent: %{}}),
        inventory(%{by_agent: %{agent.id => %{workspace_bytes: 4096, harness_bytes: 0}}}),
        inventory(%{workspace_bytes: nil, harness_bytes: nil, harness_status: :unavailable})
      ]

      [zero, workspace, unknown] = Enum.map(cases, &storage_html(data, &1, :agent))

      assert [cell] = file_cells(zero, agent.name)
      assert cell =~ "Inside Cympho" and cell =~ "no files yet"

      assert [_ws, "None", _total] = file_cells(workspace, agent.name)

      assert [cell] = file_cells(unknown, agent.name)
      assert cell =~ "Inside Cympho" and cell =~ "local files not measured"

      {:ok, child} =
        Agents.create_agent(%{
          company_id: company.id,
          name: "Native Child #{System.unique_integer([:positive])}",
          role: :engineer,
          status: :idle,
          adapter: :claude_code,
          created_by_agent_id: agent.id
        })

      tree =
        Monitor.build([row_of(agent), row_of(child)], %{current: nil, history: []}, true, @now)

      measured =
        storage_html(
          tree,
          inventory(%{by_agent: %{child.id => %{workspace_bytes: 0, harness_bytes: 2048}}}),
          :agent
        )

      assert [_ws, harness, _total] = file_cells(measured, agent.name)
      assert harness != "None" and harness =~ "KiB"

      for html <- [zero, workspace, unknown, measured] do
        row = Enum.join(file_cells(html, agent.name), " ")
        refute row =~ "+ remote not measured"
        refute row =~ "Remote"
      end

      harness_row =
        storage_html(data, hd(cases), :harness)
        |> doc()
        |> Floki.find(~s(tr[data-status="in_process"] td.mon-file-sess))
        |> Floki.text()

      assert harness_row =~ "Inside Cympho"
      assert harness_row =~ "no harness files on this server"
    end
  end

  describe "the native-todos document" do
    defp card(view) do
      d = doc(view)
      {Floki.find(d, "#native-todos"), Floki.find(d, ".ui-advanced-only #native-todos")}
    end

    test "the card follows publishes live and stays visible in Simple mode", %{
      conn: conn,
      current_company: company
    } do
      {:ok, issue} =
        Issues.create_issue(%{
          company_id: company.id,
          title: "Native todos",
          status: :backlog,
          priority: :high
        })

      {:ok, other} =
        Issues.create_issue(%{
          company_id: company.id,
          title: "Other todos",
          status: :backlog,
          priority: :high
        })

      {:ok, view, _html} = live(conn, "/issues/#{issue.id}")
      assert {[], []} = card(view)

      assert {:ok, _} = Todos.publish(issue.id, [%{content: "Plan", status: :pending}], [])

      wait_until(
        fn ->
          assert {[found], []} = card(view)
          assert Floki.text(found) =~ "To-do (Native agent)"
          assert Floki.text(found) =~ "- [ ] Plan"
        end,
        1_000
      )

      render_click(view, "show_document_revisions", %{"document_key" => "native-todos"})
      selected = :sys.get_state(view.pid).socket.assigns.selected_document
      assert selected.key == "native-todos"

      # The other issue's publish reaches this LiveView (same company) and must change nothing.
      assert {:ok, _} = Todos.publish(other.id, [%{content: "Other", status: :pending}], [])
      _ = render(view)
      Process.sleep(100)
      {[pending], []} = card(view)
      assert Floki.text(pending) =~ "- [ ] Plan"
      refute Floki.text(pending) =~ "Other"
      assert :sys.get_state(view.pid).socket.assigns.selected_document == selected

      assert {:ok, body} = Todos.publish(issue.id, [%{content: "Plan", status: :completed}], [])

      wait_until(
        fn ->
          assert {[found], []} = card(view)
          assert Floki.text(found) =~ "- [x] Plan"
          assert :sys.get_state(view.pid).socket.assigns.selected_document.body == body
        end,
        1_000
      )

      {[found], []} = card(view)
      refute Floki.text(found) =~ "Other"

      page = conn |> get("/issues/#{issue.id}") |> html_response(200)
      assert page =~ ~s(data-ui-mode="simple")
      d = doc(page)
      assert [found] = Floki.find(d, "#native-todos")
      assert Floki.find(d, ".ui-advanced-only #native-todos") == []
      assert Floki.text(found) =~ "- [x] Plan"
    end
  end
end
