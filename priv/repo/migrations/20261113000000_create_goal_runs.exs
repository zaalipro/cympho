defmodule Cympho.Repo.Migrations.CreateGoalRuns do
  use Ecto.Migration

  def change do
    create table(:goal_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :company_id, references(:companies, type: :binary_id, on_delete: :delete_all),
        null: false

      add :goal_id, references(:goals, type: :binary_id, on_delete: :delete_all), null: false
      add :started_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :planning_issue_id, references(:issues, type: :binary_id, on_delete: :nilify_all)

      add :status, :string, null: false
      add :stop_reason, :string

      add :max_agents, :integer, null: false
      add :max_runs, :integer, null: false
      add :spend_limit_usd, :decimal, null: false
      add :stop_on, :utc_datetime, null: false
      add :started_at, :utc_datetime, null: false

      add :ended_at, :utc_datetime
      add :paused_at, :utc_datetime
      add :last_ticked_at, :utc_datetime
      add :idle_since, :utc_datetime
      add :warned_at, :utc_datetime
      add :acknowledged_at, :utc_datetime

      add :cycle_count, :integer, null: false, default: 0
      add :zero_progress_cycles, :integer, null: false, default: 0
      add :auto_resumes, :map, null: false, default: %{}
      add :summary, :text

      timestamps(type: :utc_datetime)
    end

    create unique_index(:goal_runs, [:company_id],
             where: "status IN ('running', 'paused')",
             name: :goal_runs_one_open_per_company_index
           )

    create index(:goal_runs, [:goal_id, :started_at])
  end
end
