defmodule Cympho.Monitor.AccessTest.GatedView do
  # Test-only stand-in for MonitorLive: the /monitor session's on_mount chain
  # in front of callbacks that report to the test process when they run.
  use Phoenix.LiveView

  on_mount {CymphoWeb.UserAuth, :default}
  on_mount {CymphoWeb.UserAuth, :require_company}
  on_mount CymphoWeb.MonitorAccess

  def mount(_params, %{"test" => test}, socket) do
    send(test, :mounted)
    {:ok, assign(socket, :test, test)}
  end

  def render(assigns), do: ~H"<p>readings</p>"

  def handle_event("scan", _params, socket) do
    test = socket.assigns.test

    {:noreply,
     start_async(socket, :scan, fn ->
       send(test, {:scanning, self()})

       receive do
         :go -> :done
       end
     end)}
  end

  def handle_event("ping", _params, socket), do: ran(socket, :event)
  def handle_info(:tick, socket), do: ran(socket, :info)
  def handle_async(:scan, _result, socket), do: ran(socket, :async)

  defp ran(socket, kind) do
    send(socket.assigns.test, {:ran, kind})
    {:noreply, socket}
  end
end

defmodule Cympho.Monitor.AccessTest do
  # Mutates the global :monitor_operator_ids and CYMPHO_MONITOR_OPERATOR_IDS.
  use Cympho.DataCase, async: false

  import Phoenix.LiveViewTest

  @moduletag :capture_log

  alias Cympho.Companies
  alias Cympho.Monitor.Access
  alias Cympho.Monitor.AccessTest.GatedView

  @endpoint CymphoWeb.Endpoint

  setup do
    previous = Application.fetch_env(:cympho, :monitor_operator_ids)
    Application.delete_env(:cympho, :monitor_operator_ids)

    on_exit(fn ->
      case previous do
        {:ok, ids} -> Application.put_env(:cympho, :monitor_operator_ids, ids)
        :error -> Application.delete_env(:cympho, :monitor_operator_ids)
      end
    end)

    :ok
  end

  defp operators(ids), do: Application.put_env(:cympho, :monitor_operator_ids, ids)

  defp user! do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Cympho.Users.create_user(%{
        email: "monitor-access-#{unique}@example.com",
        name: "Monitor Access #{unique}",
        password: "password1234"
      })

    user
  end

  defp company! do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Monitor Access #{unique}",
        slug: "monitor-access-#{unique}"
      })

    company
  end

  defp member!(user, company, role) do
    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: role})

    :ok
  end

  describe "operator?/1 and enabled?/0" do
    test "nobody is an operator while no ids are configured, whatever their role" do
      id = Ecto.UUID.generate()

      refute Access.enabled?()
      refute Access.operator?(%{id: id, role: :owner})

      operators([])
      refute Access.enabled?()
      refute Access.operator?(%{id: id, role: "owner"})
    end

    test "only a listed id is an operator" do
      id = Ecto.UUID.generate()
      operators([id])

      assert Access.enabled?()
      assert Access.operator?(%{id: id})
      refute Access.operator?(%{id: Ecto.UUID.generate(), role: :owner})
      refute Access.operator?(%{id: String.upcase(id)})
      refute Access.operator?(%{id: nil})
      refute Access.operator?(nil)
      refute Access.operator?(%{})
    end

    test "a malformed list turns Monitor off for everyone" do
      id = Ecto.UUID.generate()

      for bad <- [[id, "not-a-uuid"], [id, String.upcase(Ecto.UUID.generate())], [id, nil], id] do
        operators(bad)
        refute Access.enabled?(), "enabled with #{inspect(bad)}"
        refute Access.operator?(%{id: id}), "operator with #{inspect(bad)}"
      end
    end
  end

  describe "allowed?/2" do
    test "needs both an operator id and a fresh membership of the company" do
      operator = user!()
      owner = user!()
      company = company!()
      other = company!()
      member!(operator, company, "viewer")
      member!(owner, company, "owner")
      operators([operator.id])

      assert Access.allowed?(operator, company.id)
      refute Access.allowed?(operator, other.id)
      refute Access.allowed?(owner, company.id)
      refute Access.allowed?(operator, "not-a-uuid")
      refute Access.allowed?(operator, nil)
      refute Access.allowed?(nil, company.id)

      Companies.get_membership(operator.id, company.id) |> Companies.delete_membership()
      refute Access.allowed?(operator, company.id)
    end

    test "a member is not let in once the operator list no longer names them" do
      operator = user!()
      company = company!()
      member!(operator, company, "owner")
      operators([operator.id])
      assert Access.allowed?(operator, company.id)

      operators([Ecto.UUID.generate()])
      refute Access.allowed?(operator, company.id)
    end
  end

  describe "CymphoWeb.MonitorAccess" do
    setup do
      user = user!()
      company = company!()
      member!(user, company, "owner")
      %{user: user, company: company}
    end

    defp open(user, company) do
      session = %{
        "user_id" => user.id,
        "company_id" => company.id,
        "session_version" => 0,
        "test" => self()
      }

      live_isolated(Phoenix.ConnTest.build_conn(), GatedView, session: session)
    end

    test "a company owner who is not an operator never reaches the page", ctx do
      assert {:error, {:redirect, %{to: "/"}}} = open(ctx.user, ctx.company)

      operators([Ecto.UUID.generate()])
      assert {:error, {:redirect, %{to: "/"}}} = open(ctx.user, ctx.company)
      refute_received :mounted
    end

    test "an operator member gets every callback", ctx do
      operators([ctx.user.id])
      assert {:ok, view, html} = open(ctx.user, ctx.company)
      assert html =~ "readings"

      render_click(view, "ping")
      send(view.pid, :tick)
      render_click(view, "scan")
      assert_receive {:scanning, task}
      send(task, :go)

      assert_receive {:ran, :event}
      assert_receive {:ran, :info}
      assert_receive {:ran, :async}
    end

    test "an event stops once the operator is no longer listed", ctx do
      operators([ctx.user.id])
      {:ok, view, _html} = open(ctx.user, ctx.company)

      operators([Ecto.UUID.generate()])
      assert {:error, {:redirect, %{to: "/"}}} = render_click(view, "ping")
      refute_received {:ran, :event}
    end

    test "a message stops once the membership is gone", ctx do
      operators([ctx.user.id])
      {:ok, view, _html} = open(ctx.user, ctx.company)

      Companies.get_membership(ctx.user.id, ctx.company.id) |> Companies.delete_membership()
      send(view.pid, :tick)
      assert_redirect(view, "/")
      refute_received {:ran, :info}
    end

    test "an async result is dropped once the session is revoked", ctx do
      operators([ctx.user.id])
      {:ok, view, _html} = open(ctx.user, ctx.company)

      render_click(view, "scan")
      assert_receive {:scanning, task}
      {:ok, _} = Cympho.Users.revoke_sessions(ctx.user)
      send(task, :go)

      assert_redirect(view, "/")
      refute_received {:ran, :async}
    end
  end

  describe "CYMPHO_MONITOR_OPERATOR_IDS in config/runtime.exs" do
    setup do
      previous = System.get_env("CYMPHO_MONITOR_OPERATOR_IDS")

      on_exit(fn ->
        if previous,
          do: System.put_env("CYMPHO_MONITOR_OPERATOR_IDS", previous),
          else: System.delete_env("CYMPHO_MONITOR_OPERATOR_IDS")
      end)
    end

    defp configured_ids(value) do
      if value,
        do: System.put_env("CYMPHO_MONITOR_OPERATOR_IDS", value),
        else: System.delete_env("CYMPHO_MONITOR_OPERATOR_IDS")

      "config/runtime.exs"
      |> Config.Reader.read!(env: :test)
      |> get_in([:cympho, :monitor_operator_ids])
    end

    test "parses canonical ids, comma separated, and is empty when unset or blank" do
      a = Ecto.UUID.generate()
      b = Ecto.UUID.generate()

      assert configured_ids(nil) == []
      assert configured_ids("") == []
      assert configured_ids(" , ") == []
      assert configured_ids(" #{a} ,#{String.upcase(b)},#{a}") == [a, b]
    end

    test "refuses anything that is not a user id" do
      for value <- ["owner", "#{Ecto.UUID.generate()},admin", "#{Ecto.UUID.generate()}x"] do
        assert_raise RuntimeError, ~r/CYMPHO_MONITOR_OPERATOR_IDS/, fn ->
          configured_ids(value)
        end
      end
    end
  end
end
