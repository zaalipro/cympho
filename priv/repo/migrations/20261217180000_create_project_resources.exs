defmodule Cympho.Repo.Migrations.CreateProjectResources do
  use Ecto.Migration

  def change do
    create table(:project_resources, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      # link | note | document | media (enforced by check constraint below)
      add :kind, :string, null: false
      # Server-generated, project-scoped short key (<= 24 chars).
      add :key, :string, null: false
      add :name, :text, null: false
      add :description, :text
      # link only
      add :url, :text
      # note only (plain text)
      add :body, :text
      # document/media only: sanitized display filename, byte size, private bytes.
      add :filename, :string
      add :file_size, :integer
      add :data, :bytea

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:project_resources, [:project_id, :key],
             name: :project_resources_project_id_key_index
           )

    create index(:project_resources, [:project_id, :inserted_at],
             name: :project_resources_project_id_inserted_at_index
           )

    create constraint(:project_resources, :project_resources_kind_check,
             check: "kind IN ('link','note','document','media')"
           )

    create constraint(:project_resources, :project_resources_key_check,
             check: "key ~ '^[a-z0-9]+(-[a-z0-9]+)*$' AND char_length(key) <= 24"
           )

    create constraint(:project_resources, :project_resources_payload_check,
             check:
               "(kind = 'link' AND url IS NOT NULL AND body IS NULL AND data IS NULL) OR " <>
                 "(kind = 'note' AND body IS NOT NULL AND url IS NULL AND data IS NULL) OR " <>
                 "(kind IN ('document','media') AND data IS NOT NULL AND filename IS NOT NULL " <>
                 "AND file_size IS NOT NULL AND file_size > 0 AND file_size <= 10485760 AND url IS NULL AND body IS NULL)"
           )
  end
end
