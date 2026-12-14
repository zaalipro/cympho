defmodule Cympho.Native.NativeAgentSession do
  @moduledoc """
  Saved sagents state for one native agent on one issue (`native_agent_sessions`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "native_agent_sessions" do
    belongs_to :company, Cympho.Companies.Company
    belongs_to :agent, Cympho.Agents.Agent
    belongs_to :issue, Cympho.Issues.Issue

    field :provider, :string
    field :model, :string
    field :fingerprint, :string
    field :state_data, :map
    field :state_version, :integer
    field :state_bytes, :integer

    timestamps(type: :utc_datetime)
  end

  @fields [
    :company_id,
    :agent_id,
    :issue_id,
    :provider,
    :model,
    :fingerprint,
    :state_data,
    :state_version,
    :state_bytes
  ]

  def changeset(session, attrs) do
    session
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> unique_constraint([:company_id, :agent_id, :issue_id],
      name: :native_agent_sessions_company_agent_issue_index
    )
  end
end
