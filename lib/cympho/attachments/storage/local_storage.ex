defmodule Cympho.Attachments.Storage.LocalStorage do
  @moduledoc """
  Local filesystem storage backend for attachments.

  Stores files in `priv/static/uploads` organized by issue_id.
  Reads and deletes reject unsafe entries already on disk but do not guard against concurrent writers.
  """

  @behaviour Cympho.Attachments.Storage

  require Logger

  @default_upload_dir "priv/static/uploads"

  defp upload_dir, do: Application.get_env(:cympho, :uploads_dir, @default_upload_dir)

  @impl true
  def store_file(%Plug.Upload{filename: filename, path: tmp_path}, issue_id) do
    with {:ok, safe_id} <- validate_uuid(issue_id) do
      ext = Path.extname(filename)
      unique_name = "#{Ecto.UUID.generate()}#{ext}"
      dest_dir = Path.join(upload_dir(), safe_id)
      dest_path = Path.join(dest_dir, unique_name)

      with :ok <- File.mkdir_p(dest_dir),
           {:ok, _} <- File.copy(tmp_path, dest_path) do
        {:ok, Path.join(safe_id, unique_name)}
      end
    end
  end

  @impl true
  def read_file(relative_path) do
    with {:ok, path} <- checked_path(relative_path) do
      File.read(path)
    else
      {:error, :unsafe_attachment} -> {:error, :enoent}
      error -> error
    end
  end

  @impl true
  def delete_file(relative_path) do
    result = with {:ok, path} <- checked_path(relative_path), do: File.rm(path)

    case result do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  defp checked_path(key) do
    with true <- is_binary(key),
         [dir, name] when dir not in ["", ".", ".."] and name not in ["", ".", ".."] <-
           :binary.split(key, "/", [:global]),
         :nomatch <- :binary.match(key, <<0>>),
         directory = Path.join(upload_dir(), dir),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(directory),
         path = Path.join(directory, name),
         {:ok, %File.Stat{type: :regular, links: 1}} <- File.lstat(path) do
      {:ok, path}
    else
      {:error, _reason} = error ->
        error

      _unsafe ->
        Logger.warning("refused unsafe local attachment entry", component: "attachments")
        {:error, :unsafe_attachment}
    end
  end

  @impl true
  def public_url(relative_path) do
    "/uploads/#{relative_path}"
  end

  defp validate_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_issue_id}
    end
  end

  defp validate_uuid(_), do: {:error, :invalid_issue_id}
end
