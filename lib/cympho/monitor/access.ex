defmodule Cympho.Monitor.Access do
  @moduledoc """
  Who may use Monitor: server operators only.

  Monitor reads the host's memory and disk and can remove saved files, so no
  company role grants it, not even owner. An operator is a user whose id is in
  `CYMPHO_MONITOR_OPERATOR_IDS` (`config/runtime.exs` parses it into
  `:monitor_operator_ids`), and they still see only a company they belong to.
  An unset, empty or malformed list turns Monitor off for everyone.
  """

  alias Cympho.Companies

  @doc "True when at least one operator is configured and the list is valid."
  def enabled?, do: operator_ids() != []

  @doc "True when the user's id is a configured operator id."
  def operator?(%{id: id}) when is_binary(id), do: id in operator_ids()
  def operator?(_user), do: false

  @doc """
  True when the user is an operator and, read fresh from the database, a member
  of the company. Call it before every Monitor read or change.
  """
  def allowed?(user, company_id) when is_binary(company_id) do
    operator?(user) and canonical?(company_id) and
      Companies.get_membership(user.id, company_id) != nil
  end

  def allowed?(_user, _company_id), do: false

  defp operator_ids do
    case Application.get_env(:cympho, :monitor_operator_ids, []) do
      [_ | _] = ids -> if Enum.all?(ids, &canonical?/1), do: ids, else: []
      _ -> []
    end
  end

  defp canonical?(id) when is_binary(id), do: Ecto.UUID.cast(id) == {:ok, id}
  defp canonical?(_id), do: false
end
