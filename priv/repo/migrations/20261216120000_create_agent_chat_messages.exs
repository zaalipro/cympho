defmodule Cympho.Repo.Migrations.CreateAgentChatMessages do
  use Ecto.Migration

  def change do
    create table(:agent_chat_messages, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :company_id, references(:companies, type: :binary_id, on_delete: :delete_all),
        null: false

      add :agent_id, references(:agents, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      # "user" | "agent"
      add :role, :string, null: false
      add :body, :text, null: false
      # user rows: waiting | queued | reading | replied | failed; agent rows: replied
      add :status, :string, null: false
      add :reason, :string
      # set at pickup on user rows, and on the agent reply
      add :turn_id, :binary_id
      add :picked_up_at, :utc_datetime
      # user rows: when replied or failed
      add :answered_at, :utc_datetime
      # agent rows: when the user saw it
      add :read_at, :utc_datetime
      add :input_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
      # agent rows; nil = not reported or unpriced
      add :cost_usd, :decimal
      add :adapter, :string
      add :model, :string
      add :duration_ms, :integer
      # task identifiers the turn read
      add :read_refs, {:array, :string}, null: false, default: []
      # insertion order (timestamps are second-resolution)
      add :seq, :bigserial, null: false

      timestamps(type: :utc_datetime)
    end

    create index(:agent_chat_messages, [:company_id, :agent_id, :user_id, :seq])

    create index(:agent_chat_messages, [:company_id, :agent_id, :status],
             where: "status IN ('waiting','queued','reading')",
             name: :agent_chat_messages_pending_index
           )

    create index(:agent_chat_messages, [:company_id, :user_id],
             where: "role = 'agent' AND read_at IS NULL",
             name: :agent_chat_messages_unread_index
           )

    create unique_index(:agent_chat_messages, [:turn_id],
             where: "role = 'agent'",
             name: :agent_chat_messages_one_reply_per_turn_index
           )

    create constraint(:agent_chat_messages, :agent_chat_messages_role_check,
             check: "role IN ('user','agent')"
           )

    create constraint(:agent_chat_messages, :agent_chat_messages_status_check,
             check: "status IN ('waiting','queued','reading','replied','failed')"
           )
  end
end
