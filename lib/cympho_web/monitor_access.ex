defmodule CymphoWeb.MonitorAccess do
  @moduledoc """
  The gate of the `/monitor` live session, after `UserAuth` `:default` and
  `:require_company`.

  Only a server operator who belongs to the current company
  (`Cympho.Monitor.Access.allowed?/2`) gets in, before the view's own `mount`
  reads anything. Every later callback (params, events, messages and
  `start_async` results) checks again, fresh from the database and against the
  signed-in session's version, so a removed operator, a lost membership or a
  revoked session stops the page at its next step. Anyone else is sent home
  without a word about Monitor.
  """

  require Logger

  import Phoenix.LiveView, only: [attach_hook: 4, redirect: 2]

  alias Cympho.Monitor.Access
  alias Cympho.Users

  def on_mount(:default, _params, session, socket) do
    version = session["session_version"]

    if allowed?(socket, version) do
      {:cont, attach_rechecks(socket, version)}
    else
      Logger.warning("monitor access denied",
        component: "monitor",
        company_id: company_id(socket)
      )

      {:halt, redirect(socket, to: "/")}
    end
  end

  defp attach_rechecks(socket, version) do
    socket
    |> attach_hook(:monitor_operator, :handle_event, fn _, _, s -> recheck(s, version) end)
    |> attach_hook(:monitor_operator, :handle_info, fn _, s -> recheck(s, version) end)
    |> attach_hook(:monitor_operator, :handle_async, fn _, _, s -> recheck(s, version) end)
    |> attach_params_recheck(version)
  end

  # Only a view mounted by the router can carry a :handle_params hook; the
  # /monitor route always is (isolated test views are not).
  defp attach_params_recheck(%{router: nil} = socket, _version), do: socket

  defp attach_params_recheck(socket, version),
    do:
      attach_hook(socket, :monitor_operator, :handle_params, fn _, _, s -> recheck(s, version) end)

  defp recheck(socket, version) do
    if allowed?(socket, version),
      do: {:cont, socket},
      else: {:halt, redirect(socket, to: "/")}
  end

  defp allowed?(socket, version) do
    with %{id: user_id} <- socket.assigns[:current_user],
         %{id: company_id} <- socket.assigns[:current_company],
         {:ok, user} <- Users.get_user(user_id),
         true <- Users.session_version_valid?(version, user) do
      Access.allowed?(user, company_id)
    else
      _ -> false
    end
  end

  defp company_id(socket) do
    case socket.assigns[:current_company] do
      %{id: id} -> id
      _ -> nil
    end
  end
end
