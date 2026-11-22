defmodule Cympho.GoalRuns.GoalRun do
  @moduledoc """
  One hands-off attempt at one goal (`goal_runs`).

  `status` is `:running`, `:paused` or `:ended`. `stop_reason` is set once, by
  `Cympho.GoalRuns.finish/3`. After the insert the row is written only with
  `update_all` on its id (see `Cympho.GoalRuns`), never with `Repo.update/1`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses [:running, :paused, :ended]

  @stop_reasons [
    :goal_met,
    :spend_limit,
    :run_limit,
    :deadline,
    :stalled,
    :no_capacity,
    :ceo_unrecoverable,
    :provider_limit,
    :company_spend_limit,
    :owner_stopped
  ]

  @labels %{
    goal_met: "Goal met",
    spend_limit: "Stopped at the spending limit",
    run_limit: "Stopped at the run limit",
    deadline: "Stopped on the stop date",
    stalled: "Stopped: no progress for 3 hours",
    no_capacity: "Stopped: the server ran out of memory",
    ceo_unrecoverable: "Stopped: the CEO could not recover",
    provider_limit: "Stopped: the model provider refused work for 24 hours",
    company_spend_limit: "Stopped at the company's spending limit",
    owner_stopped: "Stopped by you"
  }

  @limit_fields [:max_agents, :spend_limit_usd, :stop_on, :max_runs]

  @type t :: %__MODULE__{}

  schema "goal_runs" do
    belongs_to :company, Cympho.Companies.Company
    belongs_to :goal, Cympho.Goals.Goal
    belongs_to :started_by_user, Cympho.Users.User
    belongs_to :planning_issue, Cympho.Issues.Issue

    field :status, Ecto.Enum, values: @statuses
    field :stop_reason, Ecto.Enum, values: @stop_reasons

    field :max_agents, :integer
    field :max_runs, :integer
    field :spend_limit_usd, :decimal
    field :stop_on, :utc_datetime
    field :started_at, :utc_datetime

    field :ended_at, :utc_datetime
    field :paused_at, :utc_datetime
    field :last_ticked_at, :utc_datetime
    field :idle_since, :utc_datetime
    field :warned_at, :utc_datetime
    field :acknowledged_at, :utc_datetime

    field :cycle_count, :integer, default: 0
    field :zero_progress_cycles, :integer, default: 0
    field :auto_resumes, :map, default: %{}
    field :summary, :string

    timestamps(type: :utc_datetime)
  end

  @doc "The ten stop reasons, in the order the spec lists them."
  def stop_reasons, do: @stop_reasons

  @doc """
  The owner-facing label of a stop reason. Goal met with goal work left open
  names the count: "Goal met, 3 tasks left open".
  """
  def reason_label(reason, open_count \\ 0)
  def reason_label(:goal_met, 1), do: "Goal met, 1 task left open"

  def reason_label(:goal_met, open_count) when is_integer(open_count) and open_count > 1,
    do: "Goal met, #{open_count} tasks left open"

  def reason_label(reason, _open_count), do: Map.fetch!(@labels, reason)

  @doc """
  `{day, total}`: day 1 is the start date, the day stops moving when the run
  ended, and it never passes `total` (whole days from start to stop, at least 1).
  """
  def days(%__MODULE__{} = run, now \\ DateTime.utc_now()) do
    total = max(1, ceil(DateTime.diff(run.stop_on, run.started_at) / 86_400))
    at = run.ended_at || now
    day = Date.diff(DateTime.to_date(at), DateTime.to_date(run.started_at)) + 1
    {day |> max(1) |> min(total), total}
  end

  @doc """
  Casts and checks the four limits of a new run. The caller sets company,
  goal, status and times on the struct. A second open run for the company
  comes back as an error on `:company_id`, not a raise.
  """
  def limits_changeset(run, attrs) do
    run
    |> cast(reject_non_finite_decimals(attrs), @limit_fields)
    |> validate_required(@limit_fields)
    |> validate_number(:max_agents, greater_than: 0, less_than_or_equal_to: 2_147_483_647)
    |> validate_number(:max_runs, greater_than: 0, less_than_or_equal_to: 2_147_483_647)
    |> validate_finite_decimal(:spend_limit_usd)
    |> validate_number(:spend_limit_usd, greater_than: 0)
    |> validate_number(:spend_limit_usd,
      less_than: Decimal.new("1000000000"),
      message: "must be less than $1,000,000,000"
    )
    |> unique_constraint(:company_id, name: :goal_runs_one_open_per_company_index)
    |> foreign_key_constraint(:company_id)
    |> foreign_key_constraint(:goal_id)
  end

  # Ecto.Type.cast_decimal/1 raises ArgumentError on non-finite %Decimal{}
  # structs; normalizing them to their string names makes cast/3 fail cleanly.
  defp reject_non_finite_decimals(attrs) when is_map(attrs) do
    Enum.reduce([:spend_limit_usd, "spend_limit_usd"], attrs, fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, %Decimal{coef: coef} = dec} when not is_integer(coef) ->
          Map.put(acc, key, Decimal.to_string(dec))

        _ ->
          acc
      end
    end)
  end

  defp reject_non_finite_decimals(attrs), do: attrs

  defp validate_finite_decimal(changeset, field) do
    validate_change(changeset, field, fn ^field, %Decimal{coef: coef} ->
      if is_integer(coef), do: [], else: [{field, "must be finite"}]
    end)
  end
end
