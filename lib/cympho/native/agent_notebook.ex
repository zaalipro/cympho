defmodule Cympho.Native.AgentNotebook do
  @moduledoc """
  A native agent's notebook (`agent_notebooks`). A nil `agent_id` is the
  company notebook.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "agent_notebooks" do
    belongs_to :company, Cympho.Companies.Company
    belongs_to :agent, Cympho.Agents.Agent

    field :body, :string, default: ""

    timestamps(type: :utc_datetime)
  end

  def changeset(notebook, attrs) do
    notebook
    |> cast(attrs, [:company_id, :agent_id, :body])
    |> validate_required([:company_id])
    |> validate_length(:body, max: 100_000)
    |> unique_constraint([:company_id, :agent_id], name: :agent_notebooks_company_agent_index)
    |> unique_constraint(:company_id, name: :agent_notebooks_one_per_company_index)
  end
end
