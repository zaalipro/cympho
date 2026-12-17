defmodule CymphoWeb.IssueLive.Show.TaskState do
  @moduledoc """
  What the task sheet knows beyond the issue's own records (R-A50, R-A74),
  derived at event time so `CymphoWeb.IssueLive.Sheet.view/1` stays free of
  database reads. `IssueLive.Show` merges `derive/1` into its assigns in
  `assign_task/1`, and recomputes `stale_confirm_ids/1` when a document
  changes (R-A63).
  """

  import CymphoWeb.IssueLive.Show.Helpers, only: [review_gate_resolution: 1]
  import Ecto.Query, only: [from: 2]

  alias Cympho.Agents
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.IssueThreadInteractions
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.OwnerAttention
  alias Cympho.Repo
  alias Cympho.RuntimePreflight
  alias CymphoWeb.IssueLive.Sheet.Facts

  @doc """
  The derived assigns for the task page. Reads the socket assigns `issue`
  (comments and blocked_by preloaded), `current_company`, `current_user`,
  `orchestrator_enabled?`, `runs`, `work_products`, `child_issues`,
  `all_agents` and `interactions`.

  Returns `task_item` (the task's owner item, as Home and Inbox show it),
  `child_items` (`%{issue_id => count}` of owner items from the same list), `gates`,
  `close_blockers` (`[%{key, label, prompt}]` while in progress or in review),
  `active_counts`, `active_refs` (`%{agent_id => [identifier]}` of the tasks
  `active_counts` counts, oldest update first), `company_active?`,
  `preflight`, `facts` and `stale_confirm_ids`.
  """
  @spec derive(map()) :: map()
  def derive(%{issue: issue, current_company: %{id: company_id}} = assigns)
      when is_binary(company_id) do
    items = OwnerAttention.list_items(company_id, assigns[:current_user])

    preflight =
      RuntimePreflight.for_issue(issue, autonomy_enabled?: assigns.orchestrator_enabled?)

    %{
      task_item: Enum.find(items, &(&1.issue_id == issue.id)),
      child_items:
        items |> Enum.map(& &1.issue_id) |> Enum.reject(&is_nil/1) |> Enum.frequencies(),
      gates: review_gate_resolution(assigns),
      close_blockers: close_blockers(issue),
      active_counts: Agents.count_active_assignments_by_company(company_id),
      active_refs: active_refs(company_id),
      company_active?: Companies.active?(Repo.get(Company, company_id)),
      preflight: preflight,
      facts: %{
        blocker_packet: Facts.blocker_packet(issue),
        ceo_launch_copy: Facts.ceo_launch_copy(issue, assigns.runs, assigns.child_issues),
        ceo_brief_copy: Facts.ceo_brief_copy(issue, assigns.orchestrator_enabled?, preflight)
      },
      stale_confirm_ids: stale_confirm_ids(assigns.interactions)
    }
  end

  @doc """
  The ids of pending confirmations pinned to a document revision that is no
  longer current: the owner cannot approve them (R-A63).
  """
  @spec stale_confirm_ids([struct()]) :: MapSet.t()
  def stale_confirm_ids(interactions) do
    for %{kind: :request_confirmation, status: :pending} = interaction <- interactions,
        not IssueThreadInteractions.target_revision_current?(interaction),
        into: MapSet.new(),
        do: interaction.id
  end

  # The tasks that hold each agent's slots: the set
  # Agents.count_active_assignments_by_company/1 counts, named as the sheet
  # names a task.
  defp active_refs(company_id) do
    from(i in Issue,
      where:
        i.company_id == ^company_id and i.status == :in_progress and
          not is_nil(i.assignee_id),
      order_by: [asc: i.updated_at, asc: i.id],
      select: {i.assignee_id, i.identifier, i.issue_number}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_agent_id, identifier, number} ->
      identifier || "##{number}"
    end)
  end

  # What closing needs, in the server's order (validate_review_transition): a
  # live dependency is the only row, else the evidence gates still missing.
  defp close_blockers(%{status: status} = issue) when status in [:in_progress, :in_review] do
    case Issues.validate_review_transition(issue, :done) do
      {:error, {:review_gates_blocked, %{blockers: blockers}}} ->
        Enum.map(blockers, &%{key: &1.key, label: &1.label, prompt: Map.get(&1, :prompt)})

      {:error, :blocked_by_active_issues} ->
        [%{key: :blocked_by_active_issues, label: "its blocking tasks finished", prompt: nil}]

      _ok_or_other ->
        []
    end
  end

  defp close_blockers(_issue), do: []
end
