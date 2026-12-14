defmodule Cympho.Repo.Migrations.CreateNativeAgentSessions do
  use Ecto.Migration

  def change do
    create table(:native_agent_sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :company_id, references(:companies, type: :binary_id, on_delete: :delete_all),
        null: false

      add :agent_id, references(:agents, type: :binary_id, on_delete: :delete_all), null: false

      add :issue_id, references(:issues, type: :binary_id, on_delete: :delete_all), null: false

      add :provider, :string, null: false
      add :model, :string, null: false
      add :fingerprint, :string, null: false
      add :state_data, :map, null: false
      add :state_version, :integer, null: false
      add :state_bytes, :integer, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:native_agent_sessions, [:company_id, :agent_id, :issue_id],
             name: :native_agent_sessions_company_agent_issue_index
           )

    create index(:native_agent_sessions, [:issue_id])
  end
end
