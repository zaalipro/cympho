defmodule Cympho.Monitor.Storage do
  @moduledoc """
  Operator storage inventory for one company, and reviewed cleanup of its
  retained Claude Code files.

  `scan/1` measures the running application's files, the company's managed
  issue checkouts (grouped by current assignee; unassigned ones count only in
  the total) and its retained Claude Code homes. A store that cannot be
  measured is `nil`, never 0. `homes` lists the homes whose agent and issue
  still belong to the company; `eligible` keeps those with no pending, queued
  or running run, no orchestrator and no registered worker.

  `clean/5` acts only on an inventory scanned here for the same company in the
  last 120 seconds. It rechecks operator access, the session version and fresh
  membership, then rescans: a reviewed home is cleaned only if it is still
  eligible with the same fingerprint, and homes found after the review are
  never added. Just before each home's files go, under the home's scope lock,
  the issue row is locked (`FOR UPDATE NOWAIT`) and access, review age, owner
  and runs are checked again. That lock holds off a new run of the issue (its
  insert must key-share lock the issue) until the removal has finished.

  The receipt's `count` is the sessions (each with its subagent files) or cache
  files removed, `bytes` their sizes, `unknown` the homes whose removal stopped
  without a result (some of their files may be gone; the rest is then left),
  and `skipped` the other reviewed homes left whole or in part.

  Once checked, the cleanup runs in a task under `Cympho.TaskSupervisor` that
  is not linked to the caller, so a caller that goes away (a closed page) loses
  only the reply: the cleanup still checks each home, then logs and records its
  receipt.

  The last 10 receipts per company stay in this process's memory, read back
  through `scan/1` for operators. They are not tenant activity.
  """

  use Agent

  import Ecto.Query
  require Logger

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Monitor.{Access, Home, Size}
  alias Cympho.{AdapterSessions, Orchestrator, Repo, Users, Workspace}

  @ttl_seconds 120
  @log_size 10
  @kinds [:cache, :sessions]
  @busy_statuses ~w(pending queued running)

  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @spec scan(term()) :: {:ok, map()} | {:error, :unavailable}
  def scan(company_id) do
    case Ecto.UUID.cast(company_id) do
      {:ok, company_id} -> {:ok, inventory(company_id)}
      :error -> {:error, :unavailable}
    end
  end

  @spec clean(term(), term(), term(), term(), term()) :: {:ok, map()} | {:error, atom()}
  def clean(user, company_id, inventory, adapter, kind) do
    with {:ok, company_id} <- cast(company_id),
         :ok <- authorize(user, company_id),
         :ok <- supported(adapter, kind),
         {:ok, reviewed} <- reviewed(inventory, company_id, kind) do
      task =
        Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn ->
          confirmed(user, company_id, inventory.at, reviewed, kind)
        end)

      case Task.yield(task, :infinity) do
        {:ok, result} -> result
        {:exit, _reason} -> {:error, :unknown}
      end
    end
  end

  # Runs to the end even without its caller; a crash part-way is logged as unknown.
  defp confirmed(user, company_id, at, reviewed, kind) do
    {agent_ids, issues} = company(company_id)

    with {:ok, _entries, _verified, eligible} <- homes(company_id, agent_ids, issue_ids(issues)) do
      targets = Enum.filter(eligible, &(MapSet.member?(reviewed, key(&1)) and has?(&1, kind)))

      # Lost access or an expired review stops the rest, and so does an unknown
      # outcome: that removal may still hold the cleanup lock.
      outcomes =
        Enum.reduce_while(targets, [], fn entry, outcomes ->
          outcome = remove(company_id, entry, kind, guard(user, company_id, at, entry))
          halt? = match?({:error, reason} when reason in [:forbidden, :stale, :unknown], outcome)
          {if(halt?, do: :halt, else: :cont), [outcome | outcomes]}
        end)

      receipt = receipt(kind, MapSet.size(reviewed), outcomes)

      Logger.info("monitor storage cleanup",
        component: "monitor",
        company_id: company_id,
        user_id: Map.get(user, :id),
        kind: kind,
        count: receipt.count,
        bytes: receipt.bytes,
        skipped: receipt.skipped,
        unknown: receipt.unknown
      )

      record(company_id, receipt)
      {:ok, receipt}
    end
  rescue
    _error -> stopped(user, company_id, kind)
  catch
    :exit, _reason -> stopped(user, company_id, kind)
  end

  defp stopped(user, company_id, kind) do
    Logger.warning("monitor storage cleanup stopped, outcome unknown",
      component: "monitor",
      company_id: company_id,
      user_id: Map.get(user, :id),
      kind: kind
    )

    {:error, :unknown}
  end

  @doc false
  # Per-home outcomes of `reviewed` homes: `{:ok, removed}` or `{:error, reason}`.
  def receipt(kind, reviewed, outcomes) do
    removed = for {:ok, result} <- outcomes, do: result
    unknown = Enum.count(outcomes, &(&1 == {:error, :unknown}))

    %{
      at: now(),
      kind: kind,
      harness: :claude_code,
      count: Enum.sum_by(removed, & &1.count),
      bytes: Enum.sum_by(removed, & &1.bytes),
      skipped: reviewed - Enum.count(removed, &(&1.skipped == 0)) - unknown,
      unknown: unknown
    }
  end

  defp inventory(company_id) do
    at = now()
    {agent_ids, issues} = company(company_id)
    {workspace_bytes, workspace_by} = workspaces(issues)

    {status, harness_bytes, homes, eligible} =
      case homes(company_id, agent_ids, issue_ids(issues)) do
        {:ok, entries, verified, eligible} ->
          {:ok, Enum.sum_by(entries, & &1.bytes), verified, eligible}

        {:error, :unavailable} ->
          {:unavailable, nil, [], []}
      end

    harness_by = Enum.group_by(homes, & &1.agent_id, & &1.bytes)

    by_agent =
      Map.new(agent_ids, fn id ->
        {id,
         %{
           workspace_bytes: workspace_by && Map.get(workspace_by, id, 0),
           harness_bytes: if(status == :ok, do: Enum.sum(Map.get(harness_by, id, [])))
         }}
      end)

    %{
      company_id: company_id,
      at: at,
      app_bytes: app_bytes(),
      workspace_bytes: workspace_bytes,
      harness_bytes: harness_bytes,
      by_agent: by_agent,
      homes: homes,
      eligible: eligible,
      harness_status: status,
      log: log(company_id)
    }
  end

  defp company(company_id) do
    agent_ids =
      from(a in Cympho.Agents.Agent, where: a.company_id == ^company_id, select: a.id)
      |> Repo.all()
      |> MapSet.new()

    issues =
      Repo.all(from i in Issue, where: i.company_id == ^company_id, select: {i.id, i.assignee_id})

    {agent_ids, issues}
  end

  defp issue_ids(issues), do: MapSet.new(issues, &elem(&1, 0))

  # Only `issue-<id>` checkouts of this company's issues under the managed
  # root, in one walk; a missing or linked root is unknown, a missing checkout
  # is none. One entry budget covers all checkouts, so a company with many
  # large ones reads as unknown rather than taking long.
  defp workspaces(issues) do
    case Size.checkouts(Workspace.workspace_root(), Enum.map(issues, &elem(&1, 0))) do
      {:ok, sizes} ->
        issues
        |> Enum.zip(sizes)
        |> Enum.reduce({0, %{}}, fn {{_issue_id, assignee_id}, bytes}, {total, by} ->
          by = if assignee_id, do: Map.update(by, assignee_id, bytes, &add(&1, bytes)), else: by
          {add(total, bytes), by}
        end)

      :error ->
        {nil, nil}
    end
  end

  # The release (or, outside a release, this application's build directory),
  # leaving out workspaces and local homes if they happen to sit inside it. A
  # root reached through a link is unknown; releases set RELEASE_ROOT physical.
  defp app_bytes do
    root = System.get_env("RELEASE_ROOT") || Application.app_dir(:cympho)
    skip = Enum.reject([Workspace.workspace_root(), LocalSandbox.remembered_root()], &is_nil/1)

    Size.app(root, skip)
  end

  defp add(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp add(_a, _b), do: nil

  defp homes(company_id, agent_ids, issue_ids) do
    case Home.scan(company_id) do
      {:ok, entries} ->
        verified =
          Enum.filter(entries, fn entry ->
            MapSet.member?(agent_ids, entry.agent_id) and
              MapSet.member?(issue_ids, entry.issue_id)
          end)

        busy = busy_issue_ids(company_id)
        {:ok, entries, verified, Enum.reject(verified, &busy?(&1.issue_id, busy))}

      {:error, :unavailable} ->
        {:error, :unavailable}
    end
  end

  defp busy_issue_ids(company_id) do
    from(r in Run,
      join: i in Issue,
      on: i.id == r.issue_id,
      where: i.company_id == ^company_id and r.status in @busy_statuses,
      distinct: true,
      select: r.issue_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp busy?(issue_id, busy) do
    MapSet.member?(busy, issue_id) or not is_nil(Orchestrator.whereis(issue_id)) or
      AdapterSessions.owners_for_issue(issue_id) != {:ok, []}
  end

  defp cast(company_id) do
    case Ecto.UUID.cast(company_id) do
      {:ok, company_id} -> {:ok, company_id}
      :error -> {:error, :invalid}
    end
  end

  # The signed-in session must still be current (`session_version` nil is a
  # legacy version 0) and the user an operator and member, read fresh.
  defp authorize(user, company_id) do
    with %{id: id} <- user,
         {:ok, current} <- Users.get_user(id),
         true <- Users.session_version_valid?(Map.get(user, :session_version), current),
         true <- Access.allowed?(current, company_id) do
      :ok
    else
      _denied -> {:error, :forbidden}
    end
  end

  defp guard(user, company_id, at, entry),
    do: fn delete -> guarded(user, company_id, at, entry, delete) end

  # Under the home's scope lock and a short issue row lock (`NOWAIT`: a busy
  # issue is skipped, never waited on). The transaction lasts as long as the
  # removal, which Home bounds, so the pool must not cut it short.
  defp guarded(user, company_id, at, %{agent_id: agent_id, issue_id: issue_id}, delete) do
    checked = fn ->
      with :ok <- lock_issue(company_id, issue_id),
           :ok <- authorize(user, company_id),
           :ok <- fresh(at),
           :ok <- company_agent(company_id, agent_id),
           :ok <- no_runs(issue_id) do
        delete.()
      end
    end

    case Repo.transaction(checked, timeout: :infinity) do
      {:ok, result} -> result
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    error in Postgrex.Error ->
      if match?(%{code: :lock_not_available}, error.postgres),
        do: {:error, :busy},
        else: {:error, :unavailable}

    DBConnection.ConnectionError ->
      {:error, :unavailable}
  end

  defp lock_issue(company_id, issue_id) do
    query =
      from i in Issue,
        where: i.id == ^issue_id and i.company_id == ^company_id,
        lock: "FOR UPDATE NOWAIT",
        select: i.id

    if Repo.one(query), do: :ok, else: {:error, :not_found}
  end

  defp company_agent(company_id, agent_id) do
    query =
      from a in Cympho.Agents.Agent, where: a.id == ^agent_id and a.company_id == ^company_id

    if Repo.exists?(query), do: :ok, else: {:error, :not_found}
  end

  defp no_runs(issue_id) do
    query = from r in Run, where: r.issue_id == ^issue_id and r.status in @busy_statuses
    if Repo.exists?(query), do: {:error, :active}, else: :ok
  end

  defp supported(:claude_code, kind) when kind in @kinds, do: :ok
  defp supported(:claude_code, _kind), do: {:error, :invalid}
  defp supported(_adapter, _kind), do: {:error, :unsupported}

  # The reviewed homes holding files of `kind`, keyed by exact identity.
  defp reviewed(%{company_id: owner, at: %DateTime{} = at, eligible: eligible}, company_id, kind)
       when is_list(eligible) do
    reviewed =
      for %{agent_id: _, issue_id: _, fingerprint: _} = entry <- eligible,
          has?(entry, kind),
          into: MapSet.new(),
          do: key(entry)

    cond do
      owner != company_id -> {:error, :mismatch}
      fresh(at) != :ok -> {:error, :stale}
      MapSet.size(reviewed) == 0 -> {:error, :empty}
      true -> {:ok, reviewed}
    end
  end

  defp reviewed(_inventory, _company_id, _kind), do: {:error, :invalid}

  defp fresh(at) do
    age = DateTime.diff(DateTime.utc_now(), at)
    if age < 0 or age > @ttl_seconds, do: {:error, :stale}, else: :ok
  end

  defp key(entry), do: {entry.agent_id, entry.issue_id, entry.fingerprint}

  defp has?(%{cache_bytes: bytes}, :cache), do: is_integer(bytes) and bytes > 0
  defp has?(%{session_count: count}, :sessions), do: is_integer(count) and count > 0
  defp has?(_entry, _kind), do: false

  defp remove(company_id, entry, kind, guard) do
    case Home.delete(company_id, entry, kind, guard: guard) do
      {:ok, %{bytes: _, count: _, skipped: _}} = removed ->
        removed

      # Home logs an unknown outcome itself; it is not a skip.
      {:error, :unknown} = unknown ->
        unknown

      {:error, reason} = error ->
        Logger.warning("monitor storage cleanup skipped a home",
          component: "monitor",
          company_id: company_id,
          agent_id: entry.agent_id,
          issue_id: entry.issue_id,
          reason: reason
        )

        error
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp record(company_id, receipt) do
    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, fn logs ->
        Map.update(logs, company_id, [receipt], &Enum.take([receipt | &1], @log_size))
      end)
    end
  catch
    :exit, _reason -> :ok
  end

  defp log(company_id) do
    if Process.whereis(__MODULE__),
      do: Agent.get(__MODULE__, &Map.get(&1, company_id, [])),
      else: []
  catch
    :exit, _reason -> []
  end
end
