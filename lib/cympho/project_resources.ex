defmodule Cympho.ProjectResources do
  @moduledoc """
  Project-scoped private references (links, notes, documents, media).

  Callers pass server-authoritative `company_id` and `project_id`; user
  params never supply foreign keys, keys, filenames, sizes or bytes.
  File bytes are fetched only by `get_for_download/3`.

  Project context operations:
    * `list(company_id, project_id)` — safe resources (no `data`)
    * `create(company_id, project_id, attrs, upload \\\\ nil)` ->
      `{:ok, resource}` | `{:error, changeset | :not_found | :archived | :file_required | :unexpected_file | :unsupported_media_type | :invalid_filename | :empty_file | :file_too_large | :file_unreadable}`
    * `get(company_id, project_id, id)` — safe,
      `{:ok, resource} | {:error, :not_found}`
    * `get_for_download(company_id, project_id, id)` — includes `data`
    * `delete(company_id, project_id, id)` — scoped no-data delete; allowed
      on archived projects
    * `document_extensions/0`, `media_extensions/0`, `max_file_size/0`
  """

  import Ecto.Query, warn: false
  import Ecto.Changeset, only: [delete_change: 2, put_change: 3]

  alias Cympho.Projects.{Project, Resource}
  alias Cympho.Repo

  @max_key_length Resource.max_key_length()
  @fallback_key "resource"
  @max_file_size Resource.max_file_size()
  # Ecto query metadata includes both bound parameters and result rows.
  @private_query_opts [log: false, telemetry_event: nil]

  @document_extensions ~w(
    .pdf .txt .md .markdown .csv .json .rtf
    .doc .docx .xls .xlsx .ppt .pptx
    .odt .ods .odp
  )

  @media_extensions ~w(
    .png .jpg .jpeg .gif .webp .avif .bmp .ico
    .mp4 .webm .mov .m4v
    .mp3 .m4a .ogg .oga .wav
  )

  @generic_mimes ["", "application/octet-stream", "binary/octet-stream"]

  # Declared MIME may corroborate, never override, the extension area.
  # Generic/browser aliases are accepted for safe allowed extensions.
  @document_mimes [
    "application/pdf",
    "text/plain",
    "text/markdown",
    "text/x-markdown",
    "text/csv",
    "application/csv",
    "text/comma-separated-values",
    "application/json",
    "text/json",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "application/msword",
    "application/vnd.ms-word",
    "application/vnd.ms-excel",
    "application/vnd.ms-powerpoint",
    "application/vnd.oasis.opendocument.text",
    "application/vnd.oasis.opendocument.spreadsheet",
    "application/vnd.oasis.opendocument.presentation",
    "application/rtf",
    "text/rtf"
  ]

  @media_mimes [
    "image/png",
    "image/jpeg",
    "image/gif",
    "image/webp",
    "image/avif",
    "image/bmp",
    "image/x-icon",
    "image/vnd.microsoft.icon",
    "video/mp4",
    "video/webm",
    "video/quicktime",
    "video/x-quicktime",
    "video/mpeg",
    "video/3gpp",
    "audio/mpeg",
    "audio/mp3",
    "audio/mp4",
    "audio/x-m4a",
    "audio/ogg",
    "audio/wav",
    "audio/x-wav",
    "audio/wave"
  ]

  @safe_fields [
    :id,
    :project_id,
    :kind,
    :key,
    :name,
    :description,
    :url,
    :body,
    :filename,
    :file_size,
    :inserted_at,
    :updated_at
  ]

  def document_extensions, do: @document_extensions
  def media_extensions, do: @media_extensions
  def max_file_size, do: @max_file_size

  ## Reads

  def list(company_id, project_id) do
    with {:ok, company_id} <- cast_id(company_id),
         {:ok, project_id} <- cast_id(project_id) do
      from(r in Resource,
        where: r.project_id == ^project_id,
        join: p in Project,
        on: p.id == r.project_id and p.company_id == ^company_id,
        order_by: [asc: r.inserted_at, asc: r.id],
        select: map(r, ^@safe_fields)
      )
      |> Repo.all()
      |> Enum.map(&struct(Resource, &1))
    else
      _ -> []
    end
  end

  def get(company_id, project_id, id) do
    with {:ok, company_id} <- cast_id(company_id),
         {:ok, project_id} <- cast_id(project_id),
         {:ok, id} <- cast_id(id) do
      resource =
        from(r in Resource,
          where: r.id == ^id and r.project_id == ^project_id,
          join: p in Project,
          on: p.id == r.project_id and p.company_id == ^company_id,
          select: map(r, ^@safe_fields)
        )
        |> Repo.one()

      if resource, do: {:ok, struct(Resource, resource)}, else: {:error, :not_found}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_for_download(company_id, project_id, id) do
    with {:ok, company_id} <- cast_id(company_id),
         {:ok, project_id} <- cast_id(project_id),
         {:ok, id} <- cast_id(id) do
      resource =
        from(r in Resource,
          where: r.id == ^id and r.project_id == ^project_id,
          join: p in Project,
          on: p.id == r.project_id and p.company_id == ^company_id,
          select: map(r, [:id, :project_id, :kind, :key, :name, :filename, :file_size, :data])
        )
        |> Repo.one(@private_query_opts)

      if resource, do: {:ok, struct(Resource, resource)}, else: {:error, :not_found}
    else
      _ -> {:error, :not_found}
    end
  end

  ## Writes

  def create(company_id, project_id, attrs, upload \\ nil)

  def create(company_id, project_id, attrs, upload)
      when is_map(attrs) and (is_nil(upload) or is_struct(upload, Plug.Upload)) do
    with {:ok, company_id} <- cast_id(company_id),
         {:ok, project_id} <- cast_id(project_id),
         {:ok, client} <- client_attrs(attrs),
         {:ok, prepared} <- prepare_file(client, upload) do
      insert(company_id, project_id, prepared)
    else
      :error -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def create(_company_id, _project_id, _attrs, upload)
      when not is_nil(upload) and not is_struct(upload, Plug.Upload),
      do: {:error, :unsupported_media_type}

  def create(_company_id, _project_id, _attrs, _upload), do: {:error, :not_found}

  # Validated client fields only; everything else is server-derived.
  # Malformed UTF-8 binaries are rejected here, before any Unicode-aware
  # function (regex, String.*) can raise on them.
  defp client_attrs(attrs) do
    kind =
      case fetch(attrs, :kind) do
        value when is_binary(value) ->
          if String.valid?(value), do: normalize_kind(value), else: :invalid

        value ->
          normalize_kind(value)
      end

    name_raw = fetch(attrs, :name)
    description_raw = fetch(attrs, :description)

    cond do
      kind == :invalid ->
        {:error, error_changeset(%Resource{}, kind: "is invalid")}

      malformed_text?(name_raw) ->
        {:error, error_changeset(%Resource{}, name: "is invalid")}

      malformed_text?(description_raw) ->
        {:error, error_changeset(%Resource{}, description: "is invalid")}

      true ->
        client_attrs_valid(kind, attrs, clean_text(name_raw), clean_text(description_raw))
    end
  end

  defp client_attrs_valid(kind, attrs, name, description) do
    case kind do
      :link ->
        url_raw = fetch(attrs, :url)

        with :ok <- check_text_field(url_raw, :url),
             {:ok, url} <- url_raw |> clean_text() |> validate_url() do
          {:ok, %{kind: :link, name: name, description: description, url: url}}
        end

      :note ->
        body_raw = fetch(attrs, :body)

        case check_text_field(body_raw, :body) do
          :ok ->
            {:ok,
             %{kind: :note, name: name, description: description, body: clean_body(body_raw)}}

          error ->
            error
        end

      kind when kind in [:document, :media] ->
        {:ok, %{kind: kind, name: name, description: description}}

      nil ->
        {:ok, %{kind: nil, name: name, description: description}}

      :invalid ->
        {:error, error_changeset(%Resource{}, kind: "is invalid")}
    end
  end

  defp check_text_field(value, _field) when not is_binary(value), do: :ok

  defp check_text_field(value, field) do
    if String.valid?(value) do
      :ok
    else
      {:error, error_changeset(%Resource{}, [{field, "is invalid"}])}
    end
  end

  defp malformed_text?(value) when is_binary(value), do: not String.valid?(value)
  defp malformed_text?(_value), do: false

  defp insert(company_id, project_id, prepared) do
    Repo.transaction(fn ->
      case lock_active_project(company_id, project_id) do
        {:ok, project} -> insert_locked(project, prepared)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp insert_locked(project, prepared) do
    changeset =
      %Resource{}
      |> Resource.changeset(Map.take(prepared, [:kind, :name, :description, :url, :body]))

    if changeset.valid? do
      base = slugify(prepared.name) || @fallback_key
      key = next_key(base, existing_keys(project.id))

      changeset =
        changeset
        |> put_server_file_fields(prepared)
        |> put_change(:key, key)
        |> put_change(:project_id, project.id)

      case Repo.insert(changeset, @private_query_opts) do
        {:ok, resource} -> %{resource | data: nil}
        {:error, changeset} -> Repo.rollback(scrub_bytes(changeset))
      end
    else
      Repo.rollback(changeset)
    end
  end

  # A failed DB constraint returns the changeset still carrying `:data` in
  # `changes`; drop it so error structs, logs and telemetry never see bytes.
  defp scrub_bytes(%Ecto.Changeset{} = changeset), do: delete_change(changeset, :data)
  defp scrub_bytes(reason), do: reason

  # Server-derived file fields from the prepared upload (filename sanitized,
  # size/bytes from the actual file), never from client params.
  defp put_server_file_fields(changeset, %{filename: filename, file_size: size, data: bytes}) do
    changeset
    |> put_change(:filename, filename)
    |> put_change(:file_size, size)
    |> put_change(:data, bytes)
  end

  defp put_server_file_fields(changeset, _prepared), do: changeset

  defp prepare_file(%{kind: kind}, nil) when kind in [:document, :media],
    do: {:error, :file_required}

  defp prepare_file(client, nil), do: {:ok, %{client | kind: client.kind || :link}}

  defp prepare_file(%{kind: kind}, %Plug.Upload{}) when kind in [:link, :note],
    do: {:error, :unexpected_file}

  defp prepare_file(client, %Plug.Upload{} = upload) do
    with {:ok, filename} <- sanitize_filename(upload.filename),
         {:ok, area} <- area_for_extension(String.downcase(Path.extname(filename))),
         :ok <- check_kind_area(client.kind, area),
         :ok <- check_declared_mime(upload.content_type, area),
         {:ok, bytes} <- read_upload_bytes(upload.path) do
      {:ok,
       %{
         kind: area,
         name: client.name || title_from_filename(filename),
         description: client.description,
         filename: filename,
         file_size: byte_size(bytes),
         data: bytes
       }}
    end
  end

  defp area_for_extension(ext) when ext in @document_extensions, do: {:ok, :document}
  defp area_for_extension(ext) when ext in @media_extensions, do: {:ok, :media}
  defp area_for_extension(_ext), do: {:error, :unsupported_media_type}

  defp check_kind_area(nil, _area), do: :ok
  defp check_kind_area(kind, kind), do: :ok
  defp check_kind_area(_kind, _area), do: {:error, :unsupported_media_type}

  defp check_declared_mime(content_type, area) do
    mime = normalize_content_type(content_type)
    allowed = if area == :document, do: @document_mimes, else: @media_mimes
    if mime in @generic_mimes or mime in allowed, do: :ok, else: {:error, :unsupported_media_type}
  end

  defp read_upload_bytes(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %{size: 0}} ->
        {:error, :empty_file}

      {:ok, %{size: size}} when size > @max_file_size ->
        {:error, :file_too_large}

      {:ok, _stat} ->
        case File.read(path) do
          {:ok, bytes} when byte_size(bytes) > @max_file_size -> {:error, :file_too_large}
          {:ok, ""} -> {:error, :empty_file}
          {:ok, bytes} -> {:ok, bytes}
          {:error, _} -> {:error, :file_unreadable}
        end

      {:error, _} ->
        {:error, :file_unreadable}
    end
  end

  defp read_upload_bytes(_path), do: {:error, :file_unreadable}

  def delete(company_id, project_id, id) do
    with {:ok, company_id} <- cast_id(company_id),
         {:ok, project_id} <- cast_id(project_id),
         {:ok, id} <- cast_id(id) do
      # No-data projection: never loads file bytes just to delete.
      {_count, deleted} =
        from(r in Resource,
          where: r.id == ^id and r.project_id == ^project_id,
          join: p in Project,
          on: p.id == r.project_id and p.company_id == ^company_id,
          select: map(r, ^@safe_fields)
        )
        |> Repo.delete_all()

      case deleted do
        [%{} = row] -> {:ok, struct(Resource, row)}
        _ -> {:error, :not_found}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  ## Project lock + key allocation (single transaction, project row locked)

  defp lock_active_project(company_id, project_id) do
    project =
      from(p in Project,
        where: p.id == ^project_id and p.company_id == ^company_id,
        lock: "FOR UPDATE"
      )
      |> Repo.one()

    cond do
      is_nil(project) -> {:error, :not_found}
      project.status == :archived -> {:error, :archived}
      true -> {:ok, project}
    end
  end

  defp existing_keys(project_id) do
    from(r in Resource,
      where: r.project_id == ^project_id,
      select: r.key
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp next_key(base, existing) do
    Stream.iterate(1, &(&1 + 1))
    |> Enum.find_value(fn
      1 ->
        if base not in existing, do: base

      n ->
        candidate = key_candidate(base, n)
        if candidate not in existing, do: candidate
    end)
  end

  defp key_candidate(base, attempt) do
    suffix = "-#{attempt}"
    room = @max_key_length - String.length(suffix)
    trimmed = base |> String.slice(0, room) |> String.trim_trailing("-")
    trimmed = if trimmed == "", do: @fallback_key, else: trimmed
    trimmed <> suffix
  end

  defp slugify(name) when is_binary(name) do
    slug =
      name
      |> String.normalize(:nfd)
      |> String.replace(~r/[̀-ͯ]/u, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, @max_key_length)
      |> String.trim_trailing("-")

    if slug == "", do: nil, else: slug
  end

  defp slugify(_name), do: nil

  ## Field cleaning / validation

  defp fetch(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp clean_text(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/[\x00-\x1F\x7F]/u, " ")
      |> String.trim()
      |> String.replace(~r/\s+/u, " ")

    if cleaned == "", do: nil, else: cleaned
  end

  defp clean_text(_value), do: nil

  defp clean_body(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/\r\n?/, "\n")
      |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/u, "")
      |> String.trim()

    if cleaned == "", do: nil, else: cleaned
  end

  defp clean_body(_value), do: nil

  defp validate_url(url) when is_binary(url) do
    cond do
      String.length(url) > Resource.max_url_length() ->
        {:error,
         error_changeset(%Resource{},
           url: "should be at most #{Resource.max_url_length()} character(s)"
         )}

      not String.match?(url, ~r/[\s\x00-\x1F\x7F\\]/u) and valid_destination?(URI.new(url)) ->
        {:ok, url}

      true ->
        {:error, error_changeset(%Resource{}, url: "is not a valid URL")}
    end
  end

  defp validate_url(_url), do: {:error, error_changeset(%Resource{}, url: "can't be blank")}

  defp valid_destination?({:ok, %URI{scheme: scheme, host: host, userinfo: nil, port: port}})
       when scheme in ["http", "https"] and is_binary(host),
       do: valid_port?(port) and valid_host?(host)

  defp valid_destination?(_), do: false

  defp valid_port?(nil), do: true
  defp valid_port?(port) when is_integer(port), do: port in 1..65_535

  defp valid_host?(host) do
    host = String.trim_trailing(host, ".")

    cond do
      host == "" -> false
      String.contains?(host, "_") -> false
      host == "localhost" -> true
      match?({:ok, _}, :inet.parse_address(String.to_charlist(host))) -> true
      valid_hostname?(host) -> true
      true -> false
    end
  end

  defp valid_hostname?(host) do
    labels = String.split(host, ".")

    length(labels) >= 2 and
      Enum.all?(labels, fn label ->
        String.length(label) in 1..63 and
          String.match?(label, ~r/^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/) and
          not String.starts_with?(label, "-") and
          not String.ends_with?(label, "-")
      end) and
      String.match?(List.last(labels), ~r/^[A-Za-z]{2,}$/)
  end

  defp sanitize_filename(filename) when is_binary(filename) do
    with true <- String.valid?(filename),
         name = String.trim(filename),
         true <- byte_size(name) in 1..255,
         false <- String.starts_with?(name, "."),
         false <- String.contains?(name, ["/", "\\", "\"", "'"]),
         false <- String.match?(filename, ~r/[\x00-\x1F\x7F]/u) do
      {:ok, name}
    else
      _ -> {:error, :invalid_filename}
    end
  end

  defp sanitize_filename(_filename), do: {:error, :invalid_filename}

  defp title_from_filename(filename) do
    name = Path.basename(filename)

    title =
      case Path.extname(name) do
        "" -> String.trim(name)
        ext -> name |> String.replace_suffix(ext, "") |> String.trim()
      end

    if title == "", do: nil, else: title
  end

  defp normalize_content_type(content_type) when is_binary(content_type) do
    if String.valid?(content_type) do
      content_type
      |> String.downcase()
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.trim()
    else
      # Malformed UTF-8 must fail closed, not raise in String.downcase/1.
      "\x00invalid"
    end
  end

  defp normalize_content_type(_content_type), do: ""

  defp normalize_kind(nil), do: nil
  defp normalize_kind(kind) when kind in [:link, :note, :document, :media], do: kind

  defp normalize_kind(kind) when is_binary(kind) do
    case String.downcase(String.trim(kind)) do
      "link" -> :link
      "note" -> :note
      "document" -> :document
      "media" -> :media
      "" -> nil
      _ -> :invalid
    end
  end

  defp normalize_kind(_kind), do: :invalid

  defp error_changeset(%Resource{} = resource, errors) do
    Enum.reduce(errors, Ecto.Changeset.change(resource), fn {field, msg}, cs ->
      Ecto.Changeset.add_error(cs, field, msg)
    end)
  end

  defp cast_id(id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, casted} -> {:ok, casted}
      :error -> :error
    end
  end

  defp cast_id(_id), do: :error
end
