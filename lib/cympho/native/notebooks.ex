defmodule Cympho.Native.Notebooks do
  @moduledoc """
  Reads and replaces native agent notebooks; the `update_notebook` tool
  (Requirements 11.2, 11.4).
  """

  import Ecto.Query

  alias Cympho.Native.{AgentNotebook, Broker}
  alias Cympho.Repo
  alias Cympho.Secrets.Redaction
  alias LangChain.Function

  @not_saved "Notebook could not be saved."
  @too_long "Notebook is limited to 100,000 characters; shorten the notes."

  @spec get_notes(binary(), binary(), String.t()) :: String.t()
  def get_notes(company_id, agent_id, "agent") do
    if owned?(company_id, agent_id) do
      body(
        from n in AgentNotebook,
          where: n.company_id == ^company_id and n.agent_id == ^agent_id,
          select: n.body
      )
    else
      ""
    end
  end

  def get_notes(company_id, _agent_id, "company") do
    body(
      from n in AgentNotebook,
        where: n.company_id == ^company_id and is_nil(n.agent_id),
        select: n.body
    )
  end

  def get_notes(_company_id, _agent_id, _mode), do: ""

  defp body(query), do: Repo.one(query) || ""

  @spec put_notes(binary(), binary(), String.t(), term(), [String.t()]) ::
          {:ok, AgentNotebook.t()} | {:error, String.t()}
  def put_notes(_company_id, _agent_id, _mode, notes, _secrets) when not is_binary(notes),
    do: {:error, "notes must be a string."}

  def put_notes(company_id, agent_id, mode, notes, secrets) do
    cond do
      String.length(notes) > 100_000 -> {:error, @too_long}
      mode not in ["agent", "company"] -> {:error, @not_saved}
      mode == "agent" and not owned?(company_id, agent_id) -> {:error, @not_saved}
      true -> upsert(company_id, agent_id, mode, Redaction.redact_term(notes, secrets))
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, @not_saved}
  end

  defp upsert(company_id, agent_id, mode, body) do
    {agent_id, target} =
      if mode == "agent",
        do: {agent_id, ~s|("company_id", "agent_id") WHERE agent_id IS NOT NULL|},
        else: {nil, ~s|("company_id") WHERE agent_id IS NULL|}

    %AgentNotebook{}
    |> AgentNotebook.changeset(%{company_id: company_id, agent_id: agent_id, body: body})
    |> Repo.insert(
      on_conflict: {:replace, [:body, :updated_at]},
      conflict_target: {:unsafe_fragment, target},
      returning: true
    )
    |> case do
      {:ok, notebook} -> {:ok, notebook}
      {:error, _changeset} -> {:error, @not_saved}
    end
  rescue
    _error in [Ecto.ConstraintError, Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, @not_saved}
  end

  @spec owned?(binary(), binary()) :: boolean()
  def owned?(company_id, agent_id) do
    Repo.exists?(
      from a in Cympho.Agents.Agent, where: a.id == ^agent_id and a.company_id == ^company_id
    )
  end

  @spec tool(String.t()) :: Function.t()
  def tool(server_id) do
    Function.new!(%{
      name: "update_notebook",
      description:
        "Replace your long-term notebook with these notes. Keep lessons that help on future issues. The notebook is shown to you at the start of every run.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{"notes" => %{"type" => "string"}},
        "required" => ["notes"]
      },
      async: true,
      function: fn args, _context ->
        Broker.with_run(server_id, fn run ->
          case put_notes(
                 run.company_id,
                 run.agent_id,
                 run.options.notebook,
                 args["notes"],
                 run.secrets
               ) do
            {:ok, _} -> {:ok, "Notebook saved."}
            {:error, message} -> {:error, message}
          end
        end)
      end
    })
  end
end
