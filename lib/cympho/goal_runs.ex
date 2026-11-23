defmodule Cympho.GoalRuns do
  @moduledoc """
  Hands-off goal runs: one `goal_runs` row per attempt at one goal.

  A company with no `goal_runs` row takes none of the run paths. An ended,
  unacknowledged run still controls the gate and eligible cleanup. After the
  insert, every write is one `update_all` on the run id that sets only its own
  fields and names the status it expects, so a stale struct never overwrites a
  status another process just wrote.

  Lifecycle writes broadcast `{:goal_run_changed, run_id}` on
  `"company:<company_id>:goal_runs"` and write one `audit_events` row. Writes
  that can run inside the CEO's action batch (`finish/3`, `record_seed/2`)
  defer every outside effect until the batch commits.
  """

  import Ecto.Query, warn: false

  alias Cympho.Agents.Agent
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Repo

  @open_statuses [:running, :paused]
  @checks_late_seconds 15 * 60
  @memory_denial_max_age_ms 600_000

  # ── Lookups ──

  @doc "The company's open run (running or paused), or nil. Option `preload:`."
  def active_run(company_id, opts \\ [])

  def active_run(company_id, opts) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status in ^@open_statuses,
      limit: 1
    )
    |> Repo.one()
    |> maybe_preload(opts)
  end

  def active_run(_company_id, _opts), do: nil

  @doc "The company's open run when it is running, else nil."
  def running_run(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status == ^:running,
      limit: 1
    )
    |> Repo.one()
  end

  def running_run(_company_id), do: nil

  @doc "The goal's newest run (started_at, inserted_at, both descending), or nil."
  def latest_run(goal_id, opts \\ [])

  def latest_run(goal_id, opts) when is_binary(goal_id) do
    from(r in GoalRun,
      where: r.goal_id == ^goal_id,
      order_by: [desc: r.started_at, desc: r.inserted_at],
      limit: 1
    )
    |> Repo.one()
    |> maybe_preload(opts)
  end

  def latest_run(_goal_id, _opts), do: nil

  @doc "Ended runs the owner has not acknowledged, newest end first, goal preloaded."
  def ended_unacknowledged(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id and r.status == ^:ended and is_nil(r.acknowledged_at),
      order_by: [desc: r.ended_at, desc: r.inserted_at],
      preload: [:goal]
    )
    |> Repo.all()
  end

  def ended_unacknowledged(_company_id), do: []

  @doc """
  The seat cap for the company: `max_agents` of its newest run while that run
  is open, or ended and not yet acknowledged. nil otherwise.
  """
  def seat_cap(company_id) when is_binary(company_id) do
    from(r in GoalRun,
      where: r.company_id == ^company_id,
      order_by: [desc: r.started_at, desc: r.inserted_at],
      limit: 1
    )
    |> Repo.one()
    |> case do
      %GoalRun{status: status, max_agents: cap} when status in @open_statuses -> cap
      %GoalRun{status: :ended, acknowledged_at: nil, max_agents: cap} -> cap
      _ -> nil
    end
  end

  def seat_cap(_company_id), do: nil

  @doc "`max_agents` of every running run, keyed by company id. One query."
  def running_max_agents do
    from(r in GoalRun, where: r.status == ^:running, select: {r.company_id, r.max_agents})
    |> Repo.all()
    |> Map.new()
  end

  @doc "True when an open run's limit checks (`last_ticked_at`, else `started_at`) are over 15 minutes old."
  def checks_late?(%GoalRun{} = run, now \\ DateTime.utc_now()) do
    run.status in @open_statuses and
      DateTime.diff(now, run.last_ticked_at || run.started_at) > @checks_late_seconds
  end

  @doc "True when a `RuntimeAdmission.snapshot/0` map shows a memory denial under 10 minutes old."
  def memory_denied?(%{last_denial_reason: reason, last_denial_age_ms: age})
      when reason in [:host_memory_low, :host_memory_unknown] and is_integer(age) and
             age <= @memory_denial_max_age_ms,
      do: true

  def memory_denied?(_snapshot), do: false

  @doc "Subscribes the caller to `{:goal_run_changed, run_id}` for one company."
  def subscribe(company_id) when is_binary(company_id) do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:goal_runs")
  end

  def subscribe(_company_id), do: :ok

  @doc """
  Returns `{:ok, ceo}` for the company's oldest live CEO (`role == :ceo`, not
  terminated or pending approval by `status` or `governance_status`), or
  `{:error, :not_found}`.
  """
  def ceo(company_id) when is_binary(company_id) do
    from(a in Agent,
      where:
        a.company_id == ^company_id and
          a.role == ^:ceo and
          a.status not in ^[:terminated, :pending_approval] and
          coalesce(a.governance_status, "active") not in ["terminated", "pending_approval"],
      order_by: [asc: a.inserted_at, asc: a.id],
      limit: 1
    )
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  def ceo(_company_id), do: {:error, :not_found}

  # ── Helpers ──

  defp maybe_preload(nil, _opts), do: nil
  defp maybe_preload(run, opts), do: Repo.preload(run, Keyword.get(opts, :preload, []))
end
