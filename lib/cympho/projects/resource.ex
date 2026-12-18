defmodule Cympho.Projects.Resource do
  @moduledoc """
  A private project reference. `key` is server-generated per project.
  `data` holds file bytes only; it is never selected by read paths.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds [:link, :note, :document, :media]
  @max_name_length 255
  @max_description_length 2_000
  @max_url_length 2_048
  @max_body_length 50_000
  @max_file_size 10 * 1024 * 1024
  @key_pattern ~r/^[a-z0-9]+(-[a-z0-9]+)*$/
  @max_key_length 24

  schema "project_resources" do
    field :kind, Ecto.Enum, values: @kinds
    field :key, :string
    field :name, :string
    field :description, :string
    field :url, :string
    field :body, :string
    field :filename, :string
    field :file_size, :integer
    field :data, :binary, load_in_query: false, redact: true

    belongs_to :project, Cympho.Projects.Project

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds
  def max_name_length, do: @max_name_length
  def max_description_length, do: @max_description_length
  def max_url_length, do: @max_url_length
  def max_body_length, do: @max_body_length
  def max_file_size, do: @max_file_size
  def max_key_length, do: @max_key_length
  def key_pattern, do: @key_pattern

  @doc """
  Brief changeset: casts client fields only (`kind`, `name`, `description`,
  `url`, `body`). Server fields (`key`, `project_id`, `filename`,
  `file_size`, `data`) are set by the context via `put_change/3` and are
  never cast from untrusted params.
  """
  def changeset(%__MODULE__{} = resource, attrs) do
    resource
    |> cast(attrs, [:kind, :name, :description, :url, :body])
    |> validate_required([:kind, :name])
    |> validate_length(:name, min: 1, max: @max_name_length)
    |> validate_length(:description, max: @max_description_length)
    |> validate_length(:url, max: @max_url_length)
    |> validate_length(:body, max: @max_body_length)
    |> validate_payload()
    |> unique_constraint(:key, name: :project_resources_project_id_key_index)
    |> foreign_key_constraint(:project_id)
    |> prepare_changes(&enforce_file_size_ceiling/1)
  end

  defp validate_payload(changeset) do
    case get_field(changeset, :kind) do
      :link -> validate_required(changeset, [:url])
      :note -> validate_required(changeset, [:body])
      kind when kind in [:document, :media] -> changeset
      _ -> changeset
    end
    |> validate_name_codepoints()
  end

  # PG varchar counts codepoints while Ecto counts graphemes; name is :text
  # in the DB, but keep a codepoint guard so long combining sequences fail
  # as changeset errors instead of ever hitting a length limit.
  defp validate_name_codepoints(changeset) do
    validate_change(changeset, :name, fn :name, name ->
      if String.codepoints(name) |> length() > @max_name_length do
        [name: "should be at most #{@max_name_length} character(s)"]
      else
        []
      end
    end)
  end

  # Server-set file fields: enforce byte ceiling at the schema boundary too
  # (DB check constraint is the backstop).
  defp enforce_file_size_ceiling(changeset) do
    case get_field(changeset, :file_size) do
      size when is_integer(size) and size > @max_file_size ->
        add_error(changeset, :file_size, "should be at most #{@max_file_size} byte(s)")

      size when is_integer(size) and size <= 0 ->
        add_error(changeset, :file_size, "must be greater than 0")

      _ ->
        changeset
    end
  end
end
