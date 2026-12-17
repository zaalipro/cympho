defmodule Cympho.Chat.Message do
  @moduledoc """
  One message of a private chat between a user and an agent
  (`agent_chat_messages`). Role `"user"` rows are the user's messages and carry
  the delivery state; role `"agent"` rows are replies. `seq` is the insertion
  order every list uses (timestamps are second-resolution).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "agent_chat_messages" do
    belongs_to :company, Cympho.Companies.Company
    belongs_to :agent, Cympho.Agents.Agent
    belongs_to :user, Cympho.Users.User

    field :role, :string
    field :body, :string
    field :status, :string
    field :reason, :string
    field :turn_id, :binary_id
    field :picked_up_at, :utc_datetime
    field :answered_at, :utc_datetime
    field :read_at, :utc_datetime
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cost_usd, :decimal
    field :adapter, :string
    field :model, :string
    field :duration_ms, :integer
    field :read_refs, {:array, :string}, default: []
    field :seq, :integer, read_after_writes: true

    timestamps(type: :utc_datetime)
  end

  @doc """
  The user's message. Casts `body` only (trimmed, 1..4000 characters); the
  context sets the company, agent, user, role, status and reason.
  """
  def user_changeset(message, attrs) do
    message
    |> cast(attrs, [:body])
    |> update_change(:body, &String.trim/1)
    |> validate_required([:body])
    |> validate_length(:body, min: 1, max: 4000)
  end

  @doc "An agent reply: one per `turn_id`."
  def reply_changeset(message, attrs) do
    message
    |> cast(attrs, [
      :body,
      :turn_id,
      :input_tokens,
      :output_tokens,
      :cost_usd,
      :adapter,
      :model,
      :duration_ms,
      :read_refs
    ])
    |> validate_required([:body, :turn_id])
    |> validate_length(:body, min: 1, max: 8000)
    |> unique_constraint(:turn_id, name: :agent_chat_messages_one_reply_per_turn_index)
  end
end
