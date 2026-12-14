defmodule Cympho.Repo.Migrations.CreateAgentNotebooks do
  use Ecto.Migration

  def change do
    create table(:agent_notebooks, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :company_id, references(:companies, type: :binary_id, on_delete: :delete_all),
        null: false

      add :agent_id, references(:agents, type: :binary_id, on_delete: :delete_all)
      add :body, :text, null: false, default: ""

      timestamps(type: :utc_datetime)
    end

    create unique_index(:agent_notebooks, [:company_id, :agent_id],
             where: "agent_id IS NOT NULL",
             name: :agent_notebooks_company_agent_index
           )

    create unique_index(:agent_notebooks, [:company_id],
             where: "agent_id IS NULL",
             name: :agent_notebooks_one_per_company_index
           )
  end
end
