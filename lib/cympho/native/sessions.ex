defmodule Cympho.Native.Sessions do
  @moduledoc """
  `Sagents.AgentPersistence` on `native_agent_sessions`: saves and restores the
  sagents conversation of one agent on one issue in one company.
  """

  @behaviour Sagents.AgentPersistence

  require Logger
  import Ecto.Query

  alias Cympho.Repo
  alias Cympho.Native.{Broker, NativeAgentSession, Run}
  alias Cympho.Secrets.Redaction

  @max_bytes 16_777_216

  @spec scope(Run.t()) :: map()
  def scope(%Run{} = run) do
    %{
      server_id: Run.server_id(run),
      company_id: run.company_id,
      agent_id: run.agent_id,
      issue_id: run.issue_id,
      provider: run.provider,
      model: run.model,
      fingerprint: Run.replay_fingerprint(run)
    }
  end

  @spec delete(binary(), binary(), binary()) :: :ok
  def delete(c, a, i) do
    Repo.delete_all(
      from s in NativeAgentSession,
        where: s.company_id == ^c and s.agent_id == ^a and s.issue_id == ^i
    )

    :ok
  end

  @impl true
  def persist_state(nil, _state_data, _context), do: :ok

  def persist_state(scope, state_data, _context) do
    case Broker.active(scope.server_id) do
      {:ok, run} -> save(scope, run, state_data)
      _ -> :ok
    end
  end

  defp save(scope, run, state_data) do
    json = Jason.encode!(state_data)
    size = byte_size(json)

    cond do
      # Redaction also matches the JSON-escaped form of a secret (quotes, backslashes).
      Redaction.redact(json, run.secrets) != json ->
        refuse(scope, run)

        Logger.warning("native session not saved: it contains a secret",
          component: "native_agent",
          company_id: scope.company_id,
          agent_id: scope.agent_id,
          issue_id: scope.issue_id
        )

        :ok

      size > @max_bytes ->
        refuse(scope, run)

        Logger.warning("native session too large to save",
          component: "native_agent",
          company_id: scope.company_id,
          agent_id: scope.agent_id,
          issue_id: scope.issue_id,
          bytes: size
        )

        :ok

      true ->
        attrs = %{
          company_id: scope.company_id,
          agent_id: scope.agent_id,
          issue_id: scope.issue_id,
          state_data: state_data,
          state_version: state_data["version"],
          state_bytes: size,
          provider: scope.provider,
          model: scope.model,
          fingerprint: scope.fingerprint
        }

        %NativeAgentSession{}
        |> NativeAgentSession.changeset(attrs)
        |> Repo.insert(
          on_conflict:
            {:replace,
             [
               :provider,
               :model,
               :fingerprint,
               :state_data,
               :state_version,
               :state_bytes,
               :updated_at
             ]},
          conflict_target: [:company_id, :agent_id, :issue_id]
        )
        |> case do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp refuse(scope, run) do
    delete(scope.company_id, scope.agent_id, scope.issue_id)
    Broker.mark_stale(scope.server_id, run.owner)
  end

  @impl true
  def load_state(nil, _context), do: {:error, :not_found}

  def load_state(scope, _context) do
    row =
      Repo.one(
        from s in NativeAgentSession,
          where:
            s.company_id == ^scope.company_id and s.agent_id == ^scope.agent_id and
              s.issue_id == ^scope.issue_id
      )

    cond do
      is_nil(row) ->
        {:error, :not_found}

      row.provider != scope.provider or row.model != scope.model or
          row.fingerprint != scope.fingerprint ->
        delete(scope.company_id, scope.agent_id, scope.issue_id)
        {:error, :not_found}

      true ->
        {:ok, row.state_data}
    end
  end
end
